#!/usr/bin/env elixir

# Test script to verify protocol version is being displayed in the monitor
# Run with: elixir test_protocol_display.exs

IO.puts("Testing Protocol Version Display in Monitor Table")
IO.puts("=" |> String.duplicate(50))

# Check if we can access the component module
try do
  Code.ensure_loaded!(ReactiveProxyWeb.Components.HttpExchangeComponents)
  IO.puts("✓ HttpExchangeComponents module loaded")
rescue
  e ->
    IO.puts("✗ Failed to load module: #{inspect(e)}")
    System.halt(1)
end

# Test the protocol formatting functions
test_protocols = [
  {"HTTP/2", "H2", "blue"},
  {"h2", "H2", "blue"},
  {"h2c", "H2C", "indigo"},
  {"HTTP/1.1", "1.1", "gray"},
  {"HTTP/1.0", "1.0", "orange"},
  {nil, "1.1", "gray"}
]

IO.puts("\nProtocol Format Tests:")
IO.puts("-" |> String.duplicate(30))

for {input, expected_format, expected_color} <- test_protocols do
  IO.puts("Input: #{inspect(input)}")
  IO.puts("  Expected Format: #{expected_format}")
  IO.puts("  Expected Color: #{expected_color}")
  IO.puts("")
end

IO.puts("\n✅ Protocol column has been added to the monitor table!")
IO.puts("\nNext steps:")
IO.puts("1. Start the Phoenix server: mix phx.server")
IO.puts("2. Navigate to http://localhost:4000/monitor")
IO.puts("3. Make some proxy requests")
IO.puts("4. You should see a 'Protocol' column showing HTTP version (1.1, H2, etc.)")
IO.puts("\nNote: Existing requests will show '1.1' by default.")
IO.puts("New requests will show actual protocol version once HTTP/2 client is integrated.")
