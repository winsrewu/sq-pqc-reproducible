#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# container-setup.sh - entry point of the pinned build container.
#
# Installs the build toolchain from a frozen Debian snapshot, then re-executes
# tools/build-sq-deb.sh as the invoking user so that artifacts are not owned by
# root.  This file is the single source of truth for the build environment; the
# local `--container` mode and CI both go through it.
#
# Environment: HOST_UID, HOST_GID, DEBIAN_SNAPSHOT (all required).
#
set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive

: "${HOST_UID:?}" "${HOST_GID:?}" "${DEBIAN_SNAPSHOT:?}"
command -v setpriv >/dev/null || { echo "setpriv missing in the image" >&2; exit 1; }

# Debian images ship no CA bundle (their own sources are plain http), and the
# snapshot redirects to a same-host path, so plain http works.  Integrity does
# not rest on TLS here: apt checks the GPG-signed Release files against the
# archive keyring baked into the pinned image.
rm -rf /etc/apt/sources.list /etc/apt/sources.list.d/*
cat >/etc/apt/sources.list <<EOF
deb [check-valid-until=no signed-by=/usr/share/keyrings/debian-archive-keyring.pgp] http://snapshot.debian.org/archive/debian/$DEBIAN_SNAPSHOT trixie main
deb [check-valid-until=no signed-by=/usr/share/keyrings/debian-archive-keyring.pgp] http://snapshot.debian.org/archive/debian-security/$DEBIAN_SNAPSHOT trixie-security main
EOF

# snapshot.debian.org occasionally stalls on a dead socket (Acquire::http::
# Timeout does not cover it), hence the hard per-attempt timeout and retries.
APT_OPTS=(-o Acquire::Retries=10 -o Acquire::http::Pipeline-Depth=0 -o Acquire::http::Timeout=30)
apt-get "${APT_OPTS[@]}" update -qq

# The image digest is supposed to describe the base layer completely: glibc,
# libc6-dev, libgcc-s1, dpkg, liblzma5 and the rest come from the image, while
# everything else comes from the snapshot.  apt would happily upgrade a base
# package if a dependency demanded it, which would silently invalidate the
# digest - so record the installed set and require the pre-existing versions to
# be untouched.
base_before="$(dpkg-query -W -f='${binary:Package} ${Version}\n' | LC_ALL=C sort)"

ok=0
for attempt in 1 2 3 4 5; do
    if timeout 600 apt-get "${APT_OPTS[@]}" install -y --no-install-recommends -qq \
            ca-certificates build-essential perl curl xz-utils pkg-config \
            libsqlite3-dev capnproto clang libclang-19-dev gnupg; then
        ok=1
        break
    fi
    echo "apt install attempt $attempt failed; retrying in 10s" >&2
    sleep 10
done
[[ "$ok" == 1 ]] || { echo "apt install failed after retries" >&2; exit 1; }

base_after="$(dpkg-query -W -f='${binary:Package} ${Version}\n' | LC_ALL=C sort)"
changed="$(join <(printf '%s\n' "$base_before") <(printf '%s\n' "$base_after") \
           | awk '$2 != $3' || true)"
if [[ -n "$changed" ]]; then
    {
        echo "apt changed the version of packages the image already shipped:"
        printf '%s\n' "$changed"
        echo "the image digest no longer describes the base layer;"
        echo "either pin the upgrade explicitly or move the image digest"
    } >&2
    exit 1
fi
echo "base layer unchanged: $(printf '%s\n' "$base_before" | wc -l) packages" >&2

exec setpriv --reuid="$HOST_UID" --regid="$HOST_GID" --clear-groups \
     /src/tools/build-sq-deb.sh "$@"
