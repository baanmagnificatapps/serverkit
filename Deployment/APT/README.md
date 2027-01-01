# Publishing ServerKit for Ubuntu 24.04

The [public repository](https://serverkit.baanmagnificatapps.com/) distributes the CLI and SDK in `serverkit` and its matching private libraries in `serverkit-runtime`. Users [register the repository once](../../README.md#install-on-ubuntu). APT checks the signature on the release metadata and the hashes of the package indexes and downloads.

## Configure the signing machine

Use Git, Bash, Python 3, [objcpm](https://github.com/baanmagnificatapps/objcpm), Docker with Linux AMD64 and ARM64 support, curl, GnuPG
(including gpgv), shasum and SSH. Keep the private signing key on this machine.
Set the origin locally in the repository. An SSH alias with its own key and port
is sufficient.

```sh
git config --local serverkit.aptHost serverkit-apt
```

For a user@host destination, set `serverkit.aptPort` and
`serverkit.aptIdentityFile` in local Git config as needed. `APT_HOST` overrides
the configured destination. The publisher uses noninteractive SSH with strict
host key checking.

Start Docker before running a release. For Colima, use `colima start` and
set `git config --local serverkit.aptDockerContext colima` once in this checkout.
An explicit `DOCKER_CONTEXT` or `DOCKER_HOST` takes precedence.

## Configure the Hetzner origin

Nginx serves `serverkit.baanmagnificatapps.com` directly from
`/srv/www/serverkit`. Keep the signing key on the Mac. The SSH account needs
write access to the existing repository directories and a home directory on
the same filesystem. To grant access once, log in as the publisher on Hetzner
and run

```sh
sudo find /srv/www/serverkit -xdev -type d -exec setfacl -m "u:$(id -un):rwx" {} +
```

This allows the publisher to replace site content, including the installer.
Use a trusted account. The command leaves ownership and file permissions
unchanged. Routine uploads run without sudo. From the signing Mac, run
`bash Deployment/APT/release.sh --check` to verify access.

The publisher extracts each upload into a private temporary directory under
the SSH user's home, locks the document root with `flock`, and verifies the
previous signed index before replacing files. Nginx needs no reload. Run `bash scripts/test-apt-origin.sh` to exercise
the receiver in an isolated Ubuntu container with Docker available.

## Publish or resume

Run `./release.sh X.Y.Z` on the signing Mac to publish the GitHub archives and
Ubuntu packages together. The [release guide](../../docs/releases.md) also
covers the GitHub-only entry point. For an existing verified release, run
`./release.sh --apt-only X.Y.Z`.

The publisher checks the workflow result for the exact tagged commit and
verifies the current repository signature and package hashes. It retains old
versions in the indexes and refuses downgrades. The SDK comes from a clean
archive of the tag. The packaging scripts and homepage template come from the
signing checkout. If the pinned runtime sources and build recipe still match,
the build reuses the published runtime libraries and licenses. Otherwise it
builds from the pinned sources with the Swift 6.0.3 toolchain.

Both packages use Debian revision 1 by default. To correct a packaging issue
with the same SDK, increment the revision, for example
`SERVERKIT_APT_REVISION=2 ./release.sh --apt-only 0.5.1`. Existing package files
are immutable. Retrying a published version repeats the live checks.

Each architecture must install from the staged repository, generate an app,
serve a request, pass tests and list routes before upload. The origin checks
for concurrent changes and installs packages and by-hash indexes before
switching the signed metadata. The same checks run against the public HTTPS
repository. Transient network failures can be retried using the APT-only
command. APT caches Ubuntu dependencies in per-architecture Docker volumes.
The local `build/apt/packages` and `build/apt/sources` directories are caches.

## Signing and operations

The public key in `serverkit.asc` has fingerprint `C4357553CAD1C02343AE00DCCC7EC9FEAE05BDD0`. The signing machine uses `~/.local/share/serverkit-apt/gnupg` or `SERVERKIT_APT_GNUPGHOME`. Restrict access to this directory and keep an encrypted offline backup. Only public files go to the origin. When rotating the key, distribute the updated source file and checksum to existing clients before switching signatures.

Keep caching disabled for APT metadata. The former LAN proxy examples and
user service are not used by the Hetzner publisher.
