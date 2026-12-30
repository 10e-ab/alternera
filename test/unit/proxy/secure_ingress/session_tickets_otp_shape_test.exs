defmodule Alternera.Proxy.SecureIngress.SessionTicketsOtpShapeTest do
  @moduledoc """
  Pins the undocumented OTP `ssl` internals that
  `SecureIngress.SessionTickets` replicates (`tls_socket:upgrade(server, …)`
  with an injected `tls_server_session_ticket` tracker).

  This file deliberately runs under plain `mix test`: the integration
  resumption suite is tagged `:integration` and excluded both locally and in
  CI, and the production code reacts to shape drift by SILENTLY falling back
  to full handshakes — so without this tripwire an OTP bump would degrade
  every ingress TLS handshake with nothing red anywhere. Each assertion here
  mirrors one call the handshake/tracker path makes; if an OTP upgrade
  breaks one, fix `SessionTickets` against the new internals and re-run the
  integration suite before re-pinning.
  """

  use ExUnit.Case, async: true

  alias Alternera.Test.MtlsFixtures

  test ":ssl_config.handle_options/4 returns the config 9-tuple the handshake destructures" do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false])
    on_exit(fn -> :gen_tcp.close(listen) end)

    fx = MtlsFixtures.fixtures()

    opts = [
      {:session_tickets, :stateless_with_cert},
      {:certs_keys, [%{cert: fx.server.cert_der, key: fx.server.key}]},
      {:versions, [:"tlsv1.3", :"tlsv1.2"]},
      {:mode, :binary},
      {:active, false}
    ]

    assert {:ok, config} = :ssl_config.handle_options(listen, opts, :server, :undefined)

    # The exact destructure prepare_connection/3 performs (#config{} in
    # ssl_internal.hrl: ssl, inet_user, emulated, trackers, inet_ssl,
    # transport_info, connection_cb, tab).
    assert {:config, ssl_opts_map, _inet_user, em_opts, _trackers, _inet_ssl, cb_info, _cb, _tab} =
             config

    assert %{session_tickets: :stateless_with_cert} = ssl_opts_map
    assert is_list(em_opts)

    transport = elem(cb_info, 0)
    assert is_atom(transport)
    assert is_list(:tls_socket.internal_inet_values(transport))
    assert {:ok, _port} = :tls_socket.port(transport, listen)
  end

  test "ssl option validation failures arrive as thrown {:error, _} (the shape we catch)" do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false])
    on_exit(fn -> :gen_tcp.close(listen) end)

    assert {:error, _reason} =
             catch_throw(
               :ssl_config.handle_options(
                 listen,
                 [{:session_tickets, :stateless_with_cert}, {:verify, :bogus}],
                 :server,
                 :undefined
               )
             )
  end

  test "the per-listener ticket tracker starts with init_tracker's args and mints tickets" do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false])
    on_exit(fn -> :gen_tcp.close(listen) end)

    lifetime = :ssl_config.get_ticket_lifetime()
    store_size = :ssl_config.get_ticket_store_size()
    assert is_integer(lifetime) and lifetime > 0
    assert is_integer(store_size) and store_size > 0

    assert {:ok, tracker} =
             :tls_server_session_ticket_sup.start_child([
               listen,
               :stateless_with_cert,
               lifetime,
               store_size,
               0,
               :undefined,
               :undefined
             ])

    # Mint a ticket exactly as tls_server_connection_1_3 does post-handshake:
    # anything but a #new_session_ticket{} means the stateless_with_cert mode
    # no longer works the way the ingress relies on.
    # `ssl` makes the call itself, so either arity serves the ingress: OTP
    # 29.2 added the server name, and whether it chose the certificate.
    args = [
      tracker,
      :sha256,
      :crypto.strong_rand_bytes(48),
      MtlsFixtures.fixtures().client.cert_der
    ]

    Code.ensure_loaded!(:tls_server_session_ticket)

    args =
      if function_exported?(:tls_server_session_ticket, :new, 6),
        do: args ++ ["ingress.example", false],
        else: args

    ticket = apply(:tls_server_session_ticket, :new, args)

    refute ticket == :no_ticket, "tracker degraded to no_ticket — is it running?"
    assert is_tuple(ticket) and elem(ticket, 0) == :new_session_ticket
  end

  test "the upgrade-path session-id tracker starts (the second injected tracker)" do
    assert {:ok, pid} = :ssl_upgrade_server_session_cache_sup.start_child(:normal)
    assert is_pid(pid)
  end
end
