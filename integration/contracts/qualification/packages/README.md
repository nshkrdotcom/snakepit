# Detached package consumers

Run in integration/contracts with a clean sibling root containing sub, snakepit
and snakebridge. Use fresh absolute output directories outside those trees.
The inputs command inventories current source bytes and checks graphs.json.
Configuration has tools, external, native and host_inputs as validated by
`Snakepit.Qualification.Packages.validate_inputs!/1`. Pin the actual tool
versions, offline registries, Python wheels, native mode and service inputs.

1. `mix snakepit.packages inputs --repositories ROOT --configuration CONFIG --output INPUTS`
2. `mix snakepit.packages prepare --repositories ROOT --inputs INPUTS --output DIR`
3. `mix snakepit.packages export --artifacts DIR/artifacts.json --output CAPSULE`
4. On an isolated worker without source access, run
   `mix snakepit.packages verify --artifacts CAPSULE/artifacts.json --graph all --output RESULTS`.
5. Back on the producer, run `mix snakepit.packages check-result --artifacts DIR/artifacts.json --results RESULTS/results.json --repositories ROOT`.

Retain the actual invocations of all nine Hex, two Cargo and two Python
consumers. Verify source, extracted inventories, signatures, selected providers
and absence of optional dependencies. Use a host job for command containment.
