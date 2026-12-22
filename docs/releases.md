# serverkit releases

the `project(ServerKit VERSION …)` line in [CMakeLists.txt](../CMakeLists.txt) sets the sdk version. use three numbers in the order `major.minor.patch`.

| change | before 1.0.0 | from 1.0.0 |
|---|---|---|
| compatible fix | patch | patch |
| compatible feature | minor | minor |
| breaking change | minor | major |

when you raise a number, reset the numbers to its right to zero.

## use a release

for a first app, follow the [macos](../README.md#install-on-macos) or [ubuntu](../README.md#install-on-ubuntu) instructions. then [run the starter app](../README.md#run-your-first-app).

the [signed apt repository](https://serverkit.baanmagnificatapps.com/) has ubuntu 24.04 packages for amd64 and arm64.

to install by hand, download the archive for your system and its `.sha256` file from [github releases](https://github.com/baanmagnificatapps/serverkit/releases/tag/v0.7.2). run the commands below in the directory where you saved both files.

### macos 13 or later

the zip includes static frameworks for apple silicon and intel, the command line tools and the cmake sdk.

```sh
archive=serverkit-0.7.2-macOS-XCFrameworks.zip
shasum -a 256 -c "$archive.sha256" &&
  ditto -x -k "$archive" "$HOME/.local/serverkit/0.7.2"
```

to use the frameworks in xcode, open your target’s build settings and build phases.

1. under **link binary with libraries**, add `ServerKitCore.xcframework`, `ServerKitHTTP.xcframework` and `ServerKit.xcframework` from `serverkit/XCFrameworks`. choose **do not embed** for each static library.
2. link `Foundation` and `CoreFoundation`. enable arc and modules.
3. add `-ObjC` to **other linker flags** so the linker includes objective-c categories.
4. import `<ServerKit/ServerKit.h>`.

| feature | extra frameworks |
|---|---|
| sqlite | `DatabaseKit`, `SQLiteKit` and the system library `libsqlite3.tbd` |
| postgresql | `DatabaseKit` and `PostgresKit` |
| mcp | `MCPKit` and `ServerKitMCP` |
| views | `ViewKit` |
| tests | `ServerKitTesting` and `DatabaseKit` |

### linux x86_64

the sdk targets ubuntu 24.04. install the [gnustep build tools](linux.md) and `libsqlite3-dev` first.

```sh
archive=serverkit-0.7.2-Linux-x86_64.tar.gz
sha256sum -c "$archive.sha256" &&
  mkdir -p "$HOME/.local/serverkit/0.7.2" &&
  tar -xzf "$archive" -C "$HOME/.local/serverkit/0.7.2"
```

### command-line tools for manual archive installs

add the sdk to your path and check its version.

```sh
export PATH="$HOME/.local/serverkit/0.7.2/serverkit/bin:$PATH"
serverkit --version
```

keep each sdk in a separate directory. new apps record the exact sdk version in `CMakeLists.txt`. to use a specific release in an older app, replace its `find_package` line with this one.

```cmake
find_package(ServerKit 0.7.2 EXACT CONFIG REQUIRED)
```

to upgrade, put the new sdk first on `PATH` and update the version in the app. run `serverkit test` and `serverkit build`, then deploy the new binary. use a published archive or the tagged source if you need to repeat a build. development commits can share a version number.

## publish a release

merge the changes into `main` and wait for ci to pass. choose a version higher than the one in `CMakeLists.txt`.

the examples below use `0.6.0`. replace it with the version you want to publish.

### from a terminal

you need git, bash, python 3 and permission to push to `origin`. the first command previews the changes. the second pushes the release commit and tag.

```sh
./release.sh --dry-run 0.6.0
./release.sh 0.6.0
```

the script fetches `origin/main` and works in a temporary git worktree. local commits, staged files and other edits stay in your checkout. the script exits after the push. follow the build in [github actions](https://github.com/baanmagnificatapps/serverkit/actions).

after publication, run `git pull --ff-only` from a clean local `main` to get the release commit.

### from github

open [release serverkit](https://github.com/baanmagnificatapps/serverkit/actions/workflows/release.yml) in github actions. choose **run workflow**, select `main` and enter the version without the leading `v`.

the repository token needs permission to push to `main` and create tags.

### what happens next

1. [release.sh](../release.sh) updates the cmake version and install examples, then commits them. it pushes `main` and the annotated `vX.Y.Z` tag together. if git rejects the push, neither changes.
2. a tag push starts the [build workflow](../.github/workflows/linux.yml). the github release button calls it directly. ordinary branch pushes, pull requests and manual runs of **serverkit ci and releases** only run tests.
3. linux and macos build and test the tagged sdk. linux also runs the postgresql tests. follow progress in [actions](https://github.com/baanmagnificatapps/serverkit/actions).
4. after both pass, github publishes the linux x86_64 archive, the universal macos zip and the sha-256 files. the workflow downloads the files and compares them with the tested builds.

maintainers sign and publish the ubuntu packages separately.

if a build fails after the push, the commit and tag stay in place. retry a temporary failure in actions. if the sdk needs a code change, publish a new version.

to read the result over git, replace `v0.6.0` with the tag you want to check.

```sh
git fetch origin refs/notes/serverkit-releases:refs/notes/serverkit-releases
git notes --ref=serverkit-releases show 'v0.6.0^{commit}'
```
