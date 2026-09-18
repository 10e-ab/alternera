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
      # "This network": 0.0.0.0/8. MUST be blocked, and MUST come before the
      # loopback arm is reached by anything: Linux routes a connect() to
      # 0.0.0.0 (and to the short forms `0`, `0.0.0.0`) at 127.0.0.1, so
      # allowing it is a loopback reach that never touches the `a == 127` arm.
      a == 0 ->
        {:error, :loopback_address}

      # Loopback: 127.0.0.0/8
      a == 127 ->
        {:error, :loopback_address}

      # Private: 10.0.0.0/8
      a == 10 ->
        {:error, :private_ip}

      # Carrier-grade NAT: 100.64.0.0/10 — routable-looking but internal in
      # carrier and container environments.
      a == 100 and b >= 64 and b <= 127 ->
        {:error, :private_ip}

      # IETF protocol assignments: 192.0.0.0/24
      a == 192 and b == 0 and c == 0 ->
        {:error, :reserved_address}

      # Benchmarking: 198.18.0.0/15 — appliance/test networks.
      a == 198 and b >= 18 and b <= 19 ->
        {:error, :reserved_address}

      # Documentation ranges (TEST-NET-1/2/3). Never a legitimate upstream.
      (a == 192 and b == 0 and c == 2) or
        (a == 198 and b == 51 and c == 100) or
          (a == 203 and b == 0 and c == 113) ->
        {:error, :reserved_address}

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
      # IPv4-mapped (::ffff:0:0/96) and IPv4-compatible (::/96) addresses carry
      # an embedded IPv4 address in the low 32 bits. Re-validate them as IPv4
      # so every rule above applies — without this, `::ffff:127.0.0.1` matches
      # none of the IPv6 arms below (it is not the exact `::1` tuple, and the
      # masks all fail on a == 0) and falls through to `:ok`.
      #
      # This arm is also what refuses `::` and `::1`: both have f == 0, so they
      # recurse as {0,0,0,0} and {0,0,0,1}, which the IPv4 `a == 0` arm answers
      # with :loopback_address — the same error a dedicated arm would give, by
      # the same reasoning (Linux routes both to 127.0.0.1). Keeping separate
      # `::`/`::1` clauses here would be dead code that has to agree with a
      # rule stated elsewhere. Narrowing this arm to `f == 0xFFFF` therefore
      # loses three refusals at once, not one: the IPv4-compatible range
      # (`::192.168.0.1`) matches no IPv6 arm below either.
      a == 0 and b == 0 and c == 0 and d == 0 and e == 0 and (f == 0xFFFF or f == 0) ->
        validate_ip({g >>> 8, g &&& 0xFF, h >>> 8, h &&& 0xFF})

      # NAT64 well-known prefix: 64:ff9b::/96 — embeds an IPv4 address that a
      # translating gateway will dial, so validate the embedded address.
      a == 0x0064 and b == 0xFF9B and c == 0 and d == 0 and e == 0 and f == 0 ->
        validate_ip({g >>> 8, g &&& 0xFF, h >>> 8, h &&& 0xFF})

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
