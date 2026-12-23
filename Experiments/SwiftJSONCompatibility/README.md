# Swift-JSON 1.x and 2.x in an outside package

Issue #89: can an application use Swift-SQLite next to an exact Swift-JSON 2.0.0? Four
standalone manifests in `Graphs/` answer it. Each is resolved without an earlier
`Package.resolved`, in its own directory and scratch path, then built and tested.
`Graphs/C/Package.swift` is the smallest manifest for the codecs with Swift-JSON 2.0.0.

```text
./run.sh                    # the pinned revision, as an outside consumer
./run.sh --local            # this checkout
./run.sh --release 1.7.0    # the last release: the "before" column
```

`SWIFT=<path>` selects a toolchain. `reports/` receives the matrix, every
`Package.resolved` and the logs. A version conflict is reported apart from network and
toolchain errors.

## Result

Linux x86_64, 2026-12-21. "After" is the revision pinned in `Graphs/`.

| Graph | Trait | Swift-JSON | 1.7.0, Swift 6.4.2 | 1.7.0, Swift 6.2.3 | After, 6.4.2 and 6.2.3 |
| --- | --- | --- | --- | --- | --- |
| A: core | off | none | passed, no dependency | passed, no dependency | passed, no dependency |
| B: core + JSON 2 | off | 2.0.0 | passed | passed | passed |
| C: codecs + JSON 2 | on | 2.0.0 | **version conflict** | resolves, **can't read 1.x `Decimal`** | passed |
| D: codecs + JSON 1 | on | 1.14.1 | passed | passed | passed |
| D-floor | on | 1.10.0 | passed | needs Swift 6.4 | passed on 6.4.2; needs Swift 6.4 |

- The conflict needs the trait. With the trait off, SwiftPM drops the conditional
  requirement, so graph B resolved before the change too.
- SwiftPM 6.2.3 ignores the trait-conditional range and pairs 1.7.0 with 2.0.0. That
  graph compiles, but fails on stored data.
- Graph D writes a database with Swift-JSON 1.x, and graph C reads it with 2.0.0.
