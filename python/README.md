# snakepit-guest 2.0.0

**Release status:** unreleased, incomplete foundation candidate. Version 2.0.0 is a coordinated source identity, not source closure, publication or qualification.

The provider-neutral synchronous guest SDK for Python 3.13 or newer implements
PG3 codec version 3 and guest protocol version 4. Install only the approved wheel or source distribution produced by the coordinated prepublication transaction. The SDK never launches Sub.

The application supplies an immutable `GuestDescriptor`, a trusted one-use
`factory(SessionContext)` and an explicit `TransportConfig` to
`serve(descriptor, factory, transport=transport)`. The factory runs only after
transport authentication, policy selection and Hello validation. Handler methods
are `prepare(operation, scope)`, `invoke(prepared, budget_ms)`, `commit(staged)`,
`abort(staged)` and `close_all()`. Cleanup returns `Complete()` or
`Unresolved(reason_code)`; `Refused` is a known pre-effect refusal only.

Managed standard I/O, protected one-shot local bootstrap and direct TLS 1.3 mTLS
routes share absolute monotonic deadlines. A single trusted guest process serves
one session. Protocol settlement never proves cessation of an external effect.
The transport retains ownership of unresolved OS operations until their real
completion. A copied or forked runtime is not a new authorized session.

From the checkout's `integration/contracts` project run `mix test --include slow test/python_tls_test.exs` for the Python TLS adapter. The native foundation gate supplies fresh credentials and records the full Python SDK inventory. Shared cross-language frame vectors
are in the repository `contracts` directory and ship in the source distribution.
Installed-package qualification is coordinated by `mix snakepit.packages` in the
repository `integration/contracts` project; package creation alone is insufficient.
