# Licenses of libraries linked statically into the TDLib builds

`tools/tdlib/package.sh` puts the matching texts into every archive next to `TDLIB_LICENSE_1_0.txt`
(TDLib itself, Boost Software License 1.0):

| Archive | Statically linked | Text |
|---|---|---|
| android | OpenSSL 3.5.10 LTS (`common.sh`) | `OpenSSL-3.txt` (Apache 2.0) |
| web | OpenSSL 3.5.10 LTS (`common.sh`) | `OpenSSL-3.txt` (Apache 2.0) |
| windows | OpenSSL 3.x, zlib (vcpkg) | `OpenSSL-3.txt` (Apache 2.0), `zlib.txt` |
| apple | OpenSSL 3.5.10 LTS (`common.sh`) | `OpenSSL-3.txt` (Apache 2.0) |
| linux | — (system OpenSSL and zlib, linked dynamically) | — |

OpenSSL 1.1 is not used since release `tdlib-b04fce4-r2`: it is end-of-life, and its
OpenSSL/SSLeay license is incompatible with GPL-3.0 (review of stage 0, finding V1).
Since release `tdlib-b04fce4-r3` the apple archive carries OpenSSL 3.5.10 as well (before it,
3.1.5 from TDLib's pinned Python-Apple-support: Apache 2.0, but the 3.1 branch is end-of-life).
