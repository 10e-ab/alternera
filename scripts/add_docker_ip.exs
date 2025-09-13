# Script to add Docker bridge IP to existing proxy user
# Run with: docker exec reactive_proxy_app elixir scripts/add_docker_ip.exs

require Ash.Query

# Find the proxy user with IP auth mode
proxy_user =
  ReactiveProxy.Accounts.ProxyUser
  |> Ash.Query.filter(auth_mode == :ip)
  |> Ash.read_one!(authorize?: false)

if proxy_user do
  # Check if Docker bridge IP already exists
  existing_ip =
    ReactiveProxy.Accounts.ProxyIpAddress
    |> Ash.Query.filter(ip_address == "172.18.0.1" and proxy_user_id == ^proxy_user.id)
    |> Ash.read_one(authorize?: false)

  case existing_ip do
    {:ok, ip} when not is_nil(ip) ->
      IO.puts("✓ Docker bridge IP 172.18.0.1 already exists for proxy user")

    _ ->
      # Add the Docker bridge IP
      ReactiveProxy.Accounts.ProxyIpAddress
      |> Ash.Changeset.for_create(
        :create,
        %{
          ip_address: "172.18.0.1",
          proxy_user_id: proxy_user.id,
          tenant_id: proxy_user.tenant_id,
          description: "Docker host bridge",
          active: true
        },
        authorize?: false
      )
      |> Ash.create!(authorize?: false)

      IO.puts("✓ Added Docker bridge IP 172.18.0.1 for proxy user")
  end

  # Show all IPs for this user
  all_ips =
    ReactiveProxy.Accounts.ProxyIpAddress
    |> Ash.Query.filter(proxy_user_id == ^proxy_user.id)
    |> Ash.read!(authorize?: false)

  IO.puts("\nConfigured IPs for proxy user '#{proxy_user.username}':")

  Enum.each(all_ips, fn ip ->
    IO.puts("  - #{ip.ip_address} (#{ip.description || "No description"})")
  end)
else
  IO.puts("✗ No proxy user with IP auth mode found")
end
