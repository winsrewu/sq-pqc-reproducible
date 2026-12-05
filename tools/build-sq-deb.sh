#!/usr/bin/env bash
#
# build-sq-deb.sh - bit-reproducible Debian package of Sequoia `sq` (PQC).
#
# Two runs of the same pinned inputs must produce the same bytes.  What that
# takes, and where it is enforced below:
#
#   inputs     every input pinned by SHA-256; the OpenSSL tarball additionally
#              by its detached PGP signature, against a vendored release key
#              and a pinned fingerprint (tools/keys/openssl-release.asc)
#   openssl    built with --prefix=/usr and installed through DESTDIR, so the
#              build directory cannot leak into ENGINESDIR/MODULESDIR/buildinfo
#   rust       exact toolchain version, private CARGO_HOME/RUSTUP_HOME, and
#              CARGO_TARGET_DIR pinned - `cargo install` otherwise builds in
#              cargo-install<random> and bakes that path into generated
#              sources (sequoia's lalrpop grammar.rs ended up in .rodata)
#   paths      --remap-path-prefix=$WORK=/build, work tree fully self-contained
#   deb        SOURCE_DATE_EPOCH for tar + ar timestamps, sorted md5sums,
#              uniform compression, root:root ownership
#   guards     the build fails if the work path leaks into a binary or if the
#              sq RUNPATH is anything but the packaged library directory
#
# The package is self-contained: the libcrypto/libssl that sq was linked
# against ship in /usr/lib/sq and are found through an absolute RUNPATH, so the
# crypto implementation that executes is the one built here - not the host's.
#
# Usage:
#   tools/build-sq-deb.sh                     build into ./.build-sq, ./dist
#   tools/build-sq-deb.sh --container         build in the pinned Debian image
#   tools/build-sq-deb.sh --container --verify  build twice, assert identical
#   tools/build-sq-deb.sh --work DIR --outdir DIR [--no-smoke]
#   tools/build-sq-deb.sh --print-pins
#
# --container is what CI runs; the image digest and apt snapshot live here, so
# a local build and a CI build are the same environment (verified: both gave
# sq-pqc_1.5.1-1_amd64.deb  sha256 6acb715c...ceba).
#
# Build host needs: docker (for --container), or for a bare build:
#   build-essential perl curl ca-certificates pkg-config libsqlite3-dev
#   capnproto clang libclang-19-dev gnupg dpkg-dev  [clang must be pinned:
#   libclang >= 22 makes bindgen 0.71.1 emit opaque structs that break ossl]
#
# SPDX-License-Identifier: MIT
set -Eeuo pipefail
umask 022
export TZ=UTC LC_ALL=C LANG=C

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(dirname "$SCRIPT_DIR")"

# --- pinned inputs ---------------------------------------------------------
# Latest stable release (2026-11-26); it carries the RFC 9980 PQC suites, so
# the 1.4.0-pqc.1 pre-release is no longer needed.
SQ_VERSION="${SQ_VERSION:-1.5.1}"
SQ_CRATE_SHA256="${SQ_CRATE_SHA256:-4595a9049928871805149af80f27311fa7c735e3dfe53c91f738e04cddf195f1}"

# OpenSSL 3.5 is the LTS line (supported to 2030-04-08).  The 3.6 series is
# not LTS (13 months), which is why it is not used.
OPENSSL_VERSION="${OPENSSL_VERSION:-3.5.10}"
OPENSSL_SHA256="${OPENSSL_SHA256:-809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03}"
OPENSSL_SIGNER_PRIMARY_FPR="${OPENSSL_SIGNER_PRIMARY_FPR:-B146647E45A7B33947AB226B2A2C87D161692D40}"
OPENSSL_SIGNER_KEY="${OPENSSL_SIGNER_KEY:-$SCRIPT_DIR/keys/openssl-release.asc}"

# Rust has no LTS channel; the only defensible pin is an exact stable version.
RUST_VERSION="${RUST_VERSION:-1.100.1}"
RUSTUP_INIT_SHA256="${RUSTUP_INIT_SHA256:-b1c8cb14e30889e7e2999e6b69e62d9e9b9ffc0f4df8180564d306d9680e6c55}"

# Fixed build timestamp (2025-11-13T16:03:48Z).  The value is arbitrary; what
# matters is that it never changes between runs.
SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-1763049828}"
export SOURCE_DATE_EPOCH

# The build environment.  Shared by --container and by CI.
SQ_BUILD_IMAGE="${SQ_BUILD_IMAGE:-debian:13-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0}"
DEBIAN_SNAPSHOT="${DEBIAN_SNAPSHOT:-20261201T000000Z}"

# --- layout ----------------------------------------------------------------
PKG_NAME="${PKG_NAME:-sq-pqc}"
MAINTAINER="${MAINTAINER:-capauth reproducible build <build@capauth.invalid>}"
LIB_DIR="${LIB_DIR:-/usr/lib/sq}"
JOBS="${JOBS:-$(nproc 2>/dev/null || echo 2)}"

WORK="${WORK:-$PWD/.build-sq}"
OUTDIR="${OUTDIR:-$PWD/dist}"
VERIFY=0
SMOKE=1
CONTAINER=0

DEB_VERSION="${SQ_VERSION//-/\~}-1"        # 1.4.0-pqc.1 -> 1.4.0~pqc.1-1

log()  { printf '==> %s\n' "$*" >&2; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die()  { printf 'error: %s\n' "$*" >&2; exit 1; }
trap 'die "failed at line $LINENO: $BASH_COMMAND"' ERR

usage() {
    sed -n '2,/^set -Eeuo/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//; $d'
    exit 0
}

while (($#)); do
    case "$1" in
        --work)       WORK="${2:?--work needs a value}"; shift 2 ;;
        --work=*)     WORK="${1#*=}"; shift ;;
        --outdir)     OUTDIR="${2:?--outdir needs a value}"; shift 2 ;;
        --outdir=*)   OUTDIR="${1#*=}"; shift ;;
        --verify)     VERIFY=1; shift ;;
        --no-smoke)   SMOKE=0; shift ;;
        --container)  CONTAINER=1; shift ;;
        --print-pins) PRINT_PINS=1; shift ;;
        -h|--help)    usage ;;
        *)            die "unknown argument: $1 (try --help)" ;;
    esac
done

print_pins() {
    cat <<EOF
sq               $SQ_VERSION
sq crate sha256  $SQ_CRATE_SHA256
openssl          $OPENSSL_VERSION
openssl sha256   $OPENSSL_SHA256
openssl signer   $OPENSSL_SIGNER_PRIMARY_FPR
rustc            $RUST_VERSION
rustup-init sha   $RUSTUP_INIT_SHA256
source_date_epoch $SOURCE_DATE_EPOCH
package          ${PKG_NAME}_${DEB_VERSION}
EOF
}

if [[ "${PRINT_PINS:-0}" == 1 ]]; then
    print_pins
    exit 0
fi

# --- helpers ---------------------------------------------------------------
fetch() {                                   # fetch URL DEST [SHA256]
    local url="$1" dest="$2" want="${3:-}" got
    if [[ -f "$dest" ]] && { [[ -z "$want" ]] || \
         [[ "$(sha256sum "$dest" | cut -d' ' -f1)" == "$want" ]]; }; then
        return 0
    fi
    log "download $(basename "$dest")"
    curl --fail --silent --show-error --location \
         --proto '=https' --tlsv1.2 --retry 3 --retry-delay 2 \
         --output "$dest.part" "$url"
    got="$(sha256sum "$dest.part" | cut -d' ' -f1)"
    [[ -z "$want" || "$got" == "$want" ]] \
        || die "sha256 mismatch for $url: got $got want $want"
    mv -f "$dest.part" "$dest"
}

canon_dirs() {
    mkdir -p "$WORK/dl" "$OUTDIR"
    WORK="$(cd "$WORK" && pwd -P)"
    OUTDIR="$(cd "$OUTDIR" && pwd -P)"
    export TMPDIR="$WORK/tmp"
    mkdir -p "$TMPDIR"
}

# --- preflight -------------------------------------------------------------
preflight() {
    local c missing=()
    for c in curl tar gzip xz make perl gcc clang ar objdump readelf gpg \
             dpkg-deb dpkg sha256sum sort find install; do
        command -v "$c" >/dev/null 2>&1 || missing+=("$c")
    done
    ((${#missing[@]} == 0)) || die "missing commands: ${missing[*]}"

    # bindgen talks to libclang; pin the choice instead of taking whatever
    # llvm-* happens to be installed.
    if [[ -z "${LIBCLANG_PATH:-}" ]]; then
        local d
        for d in /usr/lib/llvm-19/lib /usr/lib/llvm-20/lib /usr/lib/llvm-18/lib; do
            [[ -e "$d/libclang.so" || -e "$d/libclang.so.1" ]] && LIBCLANG_PATH="$d" && break
        done
    fi
    [[ -n "${LIBCLANG_PATH:-}" ]] \
        || die "no libclang found; install libclang-19-dev or set LIBCLANG_PATH"

    [[ "$SOURCE_DATE_EPOCH" =~ ^[0-9]+$ ]] || die "SOURCE_DATE_EPOCH must be an integer"
    [[ "$WORK" != *" "* && "$OUTDIR" != *" "* ]] || die "paths must not contain spaces"
    [[ "$(uname -m)" == x86_64 ]] || die "x86_64 only (got $(uname -m))"
    [[ -z "${RUSTC_WRAPPER:-}" ]] \
        || die "RUSTC_WRAPPER is set ($RUSTC_WRAPPER); it breaks reproducibility"
    [[ -z "${RUSTFLAGS:-}" ]] || warn "ignoring inherited RUSTFLAGS: $RUSTFLAGS"
    log "libclang: $(clang --version | sed -n 1p) [$LIBCLANG_PATH]"
}

# --- OpenSSL ---------------------------------------------------------------
verify_openssl_signature() {
    local tar="$1" sig="$WORK/dl/openssl-$OPENSSL_VERSION.tar.gz.asc"
    [[ -f "$OPENSSL_SIGNER_KEY" ]] || die "release key not found: $OPENSSL_SIGNER_KEY"
    fetch "https://www.openssl.org/source/openssl-$OPENSSL_VERSION.tar.gz.asc" "$sig"

    export GNUPGHOME="$WORK/gnupg"
    rm -rf "$GNUPGHOME"; mkdir -p -m 700 "$GNUPGHOME"
    gpg --batch --quiet --import "$OPENSSL_SIGNER_KEY" 2>/dev/null \
        || die "cannot import the OpenSSL release key"

    local status primary
    status="$(gpg --batch --status-fd 1 --verify "$sig" "$tar" 2>/dev/null)" \
        || die "OpenSSL tarball signature verification FAILED"
    primary="$(printf '%s\n' "$status" \
        | awk '$2 == "VALIDSIG" {print $NF; exit}')"
    [[ "$primary" == "$OPENSSL_SIGNER_PRIMARY_FPR" ]] \
        || die "signed by ${primary:-nobody}, expected $OPENSSL_SIGNER_PRIMARY_FPR"
    log "OpenSSL signature OK ($primary)"
}

build_openssl() {
    local dl="$WORK/dl" src="$WORK/openssl-$OPENSSL_VERSION" stage="$WORK/openssl-stage"

    fetch "https://www.openssl.org/source/openssl-$OPENSSL_VERSION.tar.gz" \
          "$dl/openssl-$OPENSSL_VERSION.tar.gz" "$OPENSSL_SHA256"
    verify_openssl_signature "$dl/openssl-$OPENSSL_VERSION.tar.gz"

    rm -rf "$src" "$stage"
    tar -xzf "$dl/openssl-$OPENSSL_VERSION.tar.gz" -C "$WORK"

    # No -ffile-prefix-map: OpenSSL compiles relative paths, and a flag
    # containing the build directory would itself land in buildinfo.
    log "configuring OpenSSL $OPENSSL_VERSION (prefix=/usr, DESTDIR staged)"
    # no-autoload-config: libcrypto must not read the host's openssl.cnf during
    # global init (the path native-tls/openssl-sys would use).  Note this does
    # NOT make sq config-free: sequoia-openpgp 2.5.0 explicitly calls
    # load_default_configuration() on its own libctx, so OPENSSL_CONF is still
    # honoured - see README "Host interactions".
    ( cd "$src" && ./Configure --prefix=/usr --libdir=lib/sq --openssldir=/etc/ssl \
          --release shared no-tests no-docs no-apps no-engine no-autoload-config \
          >"$WORK/openssl-configure.log" 2>&1 ) \
        || die "OpenSSL Configure failed (see $WORK/openssl-configure.log)"

    log "building OpenSSL ($JOBS jobs)"
    make -C "$src" -j"$JOBS" >"$WORK/openssl-build.log" 2>&1 \
        || die "OpenSSL build failed (see $WORK/openssl-build.log)"
    make -C "$src" install_sw DESTDIR="$stage" >"$WORK/openssl-install.log" 2>&1 \
        || die "OpenSSL install failed (see $WORK/openssl-install.log)"

    OSSL_LIB="$stage/usr/lib/sq"
    OSSL_INC="$stage/usr/include"
    [[ -f "$OSSL_LIB/libcrypto.so.3" ]] || die "libcrypto.so.3 not installed"
    grep -qa "OpenSSL $OPENSSL_VERSION" "$OSSL_LIB/libcrypto.so.3" \
        || die "libcrypto is not $OPENSSL_VERSION"
    grep -qaF "$WORK/" "$OSSL_LIB/libcrypto.so.3" \
        && die "build path leaked into libcrypto.so.3"
    log "libcrypto: $(sha256sum "$OSSL_LIB/libcrypto.so.3" | cut -d' ' -f1)"
}

# --- Rust toolchain + sq ---------------------------------------------------
install_rust() {
    export RUSTUP_HOME="$WORK/rustup" CARGO_HOME="$WORK/cargo" HOME="$WORK/home"
    mkdir -p "$HOME"

    fetch "https://static.rust-lang.org/rustup/dist/x86_64-unknown-linux-gnu/rustup-init" \
          "$WORK/dl/rustup-init" "$RUSTUP_INIT_SHA256"
    chmod 0755 "$WORK/dl/rustup-init"

    log "installing rustc $RUST_VERSION"
    "$WORK/dl/rustup-init" -y --no-modify-path --profile minimal \
        --default-toolchain "$RUST_VERSION" >"$WORK/rustup.log" 2>&1 \
        || die "rustup failed (see $WORK/rustup.log)"

    local v
    v="$("$CARGO_HOME/bin/rustc" -vV | sed -n 's/^release: //p')"
    [[ "$v" == "$RUST_VERSION" ]] || die "rustc is $v, expected $RUST_VERSION"
}

build_sq() {
    local install_root="$WORK/install" view="$WORK/openssl-prefix"
    rm -rf "$install_root" "$view"
    mkdir -p "$view"
    ln -s "$OSSL_LIB" "$view/lib"
    ln -s "$OSSL_INC" "$view/include"

    # sq also pulls native-tls -> openssl-sys; point it at the staged OpenSSL
    # so it can never fall back to the distro's libssl.
    export PATH="$CARGO_HOME/bin:$PATH"
    export OPENSSL_DIR="$view" OPENSSL_LIB_DIR="$OSSL_LIB" OPENSSL_INCLUDE_DIR="$OSSL_INC"
    export BINDGEN_EXTRA_CLANG_ARGS="-I$OSSL_INC"
    export CPATH="$OSSL_INC" C_INCLUDE_PATH="$OSSL_INC"
    export LIBRARY_PATH="$OSSL_LIB${LIBRARY_PATH:+:$LIBRARY_PATH}"
    export LIBCLANG_PATH
    export CARGO_TARGET_DIR="$WORK/target"

    local rustflags="-C strip=symbols -C codegen-units=1"
    rustflags+=" --remap-path-prefix=$WORK=/build"
    rustflags+=" -C link-arg=-L$OSSL_LIB"
    rustflags+=" -C link-arg=-Wl,-rpath,$LIB_DIR"
    rustflags+=" -C link-arg=-Wl,--enable-new-dtags"

    log "building sequoia-sq $SQ_VERSION (locked, crypto-openssl)"
    env RUSTFLAGS="$rustflags" CARGO_INCREMENTAL=0 CARGO_NET_RETRY=5 \
        "$CARGO_HOME/bin/cargo" install sequoia-sq \
            --version "$SQ_VERSION" --locked --root "$install_root" \
            --no-default-features --features crypto-openssl \
            >"$WORK/cargo-install.log" 2>&1 \
        || die "cargo install failed (see $WORK/cargo-install.log)"

    SQ_BIN="$install_root/bin/sq"
    [[ -x "$SQ_BIN" ]] || die "sq binary not produced"

    # The crate cargo compiled must be the exact bytes we pinned.
    local crate
    crate="$(find "$CARGO_HOME/registry/cache" -name "sequoia-sq-$SQ_VERSION.crate" -print -quit)"
    [[ -n "$crate" ]] || die "cargo did not download sequoia-sq-$SQ_VERSION.crate"
    [[ "$(sha256sum "$crate" | cut -d' ' -f1)" == "$SQ_CRATE_SHA256" ]] \
        || die "sequoia-sq crate checksum mismatch"

    grep -qaF "$WORK/" "$SQ_BIN" && die "build path $WORK/ leaked into the sq binary"
    local runpath
    runpath="$(readelf -d "$SQ_BIN" | sed -n 's/.*(RUNPATH).*\[\(.*\)\]/\1/p')"
    [[ "$runpath" == "$LIB_DIR" ]] \
        || die "unexpected RUNPATH '$runpath' (want $LIB_DIR)"
}

# Record the exact crate set that was compiled.  Cargo already verifies each
# download against the index checksum; this makes the transitive closure
# auditable afterwards and fails if a cached crate disagrees with Cargo.lock.
record_cargo_deps() {
    local lock map cache f stem want got count=0
    lock="$(find "$CARGO_HOME/registry/src" -name Cargo.lock \
             -path "*sequoia-sq-$SQ_VERSION/*" -print -quit)"
    [[ -n "$lock" ]] || die "cannot find the Cargo.lock cargo used"
    cp "$lock" "$OUTDIR/Cargo.lock"

    map="$WORK/cargo-lock.txt"
    awk '
        /^\[\[package\]\]/ { n=""; v=""; c="" }
        /^name = /     { n=$3; gsub(/"/, "", n) }
        /^version = /  { v=$3; gsub(/"/, "", v) }
        /^checksum = / { c=$3; gsub(/"/, "", c); if (c != "") print n "-" v, c }
    ' "$lock" >"$map"

    cache="$CARGO_HOME/registry/cache"
    : >"$OUTDIR/cargo-deps.txt"
    while IFS= read -r f; do
        stem="$(basename "$f" .crate)"
        if [[ "$stem" == "sequoia-sq-$SQ_VERSION" ]]; then
            # the root package has no checksum in its own lock; its hash is
            # pinned separately and already checked in build_sq
            want="$SQ_CRATE_SHA256"
        else
            want="$(awk -v s="$stem" '$1 == s {print $2; exit}' "$map")"
            [[ -n "$want" ]] || die "crate $stem is not in Cargo.lock"
        fi
        got="$(sha256sum "$f" | cut -d' ' -f1)"
        [[ "$got" == "$want" ]] || die "crate $stem does not match Cargo.lock"
        printf '%s  %s\n' "$got" "$stem" >>"$OUTDIR/cargo-deps.txt"
        count=$((count + 1))
    done < <(find "$cache" -name '*.crate' | LC_ALL=C sort)
    [[ "$count" -gt 0 ]] || die "no cached crates found"
    log "cargo dependencies: $count crates, all matching Cargo.lock"
}

smoke_test() {
    local d="$WORK/smoke"
    rm -rf "$d"; mkdir -p "$d"
    export LD_LIBRARY_PATH="$OSSL_LIB"
    printf 'reproducible build smoke test\n' >"$d/msg.txt"

    log "smoke test: PQC key generation, signing, verification"
    "$SQ_BIN" version >"$d/version.txt" 2>&1 || die "sq version failed"
    "$SQ_BIN" key generate --own-key --rev-cert "$d/key.rev" \
        --profile rfc9580 --cipher-suite mldsa87-ed448 --without-password \
        --name Alice --email alice@example.org --output "$d/key.pgp" \
        >"$d/keygen.log" 2>&1 || die "sq key generate failed (see $d/keygen.log)"
    "$SQ_BIN" inspect "$d/key.pgp" >"$d/inspect.txt" 2>&1 || die "sq inspect failed"
    grep -qi 'ML-DSA-87' "$d/inspect.txt" \
        || die "generated key is not ML-DSA-87 (see $d/inspect.txt)"
    "$SQ_BIN" sign --signer-file "$d/key.pgp" \
        --signature-file "$d/msg.sig" "$d/msg.txt" >"$d/sign.log" 2>&1 \
        || die "sq sign failed (see $d/sign.log)"
    "$SQ_BIN" verify --signer-file "$d/key.pgp" \
        --signature-file "$d/msg.sig" "$d/msg.txt" >"$d/verify.log" 2>&1 \
        || die "sq verify failed (see $d/verify.log)"
    printf 'tampered\n' >"$d/tampered.txt"
    "$SQ_BIN" verify --signer-file "$d/key.pgp" \
        --signature-file "$d/msg.sig" "$d/tampered.txt" >/dev/null 2>&1 \
        && die "sq verify accepted tampered input"
    unset LD_LIBRARY_PATH
}

# --- packaging -------------------------------------------------------------
stage_deb() {
    STAGE="$WORK/stage"
    rm -rf "$STAGE"
    install -d "$STAGE/DEBIAN" "$STAGE/usr/bin" "$STAGE$LIB_DIR" \
               "$STAGE/usr/share/doc/$PKG_NAME"
    install -m 0755 "$SQ_BIN" "$STAGE/usr/bin/sq"

    # Ship the OpenSSL libraries sq needs, and map every other NEEDED entry to
    # a Debian package.  Anything unknown aborts: a package must not silently
    # acquire a dependency.
    local needed lib extra="" shipped other n glibc_max installed_size depends
    local shipped_s needed_s
    needed="$(readelf -d "$SQ_BIN" | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p')"
    needed_s=" $(printf '%s' "$needed" | tr '\n' ' ') "
    for lib in $needed; do
        case "$lib" in
            libcrypto.so.*|libssl.so.*)
                [[ -f "$OSSL_LIB/$lib" ]] || die "needed $lib missing from $OSSL_LIB"
                install -m 0644 "$OSSL_LIB/$lib" "$STAGE$LIB_DIR/$lib" ;;
            libc.so.*|libm.so.*|libpthread.so.*|libdl.so.*|librt.so.*|ld-linux-*.so.*) ;;
            libgcc_s.so.*)   extra+=", libgcc-s1" ;;
            libsqlite3.so.*) extra+=", libsqlite3-0" ;;
            libz.so.1)       extra+=", zlib1g" ;;
            *) die "unexpected shared library dependency: $lib" ;;
        esac
    done

    # DT_RUNPATH is not transitive: a shipped library must not need another
    # shipped library that sq itself does not link directly, or the loader
    # would fall back to the host's copy.
    shipped="$(cd "$STAGE$LIB_DIR" && ls -1)"
    shipped_s=" $(printf '%s' "$shipped" | tr '\n' ' ') "
    for other in $shipped; do
        for n in $(readelf -d "$STAGE$LIB_DIR/$other" \
                   | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p'); do
            if [[ "$shipped_s" == *" $n "* && "$needed_s" != *" $n "* ]]; then
                die "$other needs $n, which sq does not link directly"
            fi
        done
    done

    installed_size="$(cd "$STAGE" && du -sk --exclude=DEBIAN . | cut -f1)"
    # The floor must cover the shipped libcrypto/libssl too, not just sq.
    glibc_max="$(
        { objdump -T "$SQ_BIN"
          for lib in "$STAGE$LIB_DIR"/*; do objdump -T "$lib"; done
        } | grep -o 'GLIBC_[0-9][0-9.]*' | sed 's/^GLIBC_//' | sort -V | tail -1)"
    [[ -n "$glibc_max" ]] || die "could not determine the glibc baseline"
    depends="libc6 (>= $glibc_max)${extra}"

    cat >"$STAGE/DEBIAN/control" <<EOF
Package: $PKG_NAME
Version: $DEB_VERSION
Architecture: $(dpkg --print-architecture)
Maintainer: $MAINTAINER
Installed-Size: $installed_size
Depends: $depends
Conflicts: sq
Section: utils
Priority: optional
Homepage: https://sequoia-pgp.org/
Description: Sequoia PGP command line tool with post-quantum cipher suites
 sq is the Sequoia PGP command line tool.  This is the upstream stable
 release 1.5.1, which includes the RFC 9980 composite post-quantum
 suites (ML-DSA-65+Ed25519, ML-DSA-87+Ed448, ML-KEM-768+X25519,
 ML-KEM-1024+X448).
 .
 It is linked against a pinned OpenSSL $OPENSSL_VERSION that is shipped in
 $LIB_DIR and located through an absolute RUNPATH, so the crypto
 implementation that executes is the one that was built here - not whatever
 libcrypto the host happens to provide.
EOF

    cat >"$STAGE/usr/share/doc/$PKG_NAME/copyright" <<EOF
Format: https://www.debian.org/doc/packaging-manuals/copyright-format/1.0/
Upstream-Name: sequoia-sq
Source: https://crates.io/crates/sequoia-sq/$SQ_VERSION

Files: *
Copyright: 2018-2025 Sequoia PGP contributors
License: LGPL-2.0-or-later
 This package is an unmodified build of the crates.io release
 sequoia-sq $SQ_VERSION.  It is distributed under the GNU Lesser General
 Public License, version 2.0 or (at your option) any later version.
 .
 On Debian systems the complete text of the LGPL-2.1 can be found in
 /usr/share/common-licenses/LGPL-2.1.

Files: usr/lib/sq/libcrypto.so.3
       usr/lib/sq/libssl.so.3
Copyright: 1998-2025 The OpenSSL Project Authors
License: Apache-2.0
 Built from openssl-$OPENSSL_VERSION.tar.gz; see
 /usr/share/doc/libssl3/copyright on a Debian system for the full text.
EOF

    local changelog="$STAGE/usr/share/doc/$PKG_NAME/changelog.Debian"
    cat >"$changelog" <<EOF
$PKG_NAME ($DEB_VERSION) unstable; urgency=medium

  * Reproducible build of sequoia-sq $SQ_VERSION against
    OpenSSL $OPENSSL_VERSION.

 -- $MAINTAINER  $(date -u -d "@$SOURCE_DATE_EPOCH" '+%a, %d %b %Y %H:%M:%S +0000')
EOF
    gzip -9n "$changelog"

    # md5sums: sorted, no "./" prefix, DEBIAN excluded.
    ( cd "$STAGE" && find . -path ./DEBIAN -prune -o -type f -print \
        | sed 's|^\./||' | LC_ALL=C sort \
        | while IFS= read -r f; do
              printf '%s  %s\n' "$(md5sum "$f" | cut -d' ' -f1)" "$f"
          done ) >"$STAGE/DEBIAN/md5sums"

    # dpkg-deb does not clamp tar entry mtimes to SOURCE_DATE_EPOCH.
    find "$STAGE" -exec touch -h -d "@$SOURCE_DATE_EPOCH" {} +
}

build_deb() {
    DEB="$OUTDIR/${PKG_NAME}_${DEB_VERSION}_$(dpkg --print-architecture).deb"
    log "packaging $(basename "$DEB")"
    dpkg-deb --root-owner-group --uniform-compression -Zxz -z6 \
             --build "$STAGE" "$DEB" >/dev/null || die "dpkg-deb failed"

    [[ "$(dpkg-deb -f "$DEB" Package)"      == "$PKG_NAME"    ]] \
        || die "unexpected Package field"
    [[ "$(dpkg-deb -f "$DEB" Version)"      == "$DEB_VERSION" ]] \
        || die "unexpected Version field"
    [[ "$(dpkg-deb -f "$DEB" Architecture)" == "$(dpkg --print-architecture)" ]] \
        || die "unexpected Architecture field"
}

# The environment is not part of the reproducible set; it exists so a local
# build can be diffed against a CI build and the difference explained.
write_metadata() {
    local base sha body
    base="$(basename "$DEB")"
    sha="$(sha256sum "$DEB" | cut -d' ' -f1)"
    printf '%s  %s\n' "$sha" "$base" >"$OUTDIR/$base.sha256"

    cat >"$OUTDIR/buildinfo.txt" <<EOF
sq               $SQ_VERSION
sq crate sha256  $SQ_CRATE_SHA256
openssl          $OPENSSL_VERSION
openssl sha256   $OPENSSL_SHA256
openssl signer   $OPENSSL_SIGNER_PRIMARY_FPR
rustc            $RUST_VERSION
rustup-init sha   $RUSTUP_INIT_SHA256
source_date_epoch $SOURCE_DATE_EPOCH
package          $base
sha256           $sha
EOF

    body="$(
        echo "uname:    $(uname -srm)"
        echo "distro:   $( . /etc/os-release 2>/dev/null && echo "$PRETTY_NAME" || echo unknown)"
        echo "gcc:      $(gcc -dumpfullversion 2>/dev/null || echo n/a)"
        echo "ld:       $(ld --version 2>/dev/null | sed -n 1p)"
        echo "glibc:    $(ldd --version 2>/dev/null | sed -n 1p)"
        echo "dpkg-deb: $(dpkg-deb --version 2>/dev/null | sed -n 1p)"
        echo "xz:       $(xz --version 2>/dev/null | sed -n 1p)"
        echo "rustc:    $("$CARGO_HOME/bin/rustc" -vV 2>/dev/null | tr '\n' ' ')"
    )"
    printf '%s\nfingerprint: %s\n' "$body" \
        "$(printf '%s\n' "$body" | sha256sum | cut -d' ' -f1)" \
        >"$OUTDIR/environment.txt"

    log "artifact: $DEB"
    log "sha256:   $sha"
    printf '%s\n' "$DEB"
}

# --- containerised build ---------------------------------------------------
run_container() {
    local engine
    if command -v docker >/dev/null 2>&1; then engine=docker
    elif command -v podman >/dev/null 2>&1; then engine=podman
    else die "neither docker nor podman found; drop --container or install one"
    fi

    canon_dirs
    local inner=(--work /work --outdir /out)
    [[ "$VERIFY" == 1 ]] && inner+=(--verify)
    [[ "$SMOKE" == 0 ]] && inner+=(--no-smoke)

    # Forward a proxy only if the host needed one, plus any pin overrides.
    local envs=(-e "HOST_UID=$(id -u)" -e "HOST_GID=$(id -g)"
                -e "SQ_DEB_IN_CONTAINER=1" -e "DEBIAN_SNAPSHOT=$DEBIAN_SNAPSHOT")
    local v
    for v in HTTPS_PROXY HTTP_PROXY NO_PROXY https_proxy http_proxy no_proxy \
             SQ_VERSION SQ_CRATE_SHA256 OPENSSL_VERSION OPENSSL_SHA256 \
             OPENSSL_SIGNER_PRIMARY_FPR RUST_VERSION RUSTUP_INIT_SHA256 \
             SOURCE_DATE_EPOCH PKG_NAME MAINTAINER LIB_DIR JOBS; do
        [[ -n "${!v:-}" ]] && envs+=(-e "$v=${!v}")
    done

    log "building in $SQ_BUILD_IMAGE (apt snapshot $DEBIAN_SNAPSHOT)"
    "$engine" run --rm -i "${envs[@]}" \
        -v "$REPO_ROOT:/src:ro" -v "$WORK:/work" -v "$OUTDIR:/out" \
        -w /src "$SQ_BUILD_IMAGE" \
        bash /src/tools/container-setup.sh "${inner[@]}"
}

# --- driver ----------------------------------------------------------------
run_build() {
    WORK="$1" OUTDIR="$2"
    canon_dirs
    preflight
    build_openssl
    install_rust
    build_sq
    record_cargo_deps
    if [[ "$SMOKE" == 1 ]]; then
        smoke_test
    fi
    stage_deb
    build_deb
    write_metadata
}

if [[ "$CONTAINER" == 1 ]]; then
    [[ -z "${SQ_DEB_IN_CONTAINER:-}" ]] \
        || die "--container must not be used inside the build container"
    run_container
    exit 0
fi

if [[ "$VERIFY" == 1 ]]; then
    log "reproducibility check: two builds, different work directories"
    ( run_build "$WORK/a" "$OUTDIR/a" )
    ( run_build "$WORK/b" "$OUTDIR/b" )
    a="$(find "$OUTDIR/a" -maxdepth 1 -name '*.deb' -print -quit)"
    b="$(find "$OUTDIR/b" -maxdepth 1 -name '*.deb' -print -quit)"
    [[ -n "$a" && -n "$b" ]] || die "verify: no .deb produced"
    cmp -s "$a" "$b" || die "artifacts differ between the two builds"
    cmp -s "$OUTDIR/a/buildinfo.txt" "$OUTDIR/b/buildinfo.txt" \
        || die "buildinfo differs between the two builds"
    log "bit-identical: $(sha256sum "$a" | cut -d' ' -f1)"
    cp -f "$a" "$OUTDIR/"
    cp -f "${a}.sha256" "$OUTDIR/"
    cp -f "$OUTDIR/a/buildinfo.txt" "$OUTDIR/"
    cp -f "$OUTDIR/a/environment.txt" "$OUTDIR/"
    cp -f "$OUTDIR/a/Cargo.lock" "$OUTDIR/"
    cp -f "$OUTDIR/a/cargo-deps.txt" "$OUTDIR/"
    rm -rf "$OUTDIR/a" "$OUTDIR/b"
    exit 0
fi

run_build "$WORK" "$OUTDIR"
log "work directory kept at $WORK (cache; remove with: rm -rf '$WORK')"
