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

Choose the next stable version and merge the changes you want to ship into
`main`. Wait for CI to pass. Use **one** of the following entry points.

### From a terminal

Run from a ServerKit checkout with Git, Bash, Python 3 and push access to
`origin`. For example, to release 0.6.0, preview the changes first if desired.

```sh
./release.sh --dry-run 0.6.0
./release.sh 0.6.0
```

The script fetches the latest `origin/main` and uses a temporary worktree.
Local commits, staged files and edits stay in your checkout. To bring a clean
local `main` up to date after publication, run `git pull --ff-only` on it.

### From GitHub

Open [Actions → Release ServerKit](https://github.com/baanmagnificatapps/serverkit/actions/workflows/release.yml),
choose **Run workflow**, select `main`, and enter the version without a leading
`v`. The workflow uses the repository token. Repository rules must allow the
workflow to push to `main` and create release tags.

### What happens next

Both paths use [release.sh](../release.sh). The version must be newer than
the one in CMake. The script updates CMake and the installation examples,
commits the changes and pushes `main` and the annotated `vX.Y.Z` tag together.
A rejected push leaves both remote references unchanged.

The local command returns after the push. Check [Actions](https://github.com/baanmagnificatapps/serverkit/actions)
for publication status. A tag push starts the [build workflow](../.github/workflows/linux.yml)
automatically. The GitHub button calls the same build workflow directly.
Ordinary branch pushes, pull requests and manual runs of **ServerKit CI and
releases** run CI without publishing.

Linux CI runs the PostgreSQL integration tests. Both platforms test the
SDKs at the tagged commit. Once both pass, the workflow publishes the Linux
x86_64 SDK, universal macOS XCFramework ZIP and SHA-256 files. It downloads
the assets again and compares them with the tested builds. Ubuntu APT signing
and publication remain a separate step.

If a build fails after the push, the commit and tag remain. For a transient
failure, re-run the failed jobs in Actions. Use a newer version if code changes
are needed. To read the recorded result over Git, substitute your release tag.

```sh
git fetch origin refs/notes/serverkit-releases:refs/notes/serverkit-releases
git notes --ref=serverkit-releases show 'v0.6.0^{commit}'
```
