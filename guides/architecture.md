# Architecture and dependency boundaries

> **Release status:** Unreleased `2.0.0` foundation source candidate. Version `2.0.0` identifies the coordinated protocol and package format across Snakepit, SnakeBridge, and Sub (`0.2.0`); it does not assert Hex publication or final broad release sign-off.

The OTP workers depend on a pure core. Custody adapters depend on the worker contracts and the Sub packages. The diagram shows the main dependency paths. A host using the Independent adapter also supplies the local or remote client from `:sub`.

## Layer responsibilities

```text
  snakepit_runtime --> snakepit_pool --> snakepit_core
          |                                  ^
          +-------------> snakepit ----------+
                             ^
                             |
               snakepit_sub / snakepit_sub_ind

  snakepit_sub     --> sub + sub_core
  snakepit_sub_ind --> sub_ind_core + sub_core
```

1. **`snakepit_core` (deterministic reducer and contracts):** Owns immutable request/operation contracts, PG3 value validation, lowering checks, scoped resource identity, and final admission/settlement transitions. It performs zero Sub record normalization, socket/port I/O, process spawning, clock reads, or foreign library imports.
2. **`Worker.Guest` (owned process + conversation):** Binds one acquired native custody identity (from `snakepit_sub` or `snakepit_sub_ind`) to one PG3 application session. Its internal pure state retains bounded pending work, strict monotonic delivery sequence, live scope/handle inventory, and the most recent attempt receipt.
3. **`Worker.Endpoint` and `Binding.Guest.Session` (attached external service):** `Worker.Endpoint` holds final admission authority for an externally operated service, while `Binding.Guest.Session` owns the carrier socket, frame bounds, delivery sequence, and finite guest grant without ever assuming Sub custody or OS kill authority.

## Stable host preparation and restart continuity

When supervising an attached `Endpoint`, the stable host calls `Snakepit.Worker.Endpoint.prepare_options/1` once (done automatically by supervised child specifications) to allocate private connection admission before any `Session` starts. The exact `Session` PID and monitor register before the first carrier effect executes:

- If `Endpoint` crashes mid-open or mid-bind, the original `Session` and resource remain charged in the prepared table.
- A replacement `Endpoint` using that preparation inherits outstanding charges. Its connection owner admits at most two sessions across live, retiring and unresolved work. Replacing the worker cannot reset that limit.
- Booting a completely new BEAM without the original preparation is a distinct failure boundary; worker names or human operator labels never prove session continuity or remote process cessation.

## Admission revalidation before dispatch

Pool checkout (`snakepit_pool`) grants a bounded candidate slot, never blanket permission to execute. Immediately before bytes enter the carrier, `Worker.Guest` or `Worker.Endpoint` rechecks:

- Reviewed `(operation_id, interface_hash)` membership for catalog-bound calls, or the explicit policy for dynamic calls
- Authenticated session principal and host policy grant
- Exact 7-field authority fence (`worker_id`, `authority_id`, `authority_epoch`, `domain_epoch`, `session_id`, `incarnation_id`, `custody_ref`)
- Remaining monotonic budget from the caller's original deadline and live caller eligibility
- Ownership and liveness of any referenced scoped handles

A monitored preparation worker can propose a lowered value or policy decision. The owning worker rechecks it before dispatch. If the caller times out, the preparation still consumes capacity until the helper actually exits.

## Opaque carrier framing bounds

The PG3 frame starts with a four-byte big-endian body length. The session applies the same size limits across carriers.

- **Handshake bound:** `Hello` frames are capped at `32,768` bytes.
- **Admitted payload bound:** Subsequent frames enforce the operation's admitted byte ceiling paired with the original absolute exchange deadline.
- **Session ceilings:** A frame can hold at most 8 MiB. The default value limits are 1 MiB, 10,000 nodes and depth 32. A smaller negotiated limit takes precedence.

## Native identity and guest handles

Custody adapters (`snakepit_sub`, `snakepit_sub_ind`) normalize native Sub receipts locally. Only a provider tag and domain-separated SHA-256 commitment cross the neutral wire; full native records stay on the host. Reclaiming an `Independent` Sub process after a BEAM crash allows the host to inspect or clean up the surviving OS obligation, never to adopt stale foreign heap handles into a fresh application nonce.
