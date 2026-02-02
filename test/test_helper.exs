# Exclude integration tests by default
# Run with: mix test --include integration
# For integration tests, use the standalone script: elixir scripts/run_integration_tests.exs
# :live_proxy tests require a running proxy server on port 8888
# :requires_app tests require application GenServers (RateLimitManager, etc.)
# :network tests make real network calls and are slow
ExUnit.configure(exclude: [:integration, :live_proxy, :requires_app, :network])

ExUnit.start()

# Only set sandbox mode if the Repos are started (not for --no-start)
if Process.whereis(ReactiveProxy.Repo) do
  Ecto.Adapters.SQL.Sandbox.mode(ReactiveProxy.Repo, :manual)
end

if Process.whereis(ReactiveProxy.ObanRepo) do
  Ecto.Adapters.SQL.Sandbox.mode(ReactiveProxy.ObanRepo, :manual)
end
