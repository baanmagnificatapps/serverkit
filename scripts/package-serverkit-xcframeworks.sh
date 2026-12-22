#!/bin/bash
set -euo pipefail
build=$(cd "$1" && pwd)
mkdir -p "$2"
output=$(cd "$2" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
sdk="$work/serverkit"
cmake --install "$build" --prefix "$sdk"
version=$("$sdk/bin/serverkit" --version)
version=${version#ServerKit }
bundles="$sdk/XCFrameworks"
mkdir "$bundles"

# Keep shared C and bridge objects in a single archive when linking multiple modules.
xcrun libtool -static -o "$work/libServerKitCore.a" \
    "$sdk"/lib/lib{ServerKitCore,SKBridge,llhttp,wsframe}.a
xcodebuild -create-xcframework -library "$work/libServerKitCore.a" \
    -output "$bundles/ServerKitCore.xcframework"

modules=(ServerKitHTTP ServerKit DatabaseKit SQLiteKit PostgresKit MCPKit ServerKitMCP ViewKit ServerKitTesting)
for name in "${modules[@]}"; do
    framework="$work/$name.framework"
    root="$framework/Versions/A"
    mkdir -p "$root/Modules" "$root/Resources"
    cp -R "$sdk/include/$name" "$root/Headers"
    cp "$sdk/lib/lib$name.a" "$root/$name"
    ln -s A "$framework/Versions/Current"
    for item in Headers Modules Resources "$name"; do
        ln -s "Versions/Current/$item" "$framework/$item"
    done
    cat > "$root/Modules/module.modulemap" <<EOF
framework module $name {
    umbrella header "$name.h"
    export *
    module * { export * }
}
EOF
    cat > "$root/Resources/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.catholicjournal.serverkit.$name</string>
<key>CFBundleName</key><string>$name</string>
<key>CFBundleExecutable</key><string>$name</string>
<key>CFBundlePackageType</key><string>FMWK</string>
<key>CFBundleVersion</key><string>$version</string>
<key>CFBundleShortVersionString</key><string>$version</string>
<key>CFBundleSupportedPlatforms</key><array><string>MacOSX</string></array>
<key>MinimumOSVersion</key><string>13.0</string>
</dict></plist>
EOF
    xcodebuild -create-xcframework -framework "$framework" -output "$bundles/$name.xcframework"
done

archive="serverkit-$version-macOS-XCFrameworks.zip"
ditto -c -k --norsrc --keepParent "$sdk" "$work/$archive"
ditto -x -k "$work/$archive" "$work/unpacked"
bundles="$work/unpacked/serverkit/XCFrameworks"
verify_universal() {
    local archs
    archs=$(lipo -archs "$1")
    [[ " $archs " == *" arm64 "* && " $archs " == *" x86_64 "* ]] || {
        echo "Missing universal slices in $1 ($archs)" >&2
        exit 1
    }
}
flags=()
for name in "${modules[@]}"; do
    slice=("$bundles/$name.xcframework"/macos-*)
    verify_universal "$slice/$name.framework/$name"
    flags+=(-F "$slice" -framework "$name")
    echo "@import $name;" >> "$work/check.m"
done
core=("$bundles/ServerKitCore.xcframework"/macos-*/libServerKitCore.a)
verify_universal "$core"
cat >> "$work/check.m" <<'EOF'
int main(void) {
    @autoreleasepool {
        SQLiteConnection *db = [[SQLiteConnection alloc] initWithPath:@":memory:"];
        if (![db execute:@"SELECT 1" parameters:@[] error:NULL]) return 1;
        SKApplication *app = [SKApplication application];
        app.logRequests = NO;
        [app get:@"/" asyncHandler:^(SKRequest *request, SKRouteCompletion done) {
            done([SKResponse text:@"ok"]);
        }];
        return [[app GET:@"/"].bodyString isEqualToString:@"ok"] ? 0 : 1;
    }
}
EOF
xcrun clang -arch arm64 -arch x86_64 -mmacosx-version-min=13.0 -fobjc-arc -fmodules \
    -fmodules-cache-path="$work/cache" -ObjC "$work/check.m" "${flags[@]}" "$core" \
    -framework Foundation -framework CoreFoundation -lsqlite3 -o "$work/check"
"$work/check"
cp "$work/$archive" "$output/"
cd "$output"
shasum -a 256 "$archive" > "$archive.sha256"
shasum -a 256 -c "$archive.sha256"
