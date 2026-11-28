# Snakepit architecture skeleton

This is the greenfield review baseline `1.0.0-dev.0`. It is an executable architectural specification, not a working replacement release. The product is `apps/snakepit`; the repository root owns Blitz and Weld only. Extract it next to the sibling `snakebridge` repository for the combined source/consumer checks.

The authoritative design is the accompanying `snake_architecture_design.zip` (`design/README.md`). Types, pure transitions, the supervision tree, canonical guest SDK and contract tests live in the product. The production lifecycle/gRPC profile deliberately returns `not_implemented` before external effects. Elixir compilation and actual Weld qualification were **not executable in the authoring environment**; see the supplied validation report.

## Source workspace

```bash
mix deps.get
mix blitz.workspace deps_get
mix blitz.workspace compile
mix blitz.workspace test
```

The product can also be exercised with ordinary Mix from `apps/snakepit`. There is no umbrella and no shared build directory. Root task dependencies never enter the runtime package. The product has no application callback: the consumer explicitly supervises `Snakepit.Runtime`.

Python contract tests and the test-only language/binding matrix require Python 3.12+ and Node with BigInt support:

```bash
PYTHONPATH=apps/snakepit/priv/python python3 -B -m unittest discover -s apps/snakepit/test/python -v
python3 -B apps/snakepit/test/probes/test_matrix.py
```

These tests are not gRPC, Elixir or OS-descendant qualification.

## Weld product

`build_support/weld.exs` declares schema 2, one flat artifact named `snakepit`, preserving OTP app `:snakepit`. The requested tool baseline is Blitz 0.5.0 and Weld 0.20.3 from the supplied guides.

```bash
mix weld setup --root .
mix weld plan --root . --artifact snakepit
mix weld project --root . --artifact snakepit --kind full
mix weld verify --root . --artifact snakepit --fresh
```

Use only the real path returned by `mix weld path --kind full`. A full view is not a release qualification receipt. The companion docset's `verification/verify.py` records source, probe, boundary and actual consumer gates, including blocked ones. Exact candidate Hex verification requires the signed registry workflow defined in the supplied Weld guide. There is no fabricated lock, generated stub, detached product or release receipt in this ZIP.
