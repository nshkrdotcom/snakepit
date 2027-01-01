# Held-call renewal

In integration/contracts use `Snakepit.Qualification.NativeRenewal`.
Call `prepare/3` on the execution host with the host JSON, specification JSON
and fresh output directory. Supply absolute tools, native target, verified
package artifacts and fixture inputs. Configure distinct Python and Rust
ports, a barrier address, bind address, containment, lease and profile prefix.
Transfer only the deployment input. Use `assemble/3` with the controller
specification, copied deployment and fresh destination. Invoke `run/3` with
the controller host map, language and output for each real guest.
Observe a challenge and matching pong after dispatch while the original call
is held. Require completion and confirmed original cleanup in both directions.
A guest heartbeat or successful handshake cannot establish renewal.
