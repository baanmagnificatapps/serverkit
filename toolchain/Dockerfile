# Ubuntu 24.04 with Clang and corelibs-libdispatch. Keep Swift Foundation
# headers out of the Objective-C compiler's header search path.
FROM swift:6.0.3-noble
ENV CC=clang CXX=clang++ OBJC=clang OBJCXX=clang++
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    build-essential cmake ninja-build git ca-certificates pkg-config python3 libffi-dev robin-map-dev openssl \
    libgnutls28-dev libicu-dev libxml2-dev libxslt1-dev libssl-dev curl \
    libsqlite3-dev libpq-dev zlib1g-dev && rm -rf /var/lib/apt/lists/*
COPY toolchain/bootstrap.sh /tmp/bootstrap.sh
RUN bash /tmp/bootstrap.sh
COPY scripts/ci-objcpm.sh /tmp/ci-objcpm.sh
RUN apt-get update && DEBIAN_FRONTEND=noninteractive bash /tmp/ci-objcpm.sh --tool-only && rm -rf /var/lib/apt/lists/*
WORKDIR /src
