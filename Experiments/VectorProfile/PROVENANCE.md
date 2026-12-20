# Provenance of the vendored SQLite-Vector sources

| Item | Value |
| --- | --- |
| Project | SQLite-Vector by SQLite AI, https://github.com/sqliteai/sqlite-vector |
| Version | 1.2.0 (`SQLITE_VECTOR_VERSION` in `sqlite-vector.h`) |
| Commit | `2c472d49162238eac8d10f99f69ed6318b0f80d4` (2026-11-30), the commit the earlier vector spike measured |
| Files | `src/*.c`, `src/*.h` → `vendor/sqlite-vector/`; `libs/fp16/*.h` → `vendor/sqlite-vector/fp16/`; `LICENSE.md` |
| License | Apache-2.0 (`vendor/sqlite-vector/LICENSE.md`); the repository has no NOTICE file |
| FP16 headers | `libs/fp16` is a copy of FP16 by Marat Dukhan (MIT), slightly modified upstream (explicit casts) and shipped by SQLite-Vector without its license text. `vendor/FP16-LICENSE` is FP16's MIT license, taken from https://github.com/Maratyszcza/FP16 at `782eea126dc5c755827be751a099eb01826175cf`, so the notice travels with the code. |
| Not vendored | `libs/sqlite3.c`, `libs/sqlite3.h` (SQLite 3.50.1) and `libs/sqlite3ext.h`: the build uses the repository's pinned 3.54.1 engine, and `compat/sqlite3ext.h` replaces the extension header because the extension is compiled with `SQLITE_CORE`. Upstream's Swift package uses a prebuilt binary target; this build compiles source only. |

Every file is unmodified. `Scripts/verify-vendor.sh` checks the hashes below and
that no file was added or removed (paths relative to `Sources/CVectorEngine/vendor`):

```sha256
17e4f539024be2749ee729d1e2f01d24cef12ece8c9bf18e91a4349be29c80bf  ./FP16-LICENSE
421717de661f6707b9829bd7d459994af9fc5c7b400335da822a817ffd8a42a1  ./sqlite-vector/LICENSE.md
80a7d6f2c7015ee1cf29395768b48313794d2bbd7c909132eb0316cc6117ec42  ./sqlite-vector/distance-avx2.c
25d67917cf8b8fec3b171243be4db52662454a9dd57421442a2f1769c392c82a  ./sqlite-vector/distance-avx2.h
121ed8f9f8ff3e5a64b8fe84af5f16de5e6e0d6e97536fa306fc03ae5b4f88c1  ./sqlite-vector/distance-avx512.c
32dad6fb92b0740f69efe67123f46e5ba0d3af5bb2361122d04b1d35b0f63445  ./sqlite-vector/distance-avx512.h
29ea1c768e3e014651045f2ce495d6bd4871e87c9247b1c5585de2ab05e1cd77  ./sqlite-vector/distance-cpu.c
d7c8f09f7aa5ce2a55176c22accd85fd8726a62c1bfe187c51ca6b04ba6919fe  ./sqlite-vector/distance-cpu.h
b97edfa7bc47f5d42951593d5a986e4ba803ee50e539d7125f2b27bf9b6264b4  ./sqlite-vector/distance-neon.c
38a8b401801a63725213eb67dc424c2c31492788726eed2a56eed464e8383292  ./sqlite-vector/distance-neon.h
2cd9bcf37f90dd6757bc0c8778d17bc0fe4caa867e0304efd579d3a61b300add  ./sqlite-vector/distance-rvv.c
113b69c45c054e5c49c38f86698e26774392af9c22a2dab43da2c7055f0ed631  ./sqlite-vector/distance-rvv.h
4a85197a6c9dd84749ae02809801c41160bf2ce7dabb4e13dc8512614231b3a7  ./sqlite-vector/distance-sse2.c
cf7ad30f40d1a7ec69996a6fe609c30a22051b1b601ac907d550bd6065136f8c  ./sqlite-vector/distance-sse2.h
f5682e7826c47714fa47508bf4f098a45392dc985ec116b203b16a37f5243e94  ./sqlite-vector/fp16/bitcasts.h
c0e1100313e9e990360ef405b0d1353bf059d9e4c9e07344c015fc5800c4c897  ./sqlite-vector/fp16/fp16.h
b3e945eec6485017e99cecec94c666ec00471405b1e0951aac0f7817011436e5  ./sqlite-vector/fp16/macros.h
7b445e7cfe52c0c1027dff6ab6264d2f1812f65770599c4ede6250228e41b5e9  ./sqlite-vector/sqlite-vector.c
6a563a04f52654fda5a9dc924ce7070b906d8a2175842685954256897c963494  ./sqlite-vector/sqlite-vector.h
```
