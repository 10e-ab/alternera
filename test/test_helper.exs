# Exclude integration tests by default
# Run with: mix test --include integration
# For integration tests, use the standalone script: elixir scripts/run_integration_tests.exs
# :network tests make real network calls and are slow
ExUnit.configure(exclude: [:integration, :network])

ExUnit.start()

# Only set sandbox mode if the Repos are started (not for --no-start)
if Process.whereis(ReactiveProxy.Repo) do
  Ecto.Adapters.SQL.Sandbox.mode(ReactiveProxy.Repo, :manual)
end

if Process.whereis(ReactiveProxy.ObanRepo) do
  Ecto.Adapters.SQL.Sandbox.mode(ReactiveProxy.ObanRepo, :manual)
end
