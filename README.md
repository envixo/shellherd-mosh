# shellherd-mosh

The corresponding source for the `mosh-client` executable that the Shellherd Android app runs as a separate process.
It holds the build scripts and the pinned inputs; the four upstream tarballs are fetched by URL and checked against the
SHA-256 values in `native/mosh/versions.env`.

- `native/mosh/build.sh` builds `libmoshclient.so` (mosh 1.4.0 client only, OpenSSL 3.5.8, protobuf 3.21.12 lite,
  ncurses 6.6) with the Android NDK 28.2.13676358 for arm64-v8a and x86_64 at API 29.
- `native/mosh/verify.sh` checks each output: the `NEEDED` allow-list, 16 KB `LOAD` alignment, a dynamic PIE against
  bionic's linker.
- `native/mosh/binaries.sha256` pins the SHA-256 of both binaries the app packages, with the source tag that holds
  them, in `sha256sum -c` format relative to `build/mosh/`.
- `native/mosh/README.md` has the details: inputs and their licences, how each pin was checked, and measured results.
- `native/mosh/spike-server/Dockerfile` is a throwaway `mosh-server` the Shellherd tests use; nothing ships from it.

The directory is kept byte-identical to `native/mosh/` in the Shellherd repository, so the paths inside it assume that
layout (it also mentions Shellherd's Gradle tasks and scripts, which live only there). Each pinned binary gets a tag
here, `mosh-<mosh version>-shellherd.<N>`, on the commit whose `binaries.sha256` the app pins.

The `build` workflow runs on every tag and by hand. It builds both ABIs on GitHub's `ubuntu-24.04` runner, runs
`verify.sh`, and fails unless both outputs reproduce `binaries.sha256` exactly; on a `mosh-*` tag it also fails unless
the tag is the pin file's `source-tag`. To check a build by hand: `cd build/mosh && sha256sum -c
../../native/mosh/binaries.sha256`.

## Status

The repository is **public**, as GPLv3 section 6(d) requires: the exact corresponding source of the `mosh-client`
executable that the Shellherd Android app packages and runs as a separate process is reachable here. Each pinned
binary gets a tag, `mosh-<mosh version>-shellherd.<N>`, on the commit whose `binaries.sha256` the app pins.

| Tag | What |
|-----|------|
| `spike-a-2026-09-24` | The spike build of Shellherd plan 04-09; nothing shipped from it |
| `mosh-1.4.0-shellherd.1` | The binaries Shellherd pins since plan 09-02 (arm64-v8a `a4c85d3d…`, x86_64 `80a02640…`) |

The four pinned upstream tarballs are fetched by URL and checked against `native/mosh/versions.env`; they are not
republished here.

## Licence

GPL-3.0-or-later (see `LICENSE`), matching mosh itself. The build scripts were written for Shellherd after reading
[StaticHumStudio/mosh-android-build](https://github.com/StaticHumStudio/mosh-android-build) (MIT); no file from it was
copied. The inputs keep their own licences: mosh GPLv3 or later with an OpenSSL linking exception, OpenSSL
Apache-2.0, protobuf BSD-3-Clause, ncurses X11-style.
