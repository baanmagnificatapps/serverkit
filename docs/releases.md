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

to install by hand, download the archive for your system and its `.sha256` file from [github releases](https://github.com/baanmagnificatapps/serverkit/releases/tag/v0.7.7). run the commands below in the directory where you saved both files.

### macos 13 or later

the zip includes static frameworks for apple silicon and intel, the command line tools and the cmake sdk.

```sh
archive=serverkit-0.7.7-macOS-XCFrameworks.zip
shasum -a 256 -c "$archive.sha256" &&
  ditto -x -k "$archive" "$HOME/.local/serverkit/0.7.7"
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
| mcp | `ServerKitMCP`, and [MCPKit from objcpm](mcp.md#add-mcp-to-an-existing-app) |
| views | `ViewKit` |
| tests | `ServerKitTesting` and `DatabaseKit` |

### linux x86_64

the sdk targets ubuntu 24.04. install the [gnustep build tools](linux.md) and `libsqlite3-dev` first.

```sh
archive=serverkit-0.7.7-Linux-x86_64.tar.gz
sha256sum -c "$archive.sha256" &&
  mkdir -p "$HOME/.local/serverkit/0.7.7" &&
  tar -xzf "$archive" -C "$HOME/.local/serverkit/0.7.7"
```

### command-line tools for manual archive installs

add the sdk to your path and check its version.

```sh
export PATH="$HOME/.local/serverkit/0.7.7/serverkit/bin:$PATH"
serverkit --version
```

keep each sdk in a separate directory. new apps record the exact sdk version in `CMakeLists.txt`. to use a specific release in an older app, replace its `find_package` line with this one.

```cmake
find_package(ServerKit 0.7.7 EXACT CONFIG REQUIRED)
```

to upgrade, put the new sdk first on `PATH` and update the version in the app. run `serverkit test` and `serverkit build`, then deploy the new binary. use a published archive or the tagged source if you need to repeat a build. development commits can share a version number.

## publish a release

merge the changes into `main` and wait for ci to pass. choose a version higher than the one in `CMakeLists.txt`.

the examples below use `0.6.0`. replace it with the version you want to publish.

### from a terminal

run the release on the mac that holds the apt signing key. you need git, bash, python 3 and permission to push to `origin`. the signing mac needs docker for both architectures, gnupg and ssh access to the apt host. the signing checkout has setup instructions in `Deployment/APT/README.md`. run `bash Deployment/APT/release.sh --check` to check the setup.

the first command previews the version changes. the second publishes the sdk archives and ubuntu packages. keep the terminal open until both live apt checks finish.

```sh
./release.sh --dry-run 0.6.0
./release.sh 0.6.0
```

the script fetches `origin/main` and works in a temporary git worktree. local commits, staged files and other edits stay in your checkout. it checks the signing setup before it pushes. use `./release.sh --github-only 0.6.0` to skip apt.

after publication, run `git pull --ff-only` from a clean local `main` to get the release commit.

### from github (sdk archives only)

open [release serverkit](https://github.com/baanmagnificatapps/serverkit/actions/workflows/release.yml) in github actions. choose **run workflow**, select `main` and enter the version without the leading `v`.

the repository token needs permission to push to `main` and create tags. github has no apt signing key. once the archives are ready, run the apt command below on the signing mac.

### what happens next

1. [release.sh](../release.sh) updates the cmake version and install examples, then commits them. it pushes `main` and the annotated `vX.Y.Z` tag together. if git rejects the push, neither changes.
2. a tag push starts the [build workflow](../.github/workflows/linux.yml). the github release button calls it directly. ordinary branch pushes, pull requests and manual runs of **serverkit ci and releases** only run tests.
3. linux and macos build and test the tagged sdk. linux also runs the postgresql tests. follow progress in [actions](https://github.com/baanmagnificatapps/serverkit/actions).
4. after both pass, github publishes the linux x86_64 archive, the universal macos zip and the sha-256 files. the workflow downloads the files and compares them with the tested builds.
5. the terminal script waits up to an hour for the result over git. it builds the ubuntu packages from the same commit, signs them locally and tests both architectures in containers. it then publishes the packages and repeats the checks against the live repository.

### retry apt publication

if apt publication stops after github has published the archives, fix the reported error and run this command with the existing version.

```sh
./release.sh --apt-only 0.6.0
```

if the packages are already live, the command checks them without replacing them. an apt failure leaves the github downloads available.

if a build fails after the push, the commit and tag stay in place. retry a temporary failure in actions. if the sdk needs a code change, publish a new version.

to read the result over git, replace `v0.6.0` with the tag you want to check.

```sh
git fetch origin refs/notes/serverkit-releases:refs/notes/serverkit-releases
git notes --ref=serverkit-releases show 'v0.6.0^{commit}'
```
