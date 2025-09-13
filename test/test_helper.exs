# Exclude integration tests by default
# Run with: mix test --include integration
# For integration tests, use the standalone script: elixir scripts/run_integration_tests.exs
ExUnit.configure(exclude: [:integration])

ExUnit.start()

# Only set sandbox mode if the Repo is started (not for --no-start)
if Process.whereis(ReactiveProxy.Repo) do
  Ecto.Adapters.SQL.Sandbox.mode(ReactiveProxy.Repo, :manual)
end
