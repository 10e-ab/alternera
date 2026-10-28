defmodule AlterneraProxy.TrustedProxies do
  @moduledoc """
  The client address of a web request, read from `X-Forwarded-For` only when
  the request arrived through a proxy the operator named.
  `AlterneraProxyWeb.Plugs.ClientIp` rewrites `conn.remote_ip` with it; a
  LiveView, and the sign-in throttle (`Accounts.Preparations.ThrottleSignIn`),
  call `resolve/2` with the peer and headers they hold.

  `conn.remote_ip` is the address that opened the socket. With nothing in front
  of Phoenix that is the caller, which is what
  `AlterneraProxy.Proxy.AuthRateLimiter` wants: it blocks an address for a
  minute after ten failed authentications, and `WebhookController` keys token
  guesses on it. Put an HTTP-terminating balancer in front — the topology
  `docs/MULTI_INSTANCE_DEPLOYMENT_PLAN.md` describes for the web port — and
  every caller arrives from the balancer instead, so ten bad tokens from
  anyone lock out every legitimate webhook caller for the block duration.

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

  ## Configuration

  `WEB_TRUSTED_PROXIES` is a comma-separated list of addresses or CIDR blocks
  (`10.0.0.0/8,192.168.1.5,2001:db8::/32`), read in `config/runtime.exs` and
  parsed at boot by `AlterneraProxy.Application` through `configure!/1`. **Unset is the default and changes nothing** — the plug
  returns immediately and `conn.remote_ip` stays the peer address, so an
  installation with nothing in front is unaffected and can never be talked
  into believing a forged header. This mirrors the proxy port, where
  `PROXY_PROTOCOL_ENABLED` is likewise the operator saying a balancer is in
  front (`HttpProxyServer.read_proxy_protocol_header/1`).

  An address in the list is trusted to report addresses, so list the balancer,
  not the internet.
  """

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
  defp client_from_forwarded(forwarded, trusted) do
    forwarded
    |> Enum.flat_map(&String.split(&1, ","))
    |> Enum.map(&String.trim/1)
    |> Enum.map(&parse_address/1)
    |> Enum.reverse()
    |> Enum.find(fn
      nil -> false
      ip -> not trusted?(ip, trusted)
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
    {address, prefix} =
      case String.split(entry, "/", parts: 2) do
        [address] -> {address, nil}
        [address, prefix] -> {address, prefix}
      end

    case {parse_address(address), prefix} do
      {nil, _} ->
        raise ArgumentError,
              "WEB_TRUSTED_PROXIES: #{inspect(entry)} is not an IP address or CIDR block"

      {ip, nil} ->
        {ip, full_prefix(ip)}

      {ip, prefix} ->
        {ip, parse_prefix!(prefix, ip, entry)}
    end
  end

  defp parse_prefix!(prefix, ip, entry) do
    max = full_prefix(ip)

    case Integer.parse(prefix) do
      {length, ""} when length >= 0 and length <= max ->
        length

      _ ->
        raise ArgumentError,
              "WEB_TRUSTED_PROXIES: #{inspect(entry)} has a prefix length outside 0..#{max}"
    end
  end

  defp full_prefix(ip) when tuple_size(ip) == 4, do: 32
  defp full_prefix(ip) when tuple_size(ip) == 8, do: 128

  defp parse_address(value) when is_binary(value) do
    case value
         |> String.trim()
         |> strip_brackets()
         |> String.to_charlist()
         |> :inet.parse_address() do
      {:ok, ip} -> normalize(ip)
      {:error, _} -> nil
    end
  end

  defp parse_address(_), do: nil

  # A bracketed literal is how a port-carrying IPv6 entry is written; the port
  # itself is not part of the address and is dropped by the parse.
  defp strip_brackets("[" <> rest) do
    rest |> String.split("]", parts: 2) |> hd()
  end

  defp strip_brackets(value), do: value

  # An IPv4-mapped IPv6 address (`::ffff:10.0.0.1`) is the same host as its
  # IPv4 form, and a dual-stack listener reports peers either way — so both
  # sides of a comparison are folded to IPv4 first.
  defp normalize({0, 0, 0, 0, 0, 0xFFFF, ab, cd}) do
    <<a, b>> = <<ab::16>>
    <<c, d>> = <<cd::16>>
    {a, b, c, d}
  end

  defp normalize(ip), do: ip

  defp trusted?(ip, trusted) when is_tuple(ip) do
    ip = normalize(ip)
    Enum.any?(trusted, fn {block, prefix} -> in_block?(ip, block, prefix) end)
  end

  defp trusted?(_ip, _trusted), do: false

  defp in_block?(ip, block, prefix) when tuple_size(ip) == tuple_size(block) do
    bits = bit_size_of(ip)
    <<ip_prefix::bitstring-size(^prefix), _::bitstring>> = encode(ip, bits)
    <<block_prefix::bitstring-size(^prefix), _::bitstring>> = encode(block, bits)
    ip_prefix == block_prefix
  end

  defp in_block?(_ip, _block, _prefix), do: false

  defp bit_size_of(ip) when tuple_size(ip) == 4, do: 8
  defp bit_size_of(ip) when tuple_size(ip) == 8, do: 16

  defp encode(ip, bits) do
    ip
    |> Tuple.to_list()
    |> Enum.reduce(<<>>, fn part, acc -> <<acc::bitstring, part::size(bits)>> end)
  end

  @doc """
  Parses `WEB_TRUSTED_PROXIES` and installs the result for this node. Called
  once from `AlterneraProxy.Application.start/2` — not from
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
