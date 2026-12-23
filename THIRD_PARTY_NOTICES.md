# Third-party notices

The root LICENSE (Apache-2.0) covers original Swift-SQLite code. It does not
replace the terms of the material below.

| Material | Where | Distribution and license |
| --- | --- | --- |
| SQLite amalgamation 3.55.0 (`sqlite3.c`, `sqlite3.h`) | `Sources/CSQLiteSwift/` | Vendored byte-for-byte from https://sqlite.org/2026/sqlite-amalgamation-3550000.zip; compiled on Linux only. **Public domain.** Hashes and update steps are in [PROVENANCE.md](Sources/CSQLiteSwift/PROVENANCE.md); `Scripts/verify-amalgamation.sh` checks them. |
| SQLite-Vector 1.2.0 (`src/`, `LICENSE.md`) | `Sources/CSQLiteSwiftVector/vendor/sqlite-vector/` | Vendored unmodified from https://github.com/sqliteai/sqlite-vector at `2c472d49162238eac8d10f99f69ed6318b0f80d4`; compiled only with the `SQLiteVector` trait (product `SQLiteSwiftVector`). **Apache-2.0**, text in `vendor/sqlite-vector/LICENSE.md`; upstream has no NOTICE file. Hashes are in [PROVENANCE.md](Sources/CSQLiteSwiftVector/PROVENANCE.md); `Scripts/verify-vector-vendor.sh` checks them. |
| FP16 headers (`fp16/*.h`) | `Sources/CSQLiteSwiftVector/vendor/sqlite-vector/fp16/` | Part of SQLite-Vector, which copied them from FP16 by Marat Dukhan (https://github.com/Maratyszcza/FP16) without a license text. **MIT**, text in `Sources/CSQLiteSwiftVector/vendor/FP16-LICENSE` and reproduced below. Compiled only with the `SQLiteVector` trait. |

## SQLite public-domain dedication

All of the SQLite code and documentation is dedicated to the public domain by the
authors (https://sqlite.org/copyright.html). The amalgamation header reads:

    The author disclaims copyright to this source code.  In place of
    a legal notice, here is a blessing:

       May you do good and not evil.
       May you find forgiveness for yourself and forgive others.
       May you share freely, never taking more than you give.

On Apple platforms, SQLiteSwift links the operating system's SQLite library and
ships no SQLite code, unless the `IsolatedEngine` trait (or the `SQLiteVector`
trait, which enables it) compiles the vendored amalgamation in.

## SQLite-Vector (Apache-2.0)

Binaries built with the `SQLiteVector` trait contain SQLite-Vector, Copyright 2026
SQLite Cloud, Inc., licensed under the Apache License, Version 2.0. Distributors must give
recipients a copy of that license (`Sources/CSQLiteSwiftVector/vendor/sqlite-vector/LICENSE.md`).

## FP16 (MIT)

Binaries built with the `SQLiteVector` trait contain FP16 headers, under this license:

    The MIT License (MIT)

    Copyright (c) 2017 Facebook Inc.
    Copyright (c) 2017 Georgia Institute of Technology
    Copyright 2019 Google LLC

    Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

    The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

    THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

The package has no other third-party runtime dependencies. Neither vendored component adds a package dependency.
