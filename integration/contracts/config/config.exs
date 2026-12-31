import Config

# The neutral Pit/Core consumer remains the default. Native Q-19 uses a distinct
# explicit test graph/build directory and compiles observation-only hooks.
if config_env() == :test and System.get_env("SNAKEPIT_NATIVE_QUALIFICATION") == "1" do
  config :sub, :native_lease_observer, true
  config :snakepit_sub, :native_lease_observer, true
end
