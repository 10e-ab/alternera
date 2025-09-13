# Check proxy IPs
ip_addresses = ReactiveProxy.Accounts.ProxyIpAddress |> Ash.read!(authorize?: false)

if Enum.empty?(ip_addresses) do
  IO.puts("No IP addresses configured for proxy users")
else
  IO.puts("Configured proxy IP addresses:")

  ip_addresses
  |> Enum.each(fn ip ->
    IO.puts("  - IP: #{ip.ip_address}, Active: #{ip.active}")
  end)
end
