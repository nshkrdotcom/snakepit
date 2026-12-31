ExUnit.start(assert_receive_timeout: 2_000)
Code.require_file("../fixtures/peer.exs", __DIR__)
Code.require_file("../fixtures/foundation/support.exs", __DIR__)
if System.get_env("SNAKEPIT_FOUNDATION_REPORT") do
  Code.require_file("../fixtures/foundation/formatter.exs", __DIR__)
  ExUnit.configure(formatters: [ExUnit.CLIFormatter, Snakepit.Foundation.Formatter])
end
