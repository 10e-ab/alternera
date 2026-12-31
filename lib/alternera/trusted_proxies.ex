defmodule Alternera.TrustedProxies do
  @moduledoc """
  The client address of a web request, read from `X-Forwarded-For` only when
  the request arrived through a proxy the operator named.
  `AlterneraWeb.Plugs.ClientIp` rewrites `conn.remote_ip` with it; a
  LiveView, and the sign-in throttle (`Accounts.Preparations.ThrottleSignIn`),
  call `resolve/2` with the peer and headers they hold.

  `conn.remote_ip` is the address that opened the socket. With nothing in front
  of Phoenix that is the caller, which is what
  `Alternera.Proxy.AuthRateLimiter` wants: it blocks an address for a
  minute after ten failed authentications, and `WebhookController` keys token
  guesses on it. Put an HTTP-terminating balancer in front — the topology
  `docs/design/MULTI_INSTANCE_DEPLOYMENT_PLAN.md` describes for the web port — and
  every client arrives from the balancer instead, so ten bad tokens from
  anyone lock out every legitimate webhook client for the block duration.

  ## Why an allowlist, and why from the right

  `X-Forwarded-For` is written by whoever sends the request. Reading the
  LEFTMOST entry — "the original client" — hands an attacker a fresh
  rate-limit bucket per request, which is worse than one shared bucket. The
  RIGHTMOST entry is different: a proxy that appends (HAProxy's
  `option forwardfor`, nginx's `$proxy_add_x_forwarded_for`, and this
  product's own reverse proxy — see `H1PoolForwarder`'s `reverse_chain_xff/2`)
  puts the address it observed at the end, so the last entry is the proxy's
  word, not the caller's.

  That only holds while every request really did pass through such a hop, and
  nothing in a request can tell you whether it did. So the peer address
  decides: the header is read only when the socket peer is one of
  `:web_trusted_proxies`, and the chain is then walked right-to-left past
  further trusted hops, since with two proxies in front the last entry is the
  inner one rather than the client. The first untrusted address found that way
  is the closest thing to the caller that anyone in the path vouched for.

  The walk stops at the first entry it cannot read: everything to its left
  may be the client's own writing, so the peer is used instead. An IPv4
  entry with a port (`203.0.113.7:51234`, as some balancers write it) is
  read as its address, and a bracketed IPv6 one (`[2001:db8::1]:443`) too.

  ## Configuration

  `WEB_TRUSTED_PROXIES` is a comma-separated list of addresses or CIDR blocks
  (`10.0.0.0/8,192.168.1.5,2001:db8::/32`), read in `config/runtime.exs` and
  parsed at boot by `Alternera.Application` through `configure!/1`. **Unset is the default and changes nothing** — the plug
  returns immediately and `conn.remote_ip` stays the peer address, so an
  installation with nothing in front is unaffected and can never be talked
  into believing a forged header. This mirrors the proxy port, where
  `PROXY_PROTOCOL_ENABLED` is likewise the operator saying a balancer is in
  front (`HttpProxyServer.resolve_client_ip/1`), and the reverse ports, where
  `ALTERNERA_REVERSE_PROXY_PROXY_PROTOCOL` is.

  An address in the list is trusted to report addresses, so list the balancer,
  not the internet.
  """

  alias Alternera.IpBlock

  # Read on every request, written once at boot.
  @trusted_key {__MODULE__, :trusted_proxies}

  @doc """
  The client address for a request whose socket peer is `peer` and whose
  `X-Forwarded-For` header values are `forwarded`, by the rules above.

  For callers that have no `Plug.Conn`: a LiveView reads the peer and the
  headers from its socket's connect info (`:peer_data`, `:x_headers`).
  """
  @spec resolve(:inet.ip_address(), [String.t()]) :: :inet.ip_address()
  def resolve(peer, forwarded) do
    case trusted_proxies() do
      [] -> peer
      trusted -> resolve(peer, forwarded, trusted)
    end
  end

  @doc "`resolve/2` against the given `trusted` blocks (`trusted_proxies/0`)."
  @spec resolve(:inet.ip_address(), [String.t()], [{:inet.ip_address(), non_neg_integer()}]) ::
          :inet.ip_address()
  def resolve(peer, forwarded, trusted) do
    if trusted?(peer, trusted) do
      client_from_forwarded(forwarded, trusted) || peer
    else
      # The caller did not come through a named proxy, so its header is its own
      # claim about itself and is ignored.
      peer
    end
  end

  # Every `X-Forwarded-For` header, in order, is one chain: values are appended
  # left to right, so the nearest hop is last.
  # Right to left: past trusted hops, to the first untrusted address. An
  # entry that does not read as an address ends the walk with nil (the peer
  # is used): skipping it would go on into what the client wrote.
  defp client_from_forwarded(forwarded, trusted) do
    forwarded
    |> Enum.flat_map(&String.split(&1, ","))
    |> Enum.map(&String.trim/1)
    |> Enum.reverse()
    |> Enum.reduce_while(nil, fn entry, nil ->
      case parse_address(entry) do
        nil -> {:halt, nil}
        ip -> if trusted?(ip, trusted), do: {:cont, nil}, else: {:halt, ip}
      end
    end)
  end

  @doc """
  Parses `WEB_TRUSTED_PROXIES` into the `{address, prefix_length}` pairs
  `resolve/2` matches against. Called from `config/runtime.exs`.

  A bare address is its own single-address block (`/32`, `/128` for IPv6).
  Raises on anything unparseable: a typo in a security control that silently
  trusts nothing looks exactly like a working configuration until someone
  probes it.
  """
  @spec parse_trusted_proxies(String.t() | nil) :: [{:inet.ip_address(), non_neg_integer()}]
  def parse_trusted_proxies(nil), do: []

  def parse_trusted_proxies(value) when is_binary(value) do
    value
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(&parse_block!/1)
  end

  defp parse_block!(entry) do
    case IpBlock.parse(entry) do
      {:ok, block} -> block
      {:error, reason} -> raise ArgumentError, "WEB_TRUSTED_PROXIES: #{reason}"
    end
  end

  # `IpBlock.parse_address/1` reads an address and a bracketed IPv6 entry;
  # an IPv4 entry with a port is read here, as the address before the port.
  defp parse_address(value) do
    case IpBlock.parse_address(value) do
      nil -> parse_ipv4_with_port(value)
      ip -> ip
    end
  end

  defp parse_ipv4_with_port(value) do
    with [address, port] <- String.split(value, ":"),
         true <- port != "" and String.match?(port, ~r/\A[0-9]{1,5}\z/),
         {:ok, {_, _, _, _} = ip} <- :inet.parse_ipv4strict_address(String.to_charlist(address)) do
      ip
    else
      _ -> nil
    end
  end

  defp trusted?(ip, trusted) when is_tuple(ip), do: IpBlock.member?(ip, trusted)
  defp trusted?(_ip, _trusted), do: false

  @doc """
  Parses `WEB_TRUSTED_PROXIES` and installs the result for this node. Called
  once from `Alternera.Application.start/2` — not from
  `config/runtime.exs`, where a release's config provider runs before the
  application's own modules are loadable — so a malformed entry stops the boot
  rather than surfacing on the first request.
  """
  @spec configure!(String.t() | nil) :: :ok
  def configure!(value) do
    :persistent_term.put(@trusted_key, parse_trusted_proxies(value))
    :ok
  end

  @doc "The blocks this node trusts, as `configure!/1` installed them."
  @spec trusted_proxies() :: [{:inet.ip_address(), non_neg_integer()}]
  def trusted_proxies, do: :persistent_term.get(@trusted_key, [])
end
