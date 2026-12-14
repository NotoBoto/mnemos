# Licenses of libraries linked statically into the TDLib builds

`tdlib.yml` puts the matching texts into every archive next to `TDLIB_LICENSE_1_0.txt`
(TDLib itself, Boost Software License 1.0):

| Archive | Statically linked | Text |
|---|---|---|
| android | OpenSSL 1.1.1w | `OpenSSL-1.1.txt` |
| web | OpenSSL 1.1.0l | `OpenSSL-1.1.txt` |
| windows | OpenSSL 3.x, zlib (vcpkg) | `OpenSSL-3.txt` (Apache 2.0), `zlib.txt` |
| apple | OpenSSL 3.1.5 (Python-Apple-support) | `OpenSSL-3.txt` (Apache 2.0) |
| linux | — (system OpenSSL and zlib, linked dynamically) | — |
