defmodule ReactiveProxy.Proxy.SsrfProtection do
  import Bitwise

  @moduledoc """
  SSRF (Server-Side Request Forgery) protection for the proxy server.

  This module validates destination hosts to prevent the proxy from being used
  to access internal/private network resources or cloud metadata services.

  ## Security Rationale

  Without SSRF protection, an attacker could use the proxy to:
  - Access internal services (databases, APIs, etc.)
  - Access cloud metadata services to steal credentials (169.254.169.254)
  - Scan internal networks
  - Bypass firewall rules

  ## Implementation

  This module:
  1. Resolves hostnames to IP addresses
  2. Blocks private IP ranges (RFC 1918, RFC 4193)
  3. Blocks loopback addresses (127.0.0.0/8, ::1)
  4. Blocks link-local addresses (169.254.0.0/16, fe80::/10)
  5. Blocks cloud metadata services
  6. Optionally allows certain hosts via allowlist
  """

  require Logger

  @doc """
  Validates whether a connection to the given host and port should be allowed.

  Returns:
  - `:ok` if the connection is safe
  - `{:error, reason}` if the connection should be blocked

  ## Examples

      iex> SsrfProtection.validate_connection("example.com", 443)
      :ok

      iex> SsrfProtection.validate_connection("127.0.0.1", 80)
      {:error, :private_ip}

      iex> SsrfProtection.validate_connection("169.254.169.254", 80)
      {:error, :metadata_service}
  """
  def validate_connection(host, port, opts \\ []) do
    with :ok <- validate_port(port) do
      validate_host(host, opts)
    end
  end

  # Validate port is in valid range
  defp validate_port(port) when is_integer(port) and port > 0 and port <= 65_535, do: :ok

  defp validate_port(port) when is_binary(port) do
    case Integer.parse(port) do
      {port_int, ""} -> validate_port(port_int)
      _ -> {:error, :invalid_port}
    end
  end

  defp validate_port(_), do: {:error, :invalid_port}

  # Validate host is not a private/internal IP
  defp validate_host(host, opts) do
    # Check allowlist first (if provided)
    if allowed_by_config?(host, opts) do
      :ok
    else
      # Resolve hostname to IP and validate
      case resolve_host(host) do
        {:ok, ip_addresses} ->
          # Check all resolved IPs - if any are private, block the request
          Enum.reduce_while(ip_addresses, :ok, fn ip, _acc ->
            case validate_ip(ip) do
              :ok -> {:cont, :ok}
              error -> {:halt, error}
            end
          end)

        {:error, reason} ->
          Logger.warning("Failed to resolve host #{host}: #{inspect(reason)}")
          # If we can't resolve the host, it's safer to block it
          {:error, :dns_resolution_failed}
      end
    end
  end

  # Check if host is in the allowlist (e.g., from tenant settings)
  defp allowed_by_config?(_host, []), do: false

  defp allowed_by_config?(host, opts) do
    allowlist = Keyword.get(opts, :allowlist, [])
    host in allowlist
  end

  # Resolve hostname to IP addresses
  defp resolve_host(host) when is_binary(host) do
    charlist_host = String.to_charlist(host)

    case :inet.getaddrs(charlist_host, :inet) do
      {:ok, ipv4_addrs} ->
        # Also try IPv6
        case :inet.getaddrs(charlist_host, :inet6) do
          {:ok, ipv6_addrs} ->
            {:ok, ipv4_addrs ++ ipv6_addrs}

          {:error, _} ->
            # IPv6 resolution failed, but IPv4 succeeded
            {:ok, ipv4_addrs}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Validate that an IP address is not private/internal
  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  defp validate_ip({a, b, c, d})
       when is_integer(a) and is_integer(b) and is_integer(c) and
              is_integer(d) do
    cond do
      # Loopback: 127.0.0.0/8
      a == 127 ->
        {:error, :loopback_address}

      # Private: 10.0.0.0/8
      a == 10 ->
        {:error, :private_ip}

      # Private: 172.16.0.0/12
      a == 172 and b >= 16 and b <= 31 ->
        {:error, :private_ip}

      # Private: 192.168.0.0/16
      a == 192 and b == 168 ->
        {:error, :private_ip}

      # Link-local (APIPA): 169.254.0.0/16
      # This includes AWS metadata service: 169.254.169.254
      a == 169 and b == 254 ->
        if c == 169 and d == 254 do
          {:error, :metadata_service}
        else
          {:error, :link_local}
        end

      # Broadcast: 255.255.255.255
      a == 255 and b == 255 and c == 255 and d == 255 ->
        {:error, :broadcast_address}

      # Multicast: 224.0.0.0/4
      a >= 224 and a <= 239 ->
        {:error, :multicast_address}

      # Reserved for future use: 240.0.0.0/4
      a >= 240 ->
        {:error, :reserved_address}

      # Allow all other addresses
      true ->
        :ok
    end
  end

  # IPv6 validation
  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  defp validate_ip({a, b, c, d, e, f, g, h})
       when is_integer(a) and is_integer(b) and is_integer(c) and is_integer(d) and
              is_integer(e) and is_integer(f) and is_integer(g) and is_integer(h) do
    cond do
      # Loopback: ::1
      a == 0 and b == 0 and c == 0 and d == 0 and e == 0 and f == 0 and g == 0 and h == 1 ->
        {:error, :loopback_address}

      # Link-local: fe80::/10
      (a &&& 0xFFC0) == 0xFE80 ->
        {:error, :link_local}

      # Unique local addresses (ULA): fc00::/7
      (a &&& 0xFE00) == 0xFC00 ->
        {:error, :private_ip}

      # Multicast: ff00::/8
      (a &&& 0xFF00) == 0xFF00 ->
        {:error, :multicast_address}

      # Allow all other IPv6 addresses
      true ->
        :ok
    end
  end

  defp validate_ip(_), do: {:error, :invalid_ip}
end
