#!/bin/sh
# Builds build/server/fortshell without any library that the host would need.
# The container has the static Fortran runtime, which Arch Linux lacks.
set -eu
root=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
fpm=https://github.com/fortran-lang/fpm/releases/download/v0.13.0/fpm-0.13.0-linux-x86_64-gcc-12
mkdir -p "$root/build/server"
docker run --rm -v "$root:/src:ro" -v "$root/build/server:/out" -e FPM_URL="$fpm" \
    -e OWNER="$(id -u):$(id -g)" gcc:16 sh -euc '
    curl -fsSL -o /usr/local/bin/fpm "$FPM_URL"
    chmod +x /usr/local/bin/fpm
    mkdir /work
    cp -r /src/fpm.toml /src/src /src/app /work
    cd /work
    fpm install --profile release --flag -fcheck=bounds --link-flag -static --prefix /work/installed
    install -o "${OWNER%:*}" -g "${OWNER#*:}" /work/installed/bin/fortshell /out/fortshell'
# The host has another C library than the container.
trial=$(mktemp -d)
trap 'rm -rf "$trial"' EXIT
"$root/build/server/fortshell" init --data "$trial/data" > /dev/null
echo "$root/build/server/fortshell"
