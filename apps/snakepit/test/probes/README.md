# Local interoperability probes

From the Snakepit repository on POSIX, run the following with Python 3 and Node on PATH.

```sh
python3 -B apps/snakepit/test/probes/test_matrix.py
```

Each test starts a real Python process and a real Node process in turn, over both stdio and loopback TCP. For TCP the harness owns an already-bound ephemeral listener and the child connects to it. All four cells use a four-byte unsigned big-endian length followed by UTF-8 JSON, capped at 8,192 bytes. The request contains a version, a correlation id, the worker route, the scope and a versioned operation descriptor. The reply repeats the id and carries a tagged outcome. This envelope is a test fixture.

The six operations of the test dialect `probe/1` are `echo`, `add`, `raise`, `create`, `use` and `release`. Each process owns a 16-entry object table. The table retains existing objects after an overflow rejection. Handle operands are supported only for lookup and release. Tests observe live lookup, a different scope, a change in each route field, release, child exit and a new incarnation rejecting a prior handle. The framing test sends just an oversized header and requires the child to exit. The Python guest imports Snakepit’s value codec. The independent JavaScript guest implements the copied-value subset exercised by the shared fixtures plus the probe handle. Its integer arithmetic uses BigInt.

The evidence covers this local dialect and these two fixture bindings. Production Python/gRPC, the BEAM dispatch path, streaming, post-dispatch deadline races, descendant reaping and remotely authenticated ownership have separate verification requirements. The product package excludes this directory.
