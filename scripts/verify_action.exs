#!/usr/bin/env elixir

# Simple verification script to check the new action exists

Application.ensure_all_started(:reactive_proxy)

# Try to call the by_hosts action using the domain function
try do
  # Test the action exists by attempting to call it through the domain
  result = ReactiveProxy.Proxy.by_hosts!(%{})

  IO.puts("✓ :by_hosts action executed successfully via domain")
  IO.puts("  Records returned: #{length(result)}")

rescue
  e ->
    IO.puts("✗ Error executing :by_hosts action via domain: #{inspect(e)}")
end

# Also try direct Ash.read call
try do
  query = Ash.Query.for_read(ReactiveProxy.Proxy.PassthroughStats, :by_hosts, %{})
  result = Ash.read!(query)

  IO.puts("✓ :by_hosts action executed successfully via Ash.read!")
  IO.puts("  Records returned: #{length(result)}")

rescue
  e ->
    IO.puts("✗ Error executing :by_hosts action via Ash.read!: #{inspect(e)}")
end

IO.puts("\nAction verification completed.")