# mosh-client for Android (spike)

This directory builds upstream `mosh-client` with the Android NDK into an executable named `libmoshclient.so`, for
arm64-v8a and x86_64 at API 29. It is **spike (a)** of Phase 4 (plan 04-09): a findings-only build for Phase 9, where
mosh becomes a transport.

**Nothing here ships.** The app neither packages nor links nor loads the binary. It stays under the gitignored
`build/` directory and is never committed. Plan 04-15 runs it on the 16 KB emulator from a throwaway APK. Shipping it
in the app is Phase 9 work, and the public source repository is Phase 9 and Phase 11 work (see "GPL" below).

## Inputs and licences

| Input | Version | Licence | Role |
|-------|---------|---------|------|
| [mosh](https://mosh.org/) | 1.4.0 | GPLv3 or later (with an OpenSSL linking exception) | the client itself |
| [OpenSSL](https://openssl-library.org/) | 3.5.8 (LTS) | Apache-2.0 | AES-OCB for mosh's datagrams, linked statically |
| [protobuf](https://protobuf.dev/) | 3.21.12 (tag `v21.12`) | BSD-3-Clause | mosh's wire messages (LITE_RUNTIME code), linked statically |
| [ncurses](https://invisible-island.net/ncurses/) | 6.6 | X11-style (MIT-like) | terminfo lookup, with fallback entries compiled in, linked statically |
| Android NDK | 28.2.13676358 | Apache-2.0 and others (toolchain) | clang, bionic, libc++ (linked statically) |

The versions, download URLs and SHA-256 of every tarball are pinned in `versions.env`. Each pin also records how it was
checked on 2026-09-23. mosh, OpenSSL and ncurses are **upstream-verified**: mosh by its PGP-signed release
announcement, OpenSSL by its `.sha256` file, its GitHub release digest and its PGP signature, and ncurses by two PGP
signatures. protobuf is **trust-on-first-use**: upstream publishes no checksum or signature for it, so it was only
cross-checked file by file against the upstream `v21.12` tag.

The build scripts are adapted from
[StaticHumStudio/mosh-android-build](https://github.com/StaticHumStudio/mosh-android-build) (MIT). They were read and
rewritten for Shellherd, not vendored. The changes from the reference are:

- API 29 instead of 26
- output named `libmoshclient.so` under `build/mosh/`, not a `jniLibs` directory
- ABIs arm64-v8a and x86_64 only
- no downstream patch: the reference's readiness-signal patch is dropped
- ncurses built with `--disable-database`, so the compiled-in fallbacks are the only terminfo source
- OpenSSL installed through a fixed staging prefix, so no build path ends up in the binary

## Build

Requirements: Linux x86_64, the Android SDK with `ndk;28.2.13676358` and `cmake;3.22.1`, and the host tools `curl`,
`sha256sum`, `tar`, `make`, `perl`, `pkg-config`, `gcc`, `g++`, `sed`, `awk`, `tic` and `infocmp`. The script checks
for each one and prints an install command if one is missing. It never installs anything and never runs `sudo`.

```sh
native/mosh/build.sh                    # both ABIs
native/mosh/build.sh --abi x86_64       # one ABI (repeat --abi for more)
native/mosh/build.sh --clean --jobs 8   # delete build/mosh and build/mosh-work first
native/mosh/build.sh --help
```

What it does:

1. Downloads the four tarballs into `build/mosh-cache/`. It checks each one's SHA-256 against `versions.env` before
   extracting, on every run, cached or not, and stops on a mismatch.
2. Builds a host `protoc` from the same protobuf tarball. It uses the host compiler first; with
   `HOST_PROTOC_MODE=auto` (the default) it falls back to a throwaway `debian:bookworm` container if that fails.
   GCC 16.2.1 built it without trouble here, so the container fallback was not exercised in this spike.
3. For each ABI, starting from freshly extracted sources and a reset environment, it builds OpenSSL
   (`no-shared`), protobuf (static), ncurses (static, wide, with terminfo fallbacks) and then mosh with
   `./configure --disable-server --enable-client`. The link uses:
   - `LIBS="-lprotobuf -lssl -lcrypto -lncursesw -lz -llog"`
   - `LDFLAGS="-static-libstdc++ -Wl,--gc-sections -Wl,-z,max-page-size=16384"`
4. Strips the binary, fails if a build or checkout path survives in it, and runs `verify.sh` on everything it built.

`-static-pie` is never used. The reference build found that a `-static-pie` mosh-client segfaults on a device while
passing every build check. The binary is a dynamically linked PIE against bionic.

Outputs (all gitignored):

| Path | What |
|------|------|
| `build/mosh/<abi>/libmoshclient.so` | the stripped executable |
| `build/mosh/<abi>/libmoshclient.so.sha256` | its SHA-256 |
| `build/mosh/<abi>/build.log` | every tool's output for that ABI |
| `build/mosh/host-protoc.log` | the host `protoc` build |
| `build/mosh-work/` | scratch trees (about 1.1 GB after both ABIs) |
| `build/mosh-cache/` | the verified tarballs (about 60 MB) |

## Verify

```sh
native/mosh/verify.sh build/mosh/arm64-v8a/libmoshclient.so build/mosh/x86_64/libmoshclient.so
native/mosh/verify.sh --abi x86_64 path/to/some/libmoshclient.so
native/mosh/verify.sh --selftest
```

The expected ABI comes from the parent directory's name unless `--abi` is given. The script uses the NDK's
`llvm-readelf` and exits non-zero if any file:

- is missing, empty or not an ELF file;
- has the wrong machine for its ABI (`AArch64`, `Advanced Micro Devices X86-64`);
- is not type `DYN` with an `INTERP` segment naming `/system/bin/linker64`. A `-static` build is rejected, and so is
  a `-static-pie` build, which is `DYN` too but has no `INTERP`;
- has any `LOAD` segment whose alignment is not exactly `0x4000` (16 KB pages);
- has a `NEEDED` entry outside `libm.so libz.so liblog.so libdl.so libc.so`. An exec'd binary's loader does not search
  its own directory, so anything else, `libc++_shared.so` above all, fails at run time with "CANNOT LINK EXECUTABLE".

`--selftest` compiles small known-bad executables with the NDK (4 KB aligned, `-static`, `-static-pie`, a shared
library, `NEEDED libandroid.so`, `NEEDED libc++_shared.so`, and others). It passes only if every check rejects its bad
input and a good executable passes all of them.

## Results on the build host (2026-09-23)

The build host was Linux x86_64 with 16 cores, GCC 16.2.1 and the NDK r28.2 (the binaries' Android note reads
`r28c` 13676358, API 29).

| ABI | Size (bytes) | SHA-256 | Build time |
|-----|-------------:|---------|-----------:|
| arm64-v8a | 5693120 | `a4c85d3d8ac02648dc676a7f3786886dfde5ce4321873e9c5171bae44783fcd5` | 78 to 86 s |
| x86_64 | 6039720 | `80a02640783a52aff0a95a01cfb697712a74bb6ea7b7be4eef548948638d0398` | 79 to 89 s |

- The build time is per ABI with 16 jobs, taken from several runs. A clean build of both ABIs, including host `protoc`,
  took 201 to 216 s of wall time.
- Both ABIs have `NEEDED` `libm.so libz.so liblog.so libdl.so libc.so`, and four `LOAD` segments, each aligned
  `0x4000`.
- **Reproducible**: two clean builds of both ABIs gave the same SHA-256 per ABI, one from this checkout and one from a
  copy of these scripts under a different directory (different checkout, work and output paths). That holds only
  since OpenSSL was moved to a fixed install prefix. Before that change the binaries were still identical between two
  runs in the same checkout, but contained that checkout's absolute path. Reproducibility across different host
  toolchains (another GCC for host `protoc`, or another `tic` for the ncurses fallbacks) was not tested.

## GPL

`mosh-client` is GPLv3. Shellherd will ship it only as a **separate executable** that the app runs in its own process,
never linked into the app (mere aggregation). Play is network distribution, so GPLv3 section 6(d) applies. When a
binary ships (Phase 9), its exact corresponding source must be published next to it: these scripts, `versions.env`
and the four tarballs, in the public `envixo/shellherd-mosh` repository, with a tag per shipped binary. The notice must
be reachable from Settings and the store description (Phase 11). This spike creates, tags and pushes nothing. That
repository is created only after the user explicitly approves it, at the checkpoint in plan 04-15.
