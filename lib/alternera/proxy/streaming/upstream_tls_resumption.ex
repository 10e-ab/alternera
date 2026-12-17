defmodule Alternera.Proxy.Streaming.UpstreamTlsResumption do
  @moduledoc """
  Upstream TLS dials never resume a session: every connection runs a full
  handshake.

  OTP keeps what a client could resume in stores that belong to the node,
  not to a tenant. With `session_tickets: :auto` a TLS 1.3 ticket goes into
  the one `tls_client_ticket_store` and the next handshake picks a ticket by
  SNI and cipher alone; the TLS 1.2 session cache (`reuse_sessions: true`,
  OTP's default) is keyed by host and port. Neither knows the
  tenant, the client certificate (`certs_keys`) or the verification settings
  of the dial that made the session, and a resumed handshake exchanges no
  certificate in either direction. So a dial of one tenant could resume a
  session another tenant made with its client certificate, which an upstream
  that keeps the peer certificate in the session takes as that tenant's
  identity, and a dial that verifies could resume a session made under
  `verify_none`, a skipped host or another tenant's CA with no certificate
  check at all. The pools and the HTTP/2 holders are keyed by tenant and
  client identity for the same reason; resumption sat underneath them.

  On OTP 29.1.2 the TLS 1.2 cache files a session under the SNI name and
  looks one up under the host `:ssl.connect` was given, which for the
  upgrade of a connected socket (how every upstream dial is made) is its
  address, so those dials missed it by accident; `reuse_sessions: false`
  keeps them out by intent.

  Connections are pooled, so a handshake is paid per connection, not per
  request. Resuming again would take `session_tickets: :manual` and a ticket
  store keyed as the pools are, emptied where `PoolManager` retires pools.
  """

  @session_keys [:session_tickets, :reuse_sessions, :reuse_session, :use_ticket, :early_data]

  @doc "The `:ssl.connect` options that turn resumption off, TLS 1.3 and 1.2."
  @spec options() :: keyword()
  def options, do: [session_tickets: :disabled, reuse_sessions: false]

  @doc """
  `opts` with resumption off whatever they said: every session option is
  dropped and `options/0` put in their place. Applied to the final option
  list of a dial, after the tenant's and the caller's options are merged in.
  """
  #
  # A dial limited to TLS 1.3 (a key exchange policy's Require, or a minimum
  # version of TLS 1.3) gets no `reuse_sessions`: `:ssl` refuses that TLS 1.2
  # option beside `versions: [:"tlsv1.3"]`, and there is no TLS 1.2 session
  # to resume anyway.
  @spec enforce(list()) :: list()
  def enforce(opts) when is_list(opts) do
    kept =
      Enum.reject(opts, fn
        {key, _value} -> key in @session_keys
        _flag -> false
      end)

    off =
      if List.keyfind(kept, :versions, 0) == {:versions, [:"tlsv1.3"]},
        do: [session_tickets: :disabled],
        else: options()

    {flags, pairs} = Enum.split_with(kept, &is_atom/1)
    flags ++ off ++ pairs
  end
end
