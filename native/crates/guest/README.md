# snakepit-guest 2.0.0

**Release status:** unreleased, incomplete foundation candidate. Version 2.0.0 is a coordinated source identity, not source closure, publication or qualification.

Provider-neutral Snakepit PG3 codec 3 / guest protocol 4 SDK. The source release
requires Rust 1.98 and is built for Linux GNU and Windows MSVC on x86_64/aarch64.
The workspace `contracts/frame-vectors.json` is the shared discriminating corpus.

`snakepit-wire` owns bounded values, exact framing, descriptors, SessionContext,
Handler and CleanupResult. `snakepit-guest` owns one-use process admission and
absolute-deadline managed/local transports; optional feature `tls` enables rustls
TLS 1.3 mTLS with independently approved certificate identity and numeric routes.
The handler factory is called only after validated Hello. Commit is nonfallible;
abort/close return typed cleanup evidence. A terminal message never releases
physical custody debt or proves external effects ceased.

Use the repository `mix snakepit.packages` prepublication coordinator to verify
extracted Cargo/Hex/Python consumers without sibling source or registry tricks.
Compilation and native-host qualification remain distinct from source inspection.
