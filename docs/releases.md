# ServerKit releases

The root `project(ServerKit VERSION …)` in [CMakeLists.txt](../CMakeLists.txt)
sets the SDK version. Use stable `MAJOR.MINOR.PATCH` versions. During 0.x,
increment the minor version for new features or breaking changes and the patch
version for compatible fixes. From 1.0.0 onward, increment the major version for
breaking changes, minor for compatible features and patch for compatible fixes.
Reset lower components to zero when incrementing a higher one.

## Use a release

For your first app, follow the [macOS quick start](../README.md#install-on-macos) or [Ubuntu quick start](../README.md#install-on-ubuntu), then [run the starter app](../README.md#run-your-first-app).

GitHub Releases hosts the SDK archives and checksums. The [signed APT repository](https://serverkit.baanmagnificatapps.com/) serves Ubuntu 24.04 AMD64 and ARM64 packages. Maintainers publish the Debian packages separately.

For a manual install, download the archive for your platform and its adjacent `.sha256` file from
[GitHub Releases](https://github.com/baanmagnificatapps/serverkit/releases/tag/v0.5.0).
Run the commands below from the download directory.

### macOS 13 or later

The ZIP contains universal static XCFrameworks for Apple silicon and Intel,
plus the command-line tools and CMake SDK.

```sh
archive=serverkit-0.5.0-macOS-XCFrameworks.zip
shasum -a 256 -c "$archive.sha256" &&
  ditto -x -k "$archive" "$HOME/.local/serverkit/0.5.0"
```

In Xcode, add `ServerKitCore.xcframework`, `ServerKitHTTP.xcframework` and
`ServerKit.xcframework` from `serverkit/XCFrameworks` to **Link Binary With
Libraries**. Choose **Do Not Embed** for these static libraries. Link Foundation
and CoreFoundation, enable ARC and modules, and add `-ObjC` to Other Linker
Flags for Objective-C categories. Import `<ServerKit/ServerKit.h>`.

For PostgreSQL, add DatabaseKit and PostgresKit. For MCP, add MCPKit and
ServerKitMCP. ViewKit is optional. Test targets using ServerKitTesting also
need DatabaseKit.

### Linux x86_64

Install the [GNUstep toolchain](linux.md) first. The SDK targets Ubuntu 24.04.

```sh
archive=serverkit-0.5.0-Linux-x86_64.tar.gz
sha256sum -c "$archive.sha256" &&
  mkdir -p "$HOME/.local/serverkit/0.5.0" &&
  tar -xzf "$archive" -C "$HOME/.local/serverkit/0.5.0"
```

### Command-line tools for manual archive installs

```sh
export PATH="$HOME/.local/serverkit/0.5.0/serverkit/bin:$PATH"
serverkit --version
```

Keep each SDK in its own directory. New apps record the exact installed version
in their CMakeLists.txt. Existing apps can opt in by replacing their unversioned
lookup with a pin such as

```cmake
find_package(ServerKit 0.5.0 EXACT CONFIG REQUIRED)
```

To upgrade, select the new SDK on PATH, update the pin, then run
`serverkit test` and `serverkit build`. Redeploy the rebuilt binary.
A version pin identifies a release, so use a published archive or the tagged
source for reproducibility. Development checkouts can share a version number.

## Publish a release

1. Update the root project version and commit the change. Check out the reviewed
   commit on main and confirm CI passed.
2. Test the release locally from the repository root. The script checks the tag,
   builds a Release SDK and tests generated apps against the relocated archive.
   It writes the tested archive and checksum to the output directory.

   ```sh
   bash scripts/release-sdk.sh v0.5.0 build/packages
   ```

3. Create and push the matching tag when ready to publish.

   ```sh
   git tag -a v0.5.0 -m "ServerKit 0.5.0"
   git push origin refs/tags/v0.5.0
   ```

The [workflow](../.github/workflows/linux.yml) runs Linux CI including
PostgreSQL, tests both release SDKs, verifies checksums and publishes a GitHub
Release with a Linux x86_64 SDK archive, a universal macOS XCFramework ZIP
and their checksums. The workflow downloads the published assets and compares
them with the tested packages. It records the result in Git notes.

```sh
git fetch origin refs/notes/serverkit-releases:refs/notes/serverkit-releases
git notes --ref=serverkit-releases show 'v0.5.0^{commit}'
```

Only tag pushes matching the project version can publish. Branch pushes,
pull requests and manual runs only run CI. For a transient failure, rerun
the failed jobs. Give changed code a new version and tag.
