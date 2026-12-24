# Vector search measurements (issue #66)

Builds one store of clustered vectors from a fixed seed and searches it through the
`SQLiteSwiftVector` product. Recall is checked against distances computed in Swift. It
prints latency, recall, insert and update time, peak memory and file size as JSON, then
removes its database.

```sh
swift run -c release VectorBenchmark <directory> <rows> <dimension> [queries]
swift run -c release VectorBenchmark /tmp 10000 384
```

Results and their reading are in
[Documentation/VectorSearch.md](../../Documentation/VectorSearch.md#measurements).
