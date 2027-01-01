# Qualification

Run workspace `mix ci` and the async suite in `integration/contracts`. Exercise
the foreign SDKs on each native target. The PG3 codec is version 3 and the
guest protocol is 4. Run `Snakepit.Qualification.Codecs.run/2` with real
package inputs for a differential check. A successful build is insufficient.

From `integration/contracts`, run
`mix test fixtures/foundation/tests/service_owner_test.exs --warnings-as-errors`
with Python 3.13 available as `python3.13`. This checks the real interpreter,
service retirement and caller loss outside the neutral consumer.

Use [detached packages](https://github.com/nshkrdotcom/snakepit/blob/main/integration/contracts/qualification/packages/README.md)
for distribution and [held calls](https://github.com/nshkrdotcom/snakepit/blob/main/integration/contracts/qualification/native-renewal.md)
for renewal. Preserve the original failure and use fresh host-owned jobs.
A tool exit only covers its direct process.
