# sq-pqc — reproducible Debian package of Sequoia `sq` with PQC

A single-purpose build repository: it turns a pinned set of inputs into a
**bit-reproducible** `sq` package that can actually create, sign and verify the
RFC 9980 post-quantum suites (ML-DSA-65+Ed25519, ML-DSA-87+Ed448,
ML-KEM-768+X25519, ML-KEM-1024+X448).

It exists for one job: a long-lived PQC signing root should be produced by a
tool whose provenance can be re-derived years later. "We built it from
crates.io once" is not that; "these exact inputs produce these exact bytes,
here is the hash" is.

The package is self-contained: the `libcrypto`/`libssl` that `sq` was linked
against ship in `/usr/lib/sq` and are found through an absolute `RUNPATH`, so
the crypto implementation that executes is the one that was built here, not
whatever the host happens to provide (a stock Ubuntu 24.04 libcrypto has no
ML-DSA at all).

## Expected artifact

For the pin set below, the build must produce exactly:

```
sq-pqc_1.5.1-1_amd64.deb
sha256  6acb715ce91e8cb9f89f583baeb1cbdb4ba682420a4c5ff7d705222dddfcceba
```

That hash is the contract: CI fails if it differs, and a local
`tools/build-sq-deb.sh --container` reproduces it. It is tied to the pins —
changing any one of them changes the bytes, so the value here and in
`.github/workflows/build-sq-deb.yml` must be updated together.

## Pins

| Input | Pin | Why |
|---|---|---|
| sequoia-sq | `1.5.1` (stable, 2026-11-26) | current stable; carries RFC 9980 PQC |
| sequoia-sq crate | sha256 `4595a904…95f1` | the exact bytes cargo compiles |
| OpenSSL | `3.5.10` + sha256 + PGP signature | 3.5 is the LTS line (to 2030-04-08); 3.6 is not LTS |
| OpenSSL signer | `B146 647E 45A7 B339 47AB 226B 2A2C 87D1 6169 2D40` | release key published on openssl.org, vendored in `tools/keys/` |
| Rust | `1.100.1` + rustup-init sha256 | no LTS exists; an exact stable is the only honest pin |
| Base image | `debian:13-slim@sha256:8aa5a7bf…44a0` | fixes gcc 14.2, glibc 2.41, binutils 2.44, liblzma 5.8.1 |
| apt packages | snapshot `20261201T000000Z` | Debian 13 (LTS to 2030-06-30), frozen |

## Build

```bash
tools/build-sq-deb.sh --container            # ~12 min, same environment as CI
tools/build-sq-deb.sh --container --verify   # build twice, assert identical
```

Output lands in `dist/`:

| file | what it is |
|---|---|
| `*.deb`, `*.deb.sha256` | the artifact |
| `buildinfo.txt` | pins + artifact hash; reproducible |
| `environment.txt` | compiler/glibc/dpkg fingerprint; expected to differ outside the container |
| `Cargo.lock` | the lockfile cargo actually used |
| `cargo-deps.txt` | sha256 of every `.crate` that was compiled (312 crates), each checked against `Cargo.lock` |

Without Docker you can build on a matching host:

```bash
tools/build-sq-deb.sh --work /tmp/w --outdir /tmp/out
```

## CI

`.github/workflows/build-sq-deb.yml` runs `--container` once, computes the
sha256 and fails unless it equals `EXPECTED_SHA256`; it also fails if that hash
is not written in this file. On success the `.deb`, `.sha256`, `buildinfo.txt`,
`environment.txt`, `Cargo.lock` and `cargo-deps.txt` are uploaded as build
artifacts. No release is created.

It runs on manual dispatch and on pushes to `main` that touch `tools/`, the
workflow itself or this README. There is deliberately **no tag trigger**: this
repository pins upstream `sq` versions, and introducing its own tag namespace
would collide with `sq`'s release tags.

## Host interactions (deliberate vs not)

The package pins its *crypto*, not the whole operating system. On the target
host it still touches:

- **`openssl.cnf` / `OPENSSL_CONF`** — sequoia-openpgp 2.5.0 calls
  `load_default_configuration()` on its own OpenSSL context, so a host config is
  honoured even though this build sets `no-autoload-config` (which only stops
  libcrypto's *global* init from reading it). A config that sets e.g.
  `default_properties = fips=yes` will break ML-DSA. On a signing host run with
  `OPENSSL_CONF=/dev/null`, or keep `/etc/ssl/openssl.cnf` free of provider and
  property directives. Verified: with a hostile config `sq key generate` fails;
  with `OPENSSL_CONF=/dev/null` it succeeds.
- **TLS trust store** — HTTPS (WKD, keyservers) verifies against the host's CA
  store (`/etc/ssl/certs`), which is the intended source of trust.
- **glibc, libsqlite3** — `Depends`; not shipped.

`libcrypto`/`libssl` themselves are shipped and resolved via RUNPATH, so the
*implementation* is always the pinned one.

## Updating a pin

1. change the version/hash in `tools/build-sq-deb.sh` (and the image digest or
   snapshot date if that is what moved);
2. `tools/build-sq-deb.sh --container --verify` — if the two builds disagree,
   stop: something is non-deterministic;
3. update the hash here, in the workflow's `EXPECTED_SHA256`, in the script
   header (`What has been verified`) and in `buildinfo.txt` expectations.

## Compatibility

- amd64 (x86-64) only; generic baseline, no `-march=native`, so any Intel/AMD
  64-bit CPU works — the AVX2 code in the binary is runtime-dispatched.
- `Depends: libc6 (>= 2.39), libsqlite3-0, libgcc-s1` — Debian 13, Tails 7,
  Ubuntu 24.04 and newer. Not Debian 12 (glibc 2.36).
- The package conflicts with a distro `sq`; the binary is still `/usr/bin/sq`.

## Layout

```
tools/build-sq-deb.sh      the build (pins, verification, packaging)
tools/container-setup.sh   build-container entry point (apt snapshot + deps)
tools/keys/openssl-release.asc   vendored OpenSSL release key
.github/workflows/build-sq-deb.yml   CI: build once, assert sha256, upload
```
