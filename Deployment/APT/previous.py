"""Import only packages authenticated by the existing Noble repository."""
import hashlib
import re
import shutil
import subprocess
import sys
from pathlib import Path

base = "https://serverkit.baanmagnificatapps.com/apt/"
stage, cache, target = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3]
dist = "dists/noble/"


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def download(name, output, expected=None):
    subprocess.run(["curl", "-fsS", "--retry", "3", base + name, "-o", output], check=True)
    if expected and digest(output) != expected:
        sys.exit(f"Hash mismatch for {name}")


def version(s):
    if not re.fullmatch(r"\d+\.\d+\.\d+-\d+", s):
        sys.exit(f"Unsupported package version {s}")
    return tuple(map(int, re.split("[.-]", s)))


signed = stage / "InRelease"
download(dist + "InRelease", signed)
key = stage / "public.gpg"
subprocess.run(["gpg", "--batch", "--dearmor", "-o", key, Path(__file__).with_name("serverkit.asc")], check=True)
release = subprocess.check_output(["gpgv", "--keyring", key, "--output", "-", signed], text=True)
hashes = dict((name, sha) for sha, name in re.findall(r"^ ([a-f0-9]{64}) +\d+ (\S+)$", release, re.M))
latest = set()
for arch in ("amd64", "arm64"):
    name = f"main/binary-{arch}/Packages"
    index = stage / f"Packages-{arch}"
    download(dist + name, index, hashes[name])
    versions = {"serverkit": set(), "serverkit-runtime": set()}
    for paragraph in index.read_text().strip().split("\n\n"):
        fields = dict(line.split(": ", 1) for line in paragraph.splitlines() if ": " in line)
        package, ver = fields["Package"], fields["Version"]
        if version(ver) > version(target):
            sys.exit(f"Refusing to replace newer release {ver} with {target}")
        versions[package].add(ver)
        filename = f"{package}_{ver}_{arch}.deb"
        if fields["Filename"] != "pool/main/s/serverkit/" + filename or fields["Architecture"] != arch:
            sys.exit(f"Unexpected package path for {filename}")
        saved, output = cache / filename, stage / "packages" / filename
        if saved.is_file() and digest(saved) == fields["SHA256"]:
            shutil.copyfile(saved, output)
        else:
            download(fields["Filename"], output, fields["SHA256"])
    if not versions["serverkit"] or versions["serverkit"] != versions["serverkit-runtime"]:
        sys.exit(f"Incomplete repository for {arch}")
    latest.add(max(versions["serverkit"], key=version))
if len(latest) != 1:
    sys.exit("Repository architectures have different latest versions")
print(latest.pop())
