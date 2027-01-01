#!/bin/bash
# These caches are Docker volumes dedicated to Ubuntu dependencies.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
rm -f /etc/apt/apt.conf.d/docker-clean
rm -f /var/cache/apt/archives/serverkit*.deb /var/lib/apt/lists/serverkit.baanmagnificatapps.com_*
echo 'Acquire::Retries "3";' > /etc/apt/apt.conf.d/80serverkit-retries
apt-get update -o APT::Update::Error-Mode=any
