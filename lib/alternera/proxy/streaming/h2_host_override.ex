defmodule Alternera.Proxy.Streaming.H2HostOverride do
  @moduledoc """
  When the `host` field of a forward-door HTTP/2 stream names its target
  instead of `:authority`.

  A forward-proxy h2c client's `:authority` is whatever address it dialed
  the PROXY at: the proxy's own when it connected directly, a relay's when
  the companion byte relay is in front. Dialing that authority sends the
  request back into the proxy or the relay and round again. `host` is where
  such a client wants to go, so a `host` that differs decides the upstream.

  The rule is asked for every stream. `Http2Handler` asks it for the first
  stream of a connection, to decide whether the connection can be served at
  all, and `H2HolderCodec.resolve_forward_target/2` asks it for each stream,
  so two streams of one connection that name two hosts are served, matched
  and recorded as two hosts.

  This cannot capture a well-formed origin request: HTTP/2 forbids a `host`
  that disagrees with `:authority` (RFC 9113 §8.3.1). The MITM/ALPN entry
  point is excluded unless `:authority` carries the proxy's own port: there
  `:authority` IS the origin.
  """

  alias Alternera.Settings.Defaults

  # The cleartext forward-proxy entry points (`PathSelector`).
  @cleartext_entry_points [:h2_cleartext, :h2_upgrade]

  @doc """
  The target `host` names for a stream, or nil when `:authority` stands.

  A `host` is usable when it is present, non-empty and does not carry the
  proxy's own port (that would trade one self-loop for another). It decides
  the target when `:authority` carries the proxy's own port, on any entry
  point, or when it differs from `:authority` on a cleartext entry point.
  """
  @spec for_stream(atom() | nil, String.t() | nil, String.t() | nil) :: String.t() | nil
  def for_stream(entry_point, authority, host) do
    case usable(host) do
      nil ->
        nil

      ^authority ->
        nil

      host ->
        if entry_point in @cleartext_entry_points or points_to_self?(authority),
          do: host,
          else: nil
    end
  end

  @doc """
  True when the port in `authority` is the proxy's own listening port.

  Mint clients that connect with `Mint.HTTP2.connect(:http, host,
  proxy_port)` set `:authority` to the connect target, so without this check
  the codec would open an upstream socket back to the proxy's own listener
  and recurse.

  Detection is port-only on purpose: no request that reaches this proxy has
  a real upstream on the port the proxy itself uses, whatever the hostname.
  An authority with no port means the scheme's default port, which the
  proxy's cleartext listener never binds, so it cannot collide.
  """
  @spec points_to_self?(term()) :: boolean()
  def points_to_self?(authority) when is_binary(authority) do
    proxy_port = Defaults.server_port()

    case :binary.split(authority, Alternera.HeaderUtils.colon()) do
      [_host, port_str] -> match?({^proxy_port, ""}, Integer.parse(port_str))
      [_host_only] -> false
    end
  end

  def points_to_self?(_), do: false

  defp usable(host) when is_binary(host) and host != "" do
    if points_to_self?(host), do: nil, else: host
  end

  defp usable(_), do: nil
end
