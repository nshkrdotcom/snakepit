# Direct acceptance consumer

The neutral consumer in `integration/contracts` imports actual Worker/Core and exercises host-authorized execution without a guest language, service manager, native custody installation or foreign runtime. Use Elixir 1.20.5 and OTP 29.1.2. Read the coordinated source status before treating this candidate as usable.

From the contracts project, resolve the genuine pinned dependency lock when required, then run `mix test --warnings-as-errors --seed 41`. Repeat with another recorded seed after corrections. Every ExUnit case is asynchronous and owns its own journals, bindings and synchronization. A failed or unavailable positive is never skipped into success.

Worker, Runtime and Pool run their own property and lifecycle tests in the workspace. The consumer checks actual admission, binding, settlement and reconnect behavior across the public interface.

Carrier preparation precedes acquisition and is bound once to actual native evidence. Provider tests own Sub-native normalization. The direct custody integration checks real capture and cleanup against the exact selected group/Job; unsupported behavior cannot close the cell.

Run host-dependent service and custody tests separately. See [verification](verification.md).
