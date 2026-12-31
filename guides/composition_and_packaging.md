# Composition and package closure

The source tree has six separately owned Hex libraries: Core, Worker, Pool, Runtime, Sub Direct and Sub Independent. Worker and Pool use neutral Core contracts. Custody extensions own Sub dependencies. Pit never imports SnakeBridge's compiler; generated runtime consumers need the neutral runtime closure only. Public guest Cargo crates and Python SDK own protocol types, not language-specific foreign semantics.

Development uses coordinated sibling paths. Package mode uses exact coordinated requirements. Do not weld source applications together, rename application identities or create an unpublished package registry. Independent version boundaries and legal assets remain in each real package.

The finite `mix snakepit.packages` coordinator implements the extracted-artifact prepublication transaction. See its [source instructions](../integration/contracts/qualification/packages/README.md) for the closed host manifest, artifact paths and actual commands. Its Cargo consumers patch exactly three SDK identities to verified extracted `.crate` artifacts, keep normalized release manifests unchanged, lock the consumer and validate resolved source paths. Hex consumers install the verified archives in dependency order. Python consumers build real wheel/sdist inputs, install by hashes without editable or sibling sources and execute isolated consumers.

`packaged_not_verified` is an intermediate state. Missing tools, external dependencies, credentials, packages or native hosts remain explicit unmet gates. Stale incompatible locks are absent from executable paths; regenerate exact locks with the prescribed producers and verify their semantic diff. A new source hash is not a commit.

Runtime/Pool composition preserves physical unresolved obligations across checkout failure and withdrawal. Eligibility is scheduling evidence only. It does not free an old incarnation or authorize adopting an external process.
