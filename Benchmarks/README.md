# Benchmarks

Sealing and opening the frames of an encrypted call, moving a frame key on, and connecting a call from the offer until
both sides are connected.

A package of its own, so that nothing that depends on this one downloads the benchmark tool
([ordo-one/benchmark](https://github.com/ordo-one/benchmark)). Run it from the repository's folder:

```bash
xcrun swift package --package-path Benchmarks --disable-sandbox -Xswiftc -enable-testing benchmark
```

Add `--filter '<name>.*'` for some of them. To see what a change did, keep the numbers from before it and compare:

```bash
xcrun swift package --package-path Benchmarks --disable-sandbox -Xswiftc -enable-testing --allow-writing-to-package-directory benchmark baseline update before
```

```bash
xcrun swift package --package-path Benchmarks --disable-sandbox -Xswiftc -enable-testing benchmark baseline compare before
```

Close other apps and compare runs of the same machine only. Allocations hardly vary between runs, so trust them
first. The tool reports success even when a benchmark fails: look for "failed with" in what it prints.

"Connect a call" goes over this Mac's own network, without a server, camera or microphone. macOS only.
