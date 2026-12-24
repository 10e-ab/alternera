defmodule Alternera.Proxy.SecureIngress.SessionTicketsReverseTest do
  @moduledoc """
  The reverse door's half of `SessionTickets`: the server name read ahead
  of the handshake, a paused handshake (`handshake: :hello`) on a
  connection that carries its site's ticket tracker, and the site's say at
  the continue.

  It runs under plain `mix test` for the reason
  `SessionTicketsOtpShapeTest` gives: the listener's own resumption test
  is an integration test, and a drift in OTP's internals makes this path
  fall back to full handshakes without a failure anywhere else.
  """

  # async: false — the ticket trackers and the fallback latch are node-wide
  # persistent terms, and `init_reverse_tracker/1` clears the latch.
  use ExUnit.Case, async: false

  alias Alternera.Proxy.SecureIngress.SessionTickets
  alias Alternera.ReverseProxy.Listener
  alias Alternera.Test.MtlsFixtures

  @timeout 5_000
  # How long a connection that must get no ticket is given to get one.
  @no_ticket_wait_ms 300

  setup do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    :ok = SessionTickets.init_reverse_tracker(listen)

    on_exit(fn ->
      :gen_tcp.close(listen)
      :persistent_term.erase({SessionTickets, :fallback_latched, :reverse})
    end)

    {:ok, port} = :inet.port(listen)
    fx = MtlsFixtures.fixtures()

    %{
      listen: listen,
      port: port,
      sni: ~c"resume-#{System.unique_integer([:positive])}.test",
      site_opts: [certs_keys: [%{cert: fx.server.cert_der, key: fx.server.key}]]
    }
  end

  # One connection as the listener serves it: the server name read ahead,
  # the handshake paused at the hello on the tracker of `site`, then
  # continued with the site's options and its answer on resumption.
  defp serve(ctx, resumable?, site) do
    parent = self()

    spawn_link(fn ->
      {:ok, tcp} = :gen_tcp.accept(ctx.listen, @timeout)
      hello_opts = [handshake: :hello, mode: :binary, active: false]
      prepared = SessionTickets.prepare_hello(tcp, hello_opts, ctx.listen)
      {:ok, name} = SessionTickets.peek_server_name(tcp, @timeout)

      {:ok, hello_socket, extensions, tickets} =
        SessionTickets.handshake_hello(tcp, hello_opts, @timeout, prepared, {ctx.listen, site})

      send(parent, {:hello, tickets, extensions, name})

      continue_opts =
        ctx.site_opts ++
          [versions: [:"tlsv1.3"]] ++ SessionTickets.continue_options(tickets, resumable?)

      {:ok, socket} = :ssl.handshake_continue(hello_socket, continue_opts, @timeout)
      serve_ping(socket)
    end)
  end

  defp serve_ping(socket) do
    {:ok, "ping"} = :ssl.recv(socket, 4, @timeout)
    :ok = :ssl.send(socket, "pong")
    # The client closes first, once it has its ticket or has given up on one.
    _ = :ssl.recv(socket, 0, @timeout)
    :ssl.close(socket)
  end

  # Connects, offering `ticket` when one is given, and returns whether the
  # handshake resumed and the ticket this connection was issued (nil for
  # none). The client keeps its tickets by hand: a ticket arrives as a
  # message, so nothing here waits on OTP's own store.
  defp connect(ctx, ticket, wait_ms, extra \\ []) do
    offer = if ticket, do: [use_ticket: [ticket]] ++ extra, else: extra

    {:ok, socket} =
      :ssl.connect(
        ~c"localhost",
        ctx.port,
        [
          versions: [:"tlsv1.3"],
          verify: :verify_none,
          session_tickets: :manual,
          server_name_indication: ctx.sni,
          mode: :binary,
          active: false
        ] ++ offer,
        @timeout
      )

    {:ok, [session_resumption: resumed]} =
      :ssl.connection_information(socket, [:session_resumption])

    :ok = :ssl.send(socket, "ping")
    {:ok, "pong"} = :ssl.recv(socket, 4, @timeout)

    issued =
      receive do
        {:ssl, :session_ticket, issued} -> issued
      after
        wait_ms -> nil
      end

    :ssl.close(socket)
    {resumed, issued}
  end

  # `resumable?` is the site's answer; a site that may resume is waited on
  # for its ticket, any other only for as long as an unwanted one would take.
  defp round_trip(ctx, resumable?, opts \\ []) do
    serve(ctx, resumable?, Keyword.get(opts, :site, "site-a"))
    wait_ms = if resumable?, do: @timeout, else: @no_ticket_wait_ms
    {resumed, issued} = connect(ctx, Keyword.get(opts, :ticket), wait_ms)
    assert_receive {:hello, tickets, extensions, name}, @timeout
    %{resumed: resumed, ticket: issued, tickets: tickets, extensions: extensions, name: name}
  end

  test "the server name is read ahead and the paused handshake still reads the hello", ctx do
    assert %{resumed: false, tickets: :tickets, extensions: %{sni: sni}, name: name} =
             round_trip(ctx, true)

    assert sni == ctx.sni
    assert name == List.to_string(ctx.sni)
    refute SessionTickets.fallback_latched?(:reverse)
  end

  # A tracker's key encrypts its tickets, so a ticket of one site does not
  # decrypt on a connection that carries another site's tracker.
  test "a ticket resumes only at the site that issued it", ctx do
    assert %{resumed: false, ticket: %{} = ticket} = round_trip(ctx, true, site: "site-a")

    assert %{resumed: false, tickets: :tickets} =
             round_trip(ctx, true, site: "site-b", ticket: ticket)

    assert %{resumed: true} = round_trip(ctx, true, site: "site-a", ticket: ticket)

    assert %{"site-a" => tracker_a, "site-b" => tracker_b} =
             SessionTickets.reverse_trackers(ctx.listen)

    assert tracker_a != tracker_b
  end

  test "a site keeps one tracker however many connections it gets", ctx do
    for _connection <- 1..3, do: round_trip(ctx, true)
    assert [{"site-a", _tracker}] = Map.to_list(SessionTickets.reverse_trackers(ctx.listen))
  end

  @tag capture_log: true
  test "a tracker that died is replaced, and its tickets go with it", ctx do
    assert %{ticket: %{} = ticket} = round_trip(ctx, true)
    %{"site-a" => tracker} = SessionTickets.reverse_trackers(ctx.listen)

    ref = Process.monitor(tracker)
    Process.exit(tracker, :kill)
    assert_receive {:DOWN, ^ref, :process, ^tracker, _reason}, @timeout

    assert %{resumed: false, tickets: :tickets, ticket: %{} = fresh} =
             round_trip(ctx, true, ticket: ticket)

    assert %{resumed: true} = round_trip(ctx, true, ticket: fresh)
    assert %{"site-a" => replacement} = SessionTickets.reverse_trackers(ctx.listen)
    assert replacement != tracker
    refute SessionTickets.fallback_latched?(:reverse)
  end

  test "a connection whose site is not known gets no tickets", ctx do
    parent = self()

    spawn_link(fn ->
      {:ok, tcp} = :gen_tcp.accept(ctx.listen, @timeout)
      hello_opts = [handshake: :hello, mode: :binary, active: false]

      assert {:prepared, _connection} =
               prepared = SessionTickets.prepare_hello(tcp, hello_opts, ctx.listen)

      # The name is read and the bytes put back, as for any connection;
      # the plain handshake then reads them.
      assert {:ok, name} = SessionTickets.peek_server_name(tcp, @timeout)
      assert name == List.to_string(ctx.sni)

      {:ok, hello_socket, _extensions, tickets} =
        SessionTickets.handshake_hello(tcp, hello_opts, @timeout, prepared, nil)

      send(parent, {:tickets, tickets})

      {:ok, socket} =
        :ssl.handshake_continue(
          hello_socket,
          ctx.site_opts ++ SessionTickets.continue_options(tickets, true),
          @timeout
        )

      serve_ping(socket)
    end)

    assert {false, nil} = connect(ctx, nil, @no_ticket_wait_ms)
    assert_receive {:tickets, :no_tickets}, @timeout
  end

  test "a second connection to a site that may resume resumes", ctx do
    assert %{resumed: false, ticket: %{} = ticket} = round_trip(ctx, true)
    assert %{resumed: true, tickets: :tickets} = round_trip(ctx, true, ticket: ticket)
  end

  # The ticket is the site's own and its tracker is on the connection, so
  # only `session_tickets: :disabled` at the continue stands in its way.
  test "a site that may not resume refuses a ticket its own key would open", ctx do
    assert %{resumed: false, ticket: %{} = ticket} = round_trip(ctx, true)
    assert %{resumed: false, ticket: nil} = round_trip(ctx, false, ticket: ticket)
  end

  test "a site that may not resume issues no ticket", ctx do
    assert %{resumed: false, ticket: nil, tickets: :tickets} = round_trip(ctx, false)
  end

  # Early data is the only thing a replayed ticket could replay. A ticket
  # that allows it says so in an `early_data` extension, which the tracker's
  # `max_early_data_size` of 0 leaves out.
  test "a ticket allows no early data", ctx do
    assert %{ticket: %{ticket: new_session_ticket}} = round_trip(ctx, true)

    assert {:new_session_ticket, _lifetime, _age_add, _nonce, _ticket, extensions} =
             new_session_ticket

    refute Map.has_key?(extensions, :early_data),
           "the reverse door's tickets allow 0-RTT early data: #{inspect(extensions)}"
  end

  # The key that encrypts tickets lives in the tracker's state and nowhere
  # else: a new listener starts trackers with keys of their own.
  test "a ticket does not outlive its listener", ctx do
    assert %{resumed: false, ticket: %{} = ticket} = round_trip(ctx, true)
    %{"site-a" => tracker} = SessionTickets.reverse_trackers(ctx.listen)

    # The tracker monitors the listen socket and goes with it.
    ref = Process.monitor(tracker)
    :gen_tcp.close(ctx.listen)
    assert_receive {:DOWN, ^ref, :process, ^tracker, _reason}, @timeout

    ctx = Map.merge(ctx, new_listener())
    :ok = SessionTickets.init_reverse_tracker(ctx.listen)

    assert %{resumed: false, tickets: :tickets} = round_trip(ctx, true, ticket: ticket)
  end

  # Early data is refused by the server, not only left out of its tickets:
  # a ticket altered to claim an allowance, as a hostile client would
  # alter it, still gets its early data rejected.
  test "early data sent on a ticket that claims to allow it is rejected", ctx do
    assert %{ticket: %{ticket: new_session_ticket} = ticket} = round_trip(ctx, true)
    {:new_session_ticket, lifetime, age_add, nonce, opaque, extensions} = new_session_ticket
    allowance = Map.put(extensions, :early_data, {:early_data_indication_nst, 16_384})

    forged = %{
      ticket
      | ticket: {:new_session_ticket, lifetime, age_add, nonce, opaque, allowance}
    }

    # `serve_ping/1` takes "ping" as the first four bytes: early data that
    # got through would be read in its place and fail the server.
    serve(ctx, true, "site-a")
    assert {true, _ticket} = connect(ctx, forged, @timeout, early_data: "EVIL")
    assert_receive {:ssl, _socket, {:early_data, :rejected}}, @timeout
    assert_receive {:hello, :tickets, _extensions, _name}, @timeout
  end

  describe "the two doors" do
    # The ingress door's handshake on this listener.
    defp serve_ingress(ctx) do
      spawn_link(fn ->
        {:ok, tcp} = :gen_tcp.accept(ctx.listen, @timeout)

        {:ok, socket} =
          SessionTickets.handshake(
            tcp,
            ctx.site_opts ++ [versions: [:"tlsv1.3"], mode: :binary, active: false],
            @timeout
          )

        serve_ping(socket)
      end)
    end

    # Both doors issue tickets here, so a ticket that fails to resume fails
    # on its key and on nothing else.
    test "a ticket of one door does not resume at the other", ctx do
      assert %{resumed: false, ticket: %{} = reverse_ticket} = round_trip(ctx, true)

      # The ingress door's tracker, on the same listen socket.
      :ok = SessionTickets.init_tracker(ctx.listen)
      serve_ingress(ctx)
      assert {false, %{} = ingress_ticket} = connect(ctx, reverse_ticket, @timeout)

      serve_ingress(ctx)
      assert {true, _ticket} = connect(ctx, ingress_ticket, @timeout)

      assert %{resumed: false, tickets: :tickets} = round_trip(ctx, true, ticket: ingress_ticket)
      assert %{resumed: true} = round_trip(ctx, true, ticket: reverse_ticket)
    end
  end

  test "the trackers of sites no longer served are stopped", ctx do
    round_trip(ctx, true, site: "site-a")
    round_trip(ctx, true, site: "site-b")
    %{"site-a" => kept, "site-b" => dropped} = SessionTickets.reverse_trackers(ctx.listen)

    ref = Process.monitor(dropped)
    assert :ok = SessionTickets.prune_site_trackers(ctx.listen, &(&1 == "site-a"))
    assert_receive {:DOWN, ^ref, :process, ^dropped, _reason}, @timeout

    assert SessionTickets.reverse_trackers(ctx.listen) == %{"site-a" => kept}
    assert Process.alive?(kept)
  end

  # A handler of a listener that has gone must not switch resumption off
  # for the one that replaced it.
  test "a connection whose listener's table is gone gets no tickets and latches nothing", ctx do
    table =
      {SessionTickets, :trackers, :reverse}
      |> :persistent_term.get()
      |> Map.fetch!(ctx.listen)

    parent = self()

    spawn_link(fn ->
      {:ok, tcp} = :gen_tcp.accept(ctx.listen, @timeout)
      hello_opts = [handshake: :hello, mode: :binary, active: false]
      prepared = SessionTickets.prepare_hello(tcp, hello_opts, ctx.listen)
      :ets.delete(table)

      {:ok, hello_socket, _extensions, tickets} =
        SessionTickets.handshake_hello(
          tcp,
          hello_opts,
          @timeout,
          prepared,
          {ctx.listen, "site-a"}
        )

      send(parent, {:tickets, tickets})
      {:ok, socket} = :ssl.handshake_continue(hello_socket, ctx.site_opts, @timeout)
      serve_ping(socket)
    end)

    assert {false, nil} = connect(ctx, nil, @no_ticket_wait_ms)
    assert_receive {:tickets, :no_tickets}, @timeout
    refute SessionTickets.fallback_latched?(:reverse)
  end

  test "with resumption switched off the handshake is the plain one", ctx do
    previous = Application.get_env(:alternera, :reverse_proxy, [])

    Application.put_env(
      :alternera,
      :reverse_proxy,
      Keyword.put(previous, :session_resumption, false)
    )

    on_exit(fn -> Application.put_env(:alternera, :reverse_proxy, previous) end)

    ctx = Map.merge(ctx, new_listener())
    :ok = SessionTickets.init_reverse_tracker(ctx.listen)
    refute SessionTickets.reverse_available?(ctx.listen)

    # The site would resume: it is the listener that has no tickets.
    serve(ctx, true, "site-a")
    assert {false, nil} = connect(ctx, nil, @no_ticket_wait_ms)
    assert_receive {:hello, :no_tickets, _extensions, _name}, @timeout
  end

  defp new_listener do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    on_exit(fn -> :gen_tcp.close(listen) end)
    {:ok, port} = :inet.port(listen)
    %{listen: listen, port: port}
  end

  describe "reading the server name ahead of the handshake" do
    # A real ClientHello, as an OTP client sends it.
    defp client_hello(sni) do
      {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false])
      {:ok, port} = :inet.port(listen)

      client =
        spawn(fn ->
          :ssl.connect(
            ~c"localhost",
            port,
            [verify: :verify_none, server_name_indication: sni],
            500
          )
        end)

      {:ok, tcp} = :gen_tcp.accept(listen, @timeout)
      hello = read_hello(tcp, <<>>)
      :gen_tcp.close(tcp)
      :gen_tcp.close(listen)
      Process.exit(client, :kill)
      hello
    end

    defp read_hello(tcp, read) do
      {:ok, data} = :gen_tcp.recv(tcp, 0, @timeout)
      read = read <> data
      if SessionTickets.hello_progress(read) == :complete, do: read, else: read_hello(tcp, read)
    end

    # A raw client that sends `parts` one at a time, and the accepted socket.
    defp raw_client(ctx, parts) do
      {:ok, client} = :gen_tcp.connect(~c"localhost", ctx.port, [:binary, active: false])
      {:ok, tcp} = :gen_tcp.accept(ctx.listen, @timeout)

      spawn_link(fn ->
        for part <- parts do
          :ok = :gen_tcp.send(client, part)
          Process.sleep(30)
        end

        Process.sleep(:infinity)
      end)

      tcp
    end

    test "every strict prefix of a hello asks for more, the whole one is complete", ctx do
      hello = client_hello(ctx.sni)

      for size <- 0..(byte_size(hello) - 1) do
        assert SessionTickets.hello_progress(binary_part(hello, 0, size)) == :more,
               "#{size} of #{byte_size(hello)} bytes"
      end

      assert SessionTickets.hello_progress(hello) == :complete
    end

    test "what is not a ClientHello is not waited on" do
      assert SessionTickets.hello_progress("GET / HTTP/1.1\r\n") == :unreadable
      # An alert record, and a handshake record that holds a ServerHello.
      assert SessionTickets.hello_progress(<<21, 3, 3, 0, 2, 2, 40>>) == :unreadable
      assert SessionTickets.hello_progress(<<22, 3, 3, 0, 4, 2, 0, 0, 0>>) == :unreadable
      # A hello that announces more than is ever read ahead, and one that
      # is longer than that.
      assert SessionTickets.hello_progress(<<22, 3, 3, 0, 4, 1, 1, 0, 0>>) == :unreadable
      oversized = <<22, 3, 3, 0xFF, 0xFF, 1, 0, 0x40, 0>> <> :binary.copy(<<0>>, 17_000)
      assert SessionTickets.hello_progress(oversized) == :unreadable
      # An empty handshake record, which could be repeated without end.
      assert SessionTickets.hello_progress(<<22, 3, 3, 0, 0>>) == :unreadable
      assert SessionTickets.hello_progress(<<22, 3, 3, 0, 1, 1, 22, 3, 3, 0, 0>>) == :unreadable
    end

    # A hello may be cut into records of any size: one byte each here.
    test "a hello in many small records is read whole", ctx do
      <<22, 3, _minor, _length::16, message::binary>> = client_hello(ctx.sni)
      records = for <<byte <- message>>, into: <<>>, do: <<22, 3, 3, 1::16, byte>>

      assert SessionTickets.hello_progress(records) == :complete
      tcp = raw_client(ctx, [records])
      assert SessionTickets.peek_server_name(tcp, @timeout) == {:ok, List.to_string(ctx.sni)}
    end

    test "a hello that arrives in pieces is read whole and put back", ctx do
      hello = client_hello(ctx.sni)
      {first, rest} = :erlang.split_binary(hello, 7)
      {second, third} = :erlang.split_binary(rest, div(byte_size(rest), 2))
      tcp = raw_client(ctx, [first, second, third])

      assert SessionTickets.peek_server_name(tcp, @timeout) == {:ok, List.to_string(ctx.sni)}
      assert {:ok, ^hello} = :gen_tcp.recv(tcp, byte_size(hello), @timeout)
    end

    test "bytes that are no hello are put back with no name", ctx do
      tcp = raw_client(ctx, ["GET / HTTP/1.1\r\n\r\n"])
      assert SessionTickets.peek_server_name(tcp, @timeout) == {:ok, nil}
      assert {:ok, "GET / HTTP/1.1\r\n\r\n"} = :gen_tcp.recv(tcp, 0, @timeout)
    end

    test "a client that sends half a hello and stops runs into the timeout", ctx do
      hello = client_hello(ctx.sni)
      tcp = raw_client(ctx, [binary_part(hello, 0, 40)])
      assert SessionTickets.peek_server_name(tcp, 200) == {:error, :timeout}
    end

    test "a client that goes away is an error", ctx do
      {:ok, client} = :gen_tcp.connect(~c"localhost", ctx.port, [:binary, active: false])
      {:ok, tcp} = :gen_tcp.accept(ctx.listen, @timeout)
      :gen_tcp.close(client)
      assert SessionTickets.peek_server_name(tcp, @timeout) == {:error, :closed}
    end
  end

  # The site matched from the hello `:ssl` parsed has the last word: a
  # connection that carries another site's tracker gets no tickets.
  test "Listener.site_tickets/3 gives tickets only to the site whose tracker is on the connection" do
    assert Listener.site_tickets(:tickets, {:listen, "site-a"}, %{site_id: "site-a"}) == :tickets

    assert Listener.site_tickets(:tickets, {:listen, "site-a"}, %{site_id: "site-b"}) ==
             :no_tickets

    assert Listener.site_tickets(:tickets, nil, %{site_id: "site-a"}) == :no_tickets

    assert Listener.site_tickets(:no_tickets, {:listen, "site-a"}, %{site_id: "site-a"}) ==
             :no_tickets
  end

  # `asks_client_certificate?/1` decides ahead of the handshake whether a
  # site gets a tracker; `client_certificate_options/1` decides at the
  # continue whether it may resume. They must give one answer for every
  # site: a site the first lets through and the second holds back would
  # only waste a tracker, the other way round would be a site that asks
  # for a certificate nowhere and still never resumes.
  @tag capture_log: true
  test "Listener.asks_client_certificate?/1 agrees with client_certificate_options/1" do
    for mode <- [:none, :optional, :required, nil],
        cas <- [[], ["a CA certificate"], nil],
        sign_in <- [:open, :required],
        methods <- [[], [:client_certificate], [:token]] do
      entry =
        %{hostname: "site.test", sign_in: sign_in, sign_in_methods: methods}
        |> then(&if mode, do: Map.put(&1, :client_certificate, mode), else: &1)
        |> then(&if cas, do: Map.put(&1, :client_cas, cas), else: &1)

      asked = Listener.client_certificate_options(entry) != {:ok, []}

      assert Listener.asks_client_certificate?(entry) == asked,
             "the two disagree on #{inspect(entry)}"
    end
  end

  test "Listener.session_reuse_options/2 lets only a site without client certificates reuse" do
    both = [versions: [:"tlsv1.3", :"tlsv1.2"]]
    assert Listener.session_reuse_options(true, both) == [reuse_sessions: true]
    assert Listener.session_reuse_options(false, both) == []
    # OTP refuses the option when TLS 1.2 is not among the versions.
    assert Listener.session_reuse_options(true, versions: [:"tlsv1.3"]) == []
    # A policy that names no versions leaves OTP's own, TLS 1.2 among them.
    assert Listener.session_reuse_options(true, []) == [reuse_sessions: true]
    assert Listener.session_reuse_options(false, []) == []
  end

  test "continue_options/2 switches tickets off unless both sides allow them" do
    assert SessionTickets.continue_options(:tickets, true) == []
    assert SessionTickets.continue_options(:tickets, false) == [session_tickets: :disabled]
    assert SessionTickets.continue_options(:no_tickets, true) == [session_tickets: :disabled]
    assert SessionTickets.continue_options(:no_tickets, false) == [session_tickets: :disabled]
  end
end
