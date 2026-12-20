# Build support

**Release boundary.** Lite and Full must coexist in one dependency graph. Each shared OTP app, module and private asset has one source owner. The current flat Weld commands below exercise an isolated Full fixture only. Never ship that projection or rewrite a shared leaf to the Full root in a consumer release. Publication requires a detached mixed consumer with duplicate-owner checks. See [composition policy](https://github.com/nshkrdotcom/docs/blob/main/snake-v2-architecture/20261219/lite.md).

`weld.exs` is the schema 2 Full fixture. Root `mix.exs` owns Blitz tasks and tooling dependencies; `scripts/` invokes real native, projection and consumer gates.

The [build and release guide](../guides/build_and_release.md) defines exact commands, dependency modes, supported qualification forms and their evidence limits. It is included in both source documentation and the flat product.
