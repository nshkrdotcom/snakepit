# Serial lane evidence model

Run from the Snakepit root:

```sh
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s test_models -v
```

The model has two callers and two members. It records original custody,
reservation, claim, send acceptance, native and guest renewal, terminal receipt,
publication confirmation, read acknowledgment, retirement proof, exclusion and
unresolved scheduler debt separately. The bounded breadth-first run explores
all enabled event orderings through depth seven and checks each reached state.
It also replays longer targeted histories and fair surviving-member progress
under finite failure. It does not model kernel cleanup or prove the real system.

Production trace counterparts are in `guest_history_test.exs`,
`guest_state_test.exs`, `retirement_test.exs` and `fixed_pool_test.exs` in the
appropriate Mix projects. The real Guest shell test holds the custody ACK at an
adapter barrier after a copied terminal receipt, then fails that exact ACK and
checks single delivery and newest custody retirement. The gRPC Session test
holds a monitored renewal worker while exercising checkout, expiry and close.
Native carrier and cross-host evidence require the separate supported-host
qualification commands.
