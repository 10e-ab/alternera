defmodule Alternera.Proxy.Streaming.UpstreamTlsResumptionTest do
  @moduledoc """
  An upstream TLS dial never resumes a session. OTP's client ticket store
  (TLS 1.3) and session cache (TLS 1.2) belong to the node: a session that
  one tenant made with its client certificate, or under `verify_none`, would
  be resumed by another tenant's dial to the same name or address, with no
  certificate exchanged either way.

  Each case first shows the hole is there to fall into: a plain `:ssl`
  client that resumes leaves a session in OTP's store and the listener
  resumes it. The proxy's dial to the same listener then has to run a full
  handshake, with that session still on offer.
  """
  use ExUnit.Case, async: true

  alias Alternera.Proxy.Streaming.H1Connection
  alias Alternera.Proxy.Streaming.H2Connector
  alias Alternera.Proxy.Streaming.UpstreamTlsResumption
  alias Alternera.Test.MtlsFixtures

  # Generous: a loaded CI runner has stalled a TLS handshake for more than 5 s.
  # Nothing waits this long when it works.
  @wait_ms 20_000

  @host "localhost"

  describe "options/0 and enforce/1" do
    test "turn TLS 1.3 tickets and TLS 1.2 session reuse off" do
      assert UpstreamTlsResumption.options() == [
               session_tickets: :disabled,
               reuse_sessions: false
             ]
    end

    test "enforce/1 drops every session option it is handed" do
      opts =
        UpstreamTlsResumption.enforce([
          :binary,
          {:active, false},
          {:session_tickets, :auto},
          {:reuse_sessions, true},
          {:reuse_session, <<1, 2, 3>>},
          {:use_ticket, [<<4>>]},
          {:early_data, "x"},
          {:verify, :verify_none},
          {:session_tickets, :manual}
        ])

      assert opts == [
               :binary,
               {:session_tickets, :disabled},
               {:reuse_sessions, false},
               {:active, false},
               {:verify, :verify_none}
             ]
    end

    test "the HTTP/2 base options carry them" do
      opts = H2Connector.tls_connect_base_options("example.test")

      assert Keyword.get_values(opts, :session_tickets) == [:disabled]
      assert Keyword.get_values(opts, :reuse_sessions) == [false]
    end
  end

  describe "HTTP/1.1 dial" do
    test "does not resume a TLS 1.3 session another client left a ticket for" do
      port = listener(:"tlsv1.3")
      leave_resumable_session(port, :"tlsv1.3")

      conn = h1_dial(port)
      assert_receive {:server_handshake, resumed?}, @wait_ms
      refute resumed?
      assert {:ok, [session_resumption: false]} = session_resumption(conn)
      H1Connection.close(conn)

      # A second dial of the proxy's own does not resume the first either.
      conn = h1_dial(port)
      assert_receive {:server_handshake, resumed?}, @wait_ms
      refute resumed?
      H1Connection.close(conn)
    end

    test "does not resume a TLS 1.2 session another client left in the cache" do
      port = listener(:"tlsv1.2")
      leave_resumable_session(port, :"tlsv1.2")

      conn = h1_dial(port)
      assert_receive {:server_handshake, resumed?}, @wait_ms
      refute resumed?
      assert {:ok, [session_resumption: false]} = session_resumption(conn)
      H1Connection.close(conn)
    end

    test "does not resume when the caller's options ask for it" do
      port = listener(:"tlsv1.3")
      leave_resumable_session(port, :"tlsv1.3")

      conn = h1_dial(port, session_tickets: :auto, reuse_sessions: true)
      assert_receive {:server_handshake, resumed?}, @wait_ms
      refute resumed?
      H1Connection.close(conn)
    end
  end

  describe "HTTP/2 dial" do
    # The listener speaks no HTTP/2, so `open/4` ends in an error after the
    # TLS handshake; the listener says how that handshake went.
    test "does not resume a TLS 1.3 session another client left a ticket for" do
      port = listener(:"tlsv1.3")
      leave_resumable_session(port, :"tlsv1.3")

      for extra <- [[], [session_tickets: :auto, reuse_sessions: true]] do
        assert {:error, _reason} =
                 H2Connector.open(@host, port, :https,
                   reverse_trusted?: true,
                   connect_timeout_ms: 2_000,
                   handshake_timeout_ms: 200,
                   tls_opts: [verify: :verify_none] ++ extra
                 )

        assert_receive {:server_handshake, resumed?}, @wait_ms
        refute resumed?
      end
    end

    test "does not resume a TLS 1.2 session another client left in the cache" do
      port = listener(:"tlsv1.2")
      leave_resumable_session(port, :"tlsv1.2")

      assert {:error, _reason} =
               H2Connector.open(@host, port, :https,
                 reverse_trusted?: true,
                 connect_timeout_ms: 2_000,
                 handshake_timeout_ms: 200,
                 tls_opts: [verify: :verify_none]
               )

      assert_receive {:server_handshake, resumed?}, @wait_ms
      refute resumed?
    end
  end

  # ── helpers ──────────────────────────────────────────────────────────────

  defp h1_dial(port, extra_tls_opts \\ []) do
    conn =
      H1Connection.new(
        host: @host,
        port: port,
        scheme: :https,
        reverse_trusted?: true,
        tls_opts: [verify: :verify_none] ++ extra_tls_opts
      )

    assert {:ok, conn} = H1Connection.connect(conn)
    assert conn.transport == :tls
    conn
  end

  defp session_resumption(conn),
    do: :ssl.connection_information(conn.socket, [:session_resumption])

  # A TLS listener of one protocol version that resumes sessions (stateless
  # tickets on TLS 1.3, the session-id cache on TLS 1.2) and tells the test
  # after each handshake whether it was a resumption. It echoes what it is
  # sent, which lets a client know its post-handshake messages (the tickets)
  # have been read.
  defp listener(version) do
    fx = MtlsFixtures.fixtures()

    version_opts =
      case version do
        :"tlsv1.3" -> [versions: [:"tlsv1.3"], session_tickets: :stateless]
        :"tlsv1.2" -> [versions: [:"tlsv1.2"], reuse_sessions: true]
      end

    {:ok, lsock} =
      :ssl.listen(
        0,
        [
          certs_keys: [%{cert: fx.server.cert_der, key: fx.server.key}],
          verify: :verify_none,
          active: false,
          mode: :binary,
          reuseaddr: true
        ] ++ version_opts
      )

    {:ok, {_addr, port}} = :ssl.sockname(lsock)
    test_pid = self()
    acceptor = spawn(fn -> accept_loop(lsock, test_pid) end)

    on_exit(fn ->
      :ssl.close(lsock)
      Process.exit(acceptor, :kill)
    end)

    port
  end

  defp accept_loop(lsock, test_pid) do
    with {:ok, tsock} <- :ssl.transport_accept(lsock),
         {:ok, ssock} <- :ssl.handshake(tsock, @wait_ms) do
      {:ok, [session_resumption: resumed?]} =
        :ssl.connection_information(ssock, [:session_resumption])

      send(test_pid, {:server_handshake, resumed?})
      spawn(fn -> echo(ssock) end) |> then(&:ssl.controlling_process(ssock, &1))
    end

    accept_loop(lsock, test_pid)
  end

  defp echo(ssock) do
    case :ssl.recv(ssock, 0, @wait_ms) do
      {:ok, data} ->
        _ = :ssl.send(ssock, data)
        echo(ssock)

      {:error, _reason} ->
        :ssl.close(ssock)
    end
  end

  # What another tenant's dial used to do: a client that keeps its session
  # in OTP's node-wide store. Proves the listener resumes it, and leaves a
  # session on offer for the next dial.
  defp leave_resumable_session(port, version) do
    refute resuming_client(port, version), "the first handshake cannot be a resumption"
    assert_receive {:server_handshake, false}, @wait_ms

    assert resuming_client(port, version),
           "the listener did not resume: the test would prove nothing"

    assert_receive {:server_handshake, true}, @wait_ms
  end

  defp resuming_client(port, version) do
    # Both versions, as the proxy offers them (OTP refuses a session option
    # of a version that is not offered); the listener picks. It verifies the
    # listener: OTP keeps a TLS 1.2 session only for a client that does.
    opts = [
      verify: :verify_peer,
      cacerts: [MtlsFixtures.fixtures().server.root_der],
      server_name_indication: String.to_charlist(@host),
      versions: [:"tlsv1.3", :"tlsv1.2"],
      session_tickets: :auto,
      reuse_sessions: true
    ]

    {:ok, socket} =
      case version do
        :"tlsv1.3" ->
          {:ok, tcp} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], @wait_ms)
          :ssl.connect(tcp, opts, @wait_ms)

        # OTP 29.1.2 files a TLS 1.2 session under the SNI name and looks one
        # up under the host `:ssl.connect` was given, which for the upgrade of
        # a connected socket is its address: the two meet only on a dial by
        # name. The proxy's dials are upgrades, so today they miss the cache
        # by that accident; `reuse_sessions: false` is what keeps them out of
        # it by intent.
        :"tlsv1.2" ->
          :ssl.connect(
            String.to_charlist(@host),
            port,
            [:binary, :inet, {:active, false} | opts],
            @wait_ms
          )
      end

    {:ok, [session_resumption: resumed?]} =
      :ssl.connection_information(socket, [:session_resumption])

    # The echo comes after the tickets on the wire, so they are stored.
    :ok = :ssl.send(socket, "ping")
    {:ok, "ping"} = :ssl.recv(socket, 4, @wait_ms)
    :ssl.close(socket)

    resumed?
  end
end
