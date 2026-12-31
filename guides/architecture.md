# Architecture and dependency boundaries

**Release status:** this is an unreleased, incomplete foundation source candidate. Version `2.0.0` identifies the coordinated source format; it does not assert publication, source closure or qualification.

The authoritative protocol and ownership boundaries are separate. `snakepit_core` is deterministic and owns immutable contracts, value validation, lowering checks, resource identity and final admission/settlement decisions. It performs no Sub normalization, transport I/O, process creation or foreign imports. Small shell owners supply facts and execute effects.

`Worker.Guest` owns one acquired custody identity and one application conversation. Its pure reducer retains bounded pending work, delivery sequence, scope/handle inventory and the most recent attempt evidence. `Worker.Endpoint` owns final authority for an attached Binding. `Binding.Guest.Session` owns its carrier, bounded frames, exact sequence and finite guest grant; it never assumes Sub custody. These shells have different physical lifetimes and use the same final admission law.

A caller selects an invoke-only Executor or explicitly requests resource operations. Pool selection grants a bounded checkout, not an execution authorization. Endpoint and Guest recheck their selected authority, exact original deadline, live caller, resources and inlet immediately before dispatch. A failed policy or a stale fence cannot enter the foreign implementation.

Trusted principal lookup, lowering and host policy preparation have one monitored worker in each shell. Results remain proposals until actual worker termination and final revalidation. Timeout removes caller eligibility but retains the worker charge. Native control progress remains independent of that worker. Diagnostic callbacks and the full transport/control saturation audit still require closure before qualification.

Custody adapters own native record normalization. The neutral wire carries only a provider label and SHA-256 commitment; the host retains the exact validated original record and canonical bytes. A new application nonce never adopts an old process heap. Recovery may inspect and reclaim the original obligation; it cannot resume its calls or references.

The retained composition is Core, Worker, Pool, Runtime and explicit custody providers. Obsolete parallel Session drivers, gRPC and Jobs production paths are removed. Their non-executable historical models and test-preservation inventory remain evidence, with any outstanding law migration explicitly open.
