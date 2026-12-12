defmodule Alternera.Bench.H2LargeBodyCostBenchTest do
  @moduledoc """
  A targeted measurement, not a test: what one large body costs the proxy's
  own processes on the HTTP/2 path (`H2HolderCodec` and `H2ConnectionHolder`)
  against the HTTP/1.1 path (`H1PoolForwarder` and its pool worker), with the
  same Bandit upstream and one client connection.

  Excluded by default (`:bench`). Run it alone, on a quiet machine:

      ELIXIR_ERL_OPTIONS="+sbwt none +sbwtdcpu none +sbwtdio none" \\
        mix test "test/bench/h2_large_body_cost_bench_test.exs" --include bench

  `BENCH_MB` (default 32) sets the body size, `BENCH_RUNS` (default 3) the
  repetitions, `BENCH_EPROF=1` adds an eprof run of the proxy's processes,
  `BENCH_TLS=1` puts TLS on the client side of the proxy.

  For every run it prints, per proxy process: scheduled-in time (from a
  `running` trace, which on an idle machine is that process's CPU time),
  reductions, and the messages it received by kind.
  """
  # async: false — measures scheduler time; anything running beside it is noise.
  use ExUnit.Case, async: false

  @moduletag :bench
  @moduletag timeout: 600_000

  alias Alternera.H2TestClient

  alias Alternera.Proxy.Streaming.{
    H1PoolForwarder,
    H2FrameRouter,
    H2HolderCodec,
    H2HolderRegistry,
    H2HpackCodecPair
  }

  @frame 16_384

  defmodule Upstream do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    def call(%{method: "GET", path_info: ["payload", mb]} = conn, _opts) do
      chunk = :binary.copy(<<"x">>, 65_536)
      total = String.to_integer(mb) * 1024 * 1024

      conn =
        conn
        |> put_resp_header("content-length", Integer.to_string(total))
        |> send_chunked(200)

      send_chunks(conn, chunk, total)
    end

    def call(%{method: "POST"} = conn, _opts) do
      {conn, n} = read_all(conn, 0)
      send_resp(conn, 200, Integer.to_string(n))
    end

    defp send_chunks(conn, _chunk, 0), do: conn

    defp send_chunks(conn, chunk, left) do
      n = min(left, byte_size(chunk))
      {:ok, conn} = chunk(conn, binary_part(chunk, 0, n))
      send_chunks(conn, chunk, left - n)
    end

    defp read_all(conn, n) do
      case read_body(conn, length: 1_048_576, read_length: 1_048_576) do
        {:ok, body, conn} -> {conn, n + byte_size(body)}
        {:more, body, conn} -> read_all(conn, n + byte_size(body))
      end
    end
  end

  setup do
    Alternera.TestHelpers.checkout_proxy_repos!()

    on_exit(fn ->
      H2HolderRegistry
      |> Registry.select([{{:_, :"$1", :_}, [], [:"$1"]}])
      |> Enum.each(&Process.exit(&1, :kill))
    end)

    :ok
  end

  test "large body cost: HTTP/2 path against HTTP/1.1 path" do
    mb = String.to_integer(System.get_env("BENCH_MB", "32"))
    runs = String.to_integer(System.get_env("BENCH_RUNS", "3"))
    port = H2TestClient.start_bandit(Upstream)
    authority = "127.0.0.1:#{port}"

    # Variants take turns run by run, so drift in what else the machine is
    # doing lands on all of them alike.
    variants = [:h1, :h2_base, :h2_paced, :h2_batched]

    results =
      for dir <- [:download, :upload] do
        for v <- variants, do: run_variant(v, dir, authority, 1, false)

        rounds =
          for _ <- 1..runs do
            for v <- variants, do: {v, run_variant(v, dir, authority, mb, true)}
          end

        for v <- variants do
          measured = Enum.map(rounds, &Keyword.fetch!(&1, v))
          report(v, dir, mb, measured)
          {{v, dir}, measured}
        end
      end
      |> List.flatten()

    summary(results, mb)
  end

  ## ── one run ────────────────────────────────────────────────────────────

  # `:h2_base` is the path as it was: WINDOW_UPDATEs past half the RFC
  # default and one event, write and ack per DATA frame. `:h2_paced` spreads
  # the WINDOW_UPDATEs; `:h2_batched` also batches response DATA.
  defp run_variant(variant, dir, authority, mb, measure?) do
    {proto, paced?, batched?} =
      case variant do
        :h1 -> {:h1, true, true}
        :h2_base -> {:h2, false, false}
        :h2_paced -> {:h2, true, false}
        :h2_batched -> {:h2, true, true}
      end

    Application.put_env(:alternera, :h2_paced_connection_credit, paced?)
    Application.put_env(:alternera, :h2_read_batching, batched?)

    try do
      run_once(proto, dir, authority, mb, measure?)
    after
      Application.delete_env(:alternera, :h2_paced_connection_credit)
      Application.delete_env(:alternera, :h2_read_batching)
    end
  end

  defp run_once(proto, dir, authority, mb, measure?) do
    # A well-formed id of a tenant that does not exist: a string that is not
    # a UUID fails a settings read on every request, and building that error
    # (500 `inspect` calls) was a quarter of an eight-request run.
    tenant = Ecto.UUID.generate()
    client = connect(proto, tenant)
    # A first small exchange on the connection, so the measured one starts
    # with the upstream connection dialled and every module loaded.
    client = exchange(proto, client, :download, authority, 1, 1)

    proxy_pids = proxy_pids(proto, client)
    probe = start_probe(probe_kind(measure?), proxy_pids)
    before = snapshot(proxy_pids)

    t0 = System.monotonic_time(:microsecond)
    client = exchange(proto, client, dir, authority, mb, 3)
    wall_us = System.monotonic_time(:microsecond) - t0

    after_ = snapshot(proxy_pids)
    traced = stop_probe(probe, proto, dir)
    close(proto, client)
    stop_upstream_side(proto)

    %{
      wall_us: wall_us,
      procs:
        for {label, pid} <- proxy_pids do
          t = Map.get(traced, pid, %{run_us: 0, msgs: %{}, scheduled: 0})

          %{
            label: label,
            reductions: after_[pid] - before[pid],
            run_us: t.run_us,
            scheduled: t.scheduled,
            msgs: t.msgs
          }
        end
    }
  end

  # One tracer per process: eprof's, the `inspect` client trace, or the
  # scheduled-in and message trace the figures come from.
  defp probe_kind(false), do: :none

  defp probe_kind(true) do
    cond do
      System.get_env("BENCH_EPROF") == "1" -> :eprof
      System.get_env("BENCH_INSPECT") == "1" -> :inspect
      true -> :running
    end
  end

  defp start_probe(:none, _proxy_pids), do: :none
  defp start_probe(:running, proxy_pids), do: {:running, start_tracer(proxy_pids)}
  defp start_probe(:inspect, proxy_pids), do: {:inspect, trace_inspect(proxy_pids)}

  defp start_probe(:eprof, proxy_pids) do
    :eprof.start()
    :profiling = :eprof.start_profiling(Enum.map(proxy_pids, &elem(&1, 1)))
    :eprof
  end

  defp stop_probe(:none, _proto, _dir), do: %{}
  defp stop_probe({:running, tracer}, _proto, _dir), do: stop_tracer(tracer)

  defp stop_probe({:inspect, tracer}, proto, dir) do
    report_inspect(tracer, proto, dir)
    %{}
  end

  defp stop_probe(:eprof, proto, dir) do
    :eprof.stop_profiling()
    IO.puts("\n── eprof #{proto} #{dir} ──")
    :eprof.analyze(:total, sort: :time, filter: [time: 250.0])
    :eprof.stop()
    %{}
  end

  # Each run gets its own tenant, so its holders and pools would pile up.
  defp stop_upstream_side(:h2) do
    H2HolderRegistry
    |> Registry.select([{{:_, :"$1", :_}, [], [:"$1"]}])
    |> Enum.each(&Process.exit(&1, :kill))
  end

  defp stop_upstream_side(:h1), do: :ok

  defp snapshot(pids) do
    Map.new(pids, fn {_label, pid} ->
      case Process.info(pid, :reductions) do
        {:reductions, r} -> {pid, r}
        nil -> {pid, 0}
      end
    end)
  end

  ## ── clients ────────────────────────────────────────────────────────────

  defp connect(:h2, tenant) do
    if System.get_env("BENCH_TLS") == "1" do
      connect_h2_tls(tenant)
    else
      conn = H2TestClient.connect(tenant, recv_timeout_ms: 60_000)
      Map.put(conn, :transport, :gen_tcp)
    end
  end

  defp connect(:h1, tenant) do
    {client, server} = socket_pair()
    test_pid = self()

    forwarder =
      Alternera.TestHelpers.spawn_link_in_tree(fn ->
        receive do
          :start -> :ok
        end

        result =
          H1PoolForwarder.handle_connection(server,
            tenant_id: tenant,
            upstream_scheme: :http,
            auth_info: %{record_exchange: false}
          )

        send(test_pid, {:forwarder_done, result})
      end)

    :ok = controlling(server, forwarder)
    send(forwarder, :start)

    %{
      sock: client,
      server: server,
      forwarder: forwarder,
      transport: transport_of(client),
      tenant: tenant
    }
  end

  defp connect_h2_tls(tenant) do
    {client, server} = socket_pair()
    test_pid = self()

    codec =
      Alternera.TestHelpers.spawn_link_in_tree(fn ->
        receive do
          :start -> :ok
        end

        send(
          test_pid,
          {:codec_done,
           H2HolderCodec.handle_connection(server,
             tenant_id: tenant,
             client_ip: "127.0.0.1",
             upstream_scheme: :http,
             idle_timeout_ms: 10_000,
             auth_info: %{record_exchange: false}
           )}
        )
      end)

    :ok = controlling(server, codec)
    send(codec, :start)

    conn = %{
      sock: client,
      server: server,
      codec: codec,
      transport: :ssl,
      router: H2FrameRouter.new(),
      pending: [],
      hpack: H2HpackCodecPair.new(4096, 4096),
      recv_timeout_ms: 60_000
    }

    {{:settings, false, _}, conn} = recv_frame(conn)
    {{:window_update, 0, _}, conn} = recv_frame(conn)
    :ok = :ssl.send(client, H2TestClient.encode_frame(0x4, 0, 0, <<>>))
    :ok = :ssl.send(client, H2TestClient.encode_frame(0x4, 0x1, 0, <<>>))
    {{:settings, true, _}, conn} = recv_frame(conn)
    conn
  end

  # A connected pair: TCP, or TLS over it with BENCH_TLS=1.
  defp socket_pair do
    {client, server} = H2TestClient.loopback_pair()

    if System.get_env("BENCH_TLS") == "1" do
      %{server_config: server_conf, client_config: client_conf} =
        :public_key.pkix_test_data(%{
          server_chain: %{root: [key: {:rsa, 2048, 65_537}], peer: [key: {:rsa, 2048, 65_537}]},
          client_chain: %{root: [key: {:rsa, 2048, 65_537}], peer: [key: {:rsa, 2048, 65_537}]}
        })

      parent = self()
      ref = make_ref()

      acceptor =
        spawn(fn ->
          receive do
            :go -> :ok
          end

          {:ok, tls} =
            :ssl.handshake(
              server,
              [{:active, false}, {:versions, [:"tlsv1.3"]} | server_conf],
              5_000
            )

          :ok = :ssl.controlling_process(tls, parent)
          send(parent, {ref, tls})
        end)

      :ok = :gen_tcp.controlling_process(server, acceptor)
      send(acceptor, :go)

      {:ok, tls_client} =
        :ssl.connect(
          client,
          [{:active, false}, {:verify, :verify_none}, {:versions, [:"tlsv1.3"]} | client_conf],
          5_000
        )

      tls_server =
        receive do
          {^ref, tls} -> tls
        after
          5_000 -> raise "tls accept timeout"
        end

      {tls_client, tls_server}
    else
      {client, server}
    end
  end

  defp transport_of(sock) when is_port(sock), do: :gen_tcp
  defp transport_of(_sock), do: :ssl

  defp controlling(sock, pid) when is_port(sock), do: :gen_tcp.controlling_process(sock, pid)
  defp controlling(sock, pid), do: :ssl.controlling_process(sock, pid)

  defp close(:h2, conn), do: conn.transport.close(conn.sock)
  defp close(:h1, conn), do: conn.transport.close(conn.sock)

  # The proxy's own processes for this connection.
  defp proxy_pids(:h2, conn) do
    holders = Registry.select(H2HolderRegistry, [{{:_, :"$1", :_}, [], [:"$1"]}])

    [{"codec", conn.codec}] ++
      Enum.with_index(holders, fn pid, i -> {"holder#{i}", pid} end) ++ tls_pids(conn)
  end

  defp proxy_pids(:h1, conn) do
    # The pool worker that holds the upstream socket: whichever process the
    # forwarder's upstream port is connected to is found by its links.
    workers =
      Process.list()
      |> Enum.filter(fn pid ->
        case Process.info(pid, :dictionary) do
          {:dictionary, dict} ->
            match?({Alternera.Proxy.Streaming.H1NimbleWorker, _, _}, dict[:"$initial_call"]) or
              match?({NimblePool, _, _}, dict[:"$initial_call"])

          _ ->
            false
        end
      end)

    [{"forwarder", conn.forwarder}] ++
      Enum.with_index(workers, fn pid, i -> {"pool#{i}", pid} end) ++ tls_pids(conn)
  end

  # The proxy side's TLS processes (the connection statem that decrypts and
  # the sender that encrypts): the pids the server end's socket names. The
  # client end's are the test's own cost and are left out.
  defp tls_pids(%{server: server}) when is_tuple(server) do
    server
    |> pids_in()
    |> Enum.uniq()
    |> Enum.with_index(fn pid, i -> {"tls#{i}", pid} end)
  end

  defp tls_pids(_conn), do: []

  defp pids_in(term) when is_pid(term), do: [term]
  defp pids_in(term) when is_tuple(term), do: term |> Tuple.to_list() |> Enum.flat_map(&pids_in/1)
  defp pids_in(term) when is_list(term), do: Enum.flat_map(term, &pids_in/1)
  defp pids_in(_term), do: []

  # The measured HTTP/2 exchange is `BENCH_STREAMS` streams at once on the
  # one connection (default 1), the body split evenly between them, so the
  # bytes moved are the same whatever the count. The warm-up exchange passes
  # `streams: 1`.
  defp streams, do: String.to_integer(System.get_env("BENCH_STREAMS", "1"))

  defp exchange(:h2, conn, dir, authority, mb, sid) when sid == 1 or mb < 8,
    do: exchange_streams(conn, dir, authority, mb, [sid])

  defp exchange(:h2, conn, dir, authority, mb, sid) do
    n = streams()
    exchange_streams(conn, dir, authority, div(mb, n), for(i <- 0..(n - 1), do: sid + 2 * i))
  end

  # The HTTP/1.1 side makes the same number of requests for the same bytes,
  # one after the other on its connection: what a request costs apart from
  # its body is then in both figures alike.
  defp exchange(:h1, conn, dir, authority, mb, sid) when sid != 1 and mb >= 8 do
    n = streams()
    Enum.reduce(1..n, conn, fn _, conn -> exchange(:h1, conn, dir, authority, div(mb, n), 1) end)
  end

  defp exchange(:h1, conn, :download, authority, mb, _sid) do
    :ok =
      conn.transport.send(conn.sock, "GET /payload/#{mb} HTTP/1.1\r\nHost: #{authority}\r\n\r\n")

    read_h1_response(conn)
  end

  defp exchange(:h1, conn, :upload, authority, mb, _sid) do
    total = mb * 1024 * 1024

    :ok =
      conn.transport.send(
        conn.sock,
        "POST /upload HTTP/1.1\r\nHost: #{authority}\r\nContent-Length: #{total}\r\n\r\n"
      )

    chunk = :binary.copy(<<"y">>, 65_536)
    for _ <- 1..div(total, 65_536), do: :ok = conn.transport.send(conn.sock, chunk)
    read_h1_response(conn)
  end

  defp exchange_streams(conn, :download, authority, mb, sids) do
    grant = mb * 1024 * 1024
    total = grant * length(sids)

    # The whole body's worth of window at once, as a client with a large
    # receive window gives it.
    :ok =
      conn.transport.send(conn.sock, H2TestClient.encode_frame(0x8, 0, 0, <<0::1, total::31>>))

    conn =
      Enum.reduce(sids, conn, fn sid, conn ->
        conn =
          send_h2_headers(conn, sid, H2TestClient.get_headers(authority, "/payload/#{mb}"), true)

        :ok =
          conn.transport.send(
            conn.sock,
            H2TestClient.encode_frame(0x8, 0, sid, <<0::1, grant::31>>)
          )

        conn
      end)

    {conn, n} = read_h2_responses(conn, MapSet.new(sids), 0)
    ^n = total
    conn
  end

  defp exchange_streams(conn, :upload, authority, mb, sids) do
    size = mb * 1024 * 1024

    headers =
      H2TestClient.post_headers(authority, "/upload") ++
        [{"content-length", Integer.to_string(size)}]

    conn = Enum.reduce(sids, conn, &send_h2_headers(&2, &1, headers, false))
    window = 4_194_304
    left = Map.new(sids, &{&1, %{left: size, window: window}})
    {conn, early} = upload_streams(conn, left, window, [])
    # Answers that came while other streams were still uploading.
    conn = %{conn | pending: early ++ conn.pending}
    {conn, _n} = read_h2_responses(conn, MapSet.new(sids), 0)
    conn
  end

  # One frame for each stream in turn, as far as the windows allow; when
  # nothing can be sent, the next frame from the proxy is read for credit.
  defp upload_streams(conn, streams, conn_window, early) do
    if Enum.all?(streams, fn {_sid, s} -> s.left == 0 end) do
      {conn, Enum.reverse(early)}
    else
      {streams, conn_window, sent?} =
        Enum.reduce(streams, {streams, conn_window, false}, fn {sid, s}, {acc, cw, sent?} ->
          size = Enum.min([@frame, s.left, s.window, cw])

          if size > 0 do
            flags = if size == s.left, do: 0x1, else: 0x0

            :ok =
              conn.transport.send(
                conn.sock,
                H2TestClient.encode_frame(0x0, flags, sid, :binary.copy(<<"y">>, size))
              )

            {Map.put(acc, sid, %{left: s.left - size, window: s.window - size}), cw - size, true}
          else
            {acc, cw, sent?}
          end
        end)

      if sent? do
        upload_streams(conn, streams, conn_window, early)
      else
        case recv_frame(conn) do
          {{:window_update, 0, inc}, conn} ->
            upload_streams(conn, streams, conn_window + inc, early)

          {{:window_update, sid, inc}, conn} when is_map_key(streams, sid) ->
            streams = Map.update!(streams, sid, &%{&1 | window: &1.window + inc})
            upload_streams(conn, streams, conn_window, early)

          {other, conn} ->
            upload_streams(conn, streams, conn_window, [other | early])
        end
      end
    end
  end

  defp read_h2_responses(conn, open, n) do
    if MapSet.size(open) == 0 do
      {conn, n}
    else
      case recv_frame(conn) do
        {{:headers, sid, true, _, block}, conn} ->
          read_h2_responses(decode(conn, block), MapSet.delete(open, sid), n)

        {{:headers, _sid, false, _, block}, conn} ->
          read_h2_responses(decode(conn, block), open, n)

        {{:data, sid, true, payload, _}, conn} ->
          read_h2_responses(conn, MapSet.delete(open, sid), n + byte_size(payload))

        {{:data, _sid, false, payload, _}, conn} ->
          read_h2_responses(conn, open, n + byte_size(payload))

        {{:rst_stream, sid, code}, _conn} ->
          raise "stream #{sid} reset: #{code}"

        {_other, conn} ->
          read_h2_responses(conn, open, n)
      end
    end
  end

  defp send_h2_headers(conn, sid, headers, end_stream?) do
    {:ok, block, hpack} = H2HpackCodecPair.encode(conn.hpack, headers)
    flags = if end_stream?, do: 0x5, else: 0x4
    :ok = conn.transport.send(conn.sock, H2TestClient.encode_frame(0x1, flags, sid, block))
    %{conn | hpack: hpack}
  end

  defp decode(conn, block) do
    {:ok, _decoded, hpack} = H2HpackCodecPair.decode(conn.hpack, block)
    %{conn | hpack: hpack}
  end

  defp recv_frame(%{pending: [frame | rest]} = conn), do: {frame, %{conn | pending: rest}}

  defp recv_frame(%{pending: []} = conn) do
    {:ok, bytes} = conn.transport.recv(conn.sock, 0, 60_000)

    case H2FrameRouter.feed(conn.router, bytes) do
      {:ok, [f | rest], router} -> {f, %{conn | router: router, pending: rest}}
      {:ok, [], router} -> recv_frame(%{conn | router: router})
    end
  end

  defp read_h1_response(conn) do
    {head, rest} = read_h1_head(conn, <<>>)
    [_, len] = Regex.run(~r/content-length: (\d+)/i, head)
    read_h1_body(conn, String.to_integer(len) - byte_size(rest))
    conn
  end

  defp read_h1_head(conn, acc) do
    case :binary.split(acc, "\r\n\r\n") do
      [head, rest] ->
        {head, rest}

      _ ->
        {:ok, bytes} = conn.transport.recv(conn.sock, 0, 60_000)
        read_h1_head(conn, acc <> bytes)
    end
  end

  defp read_h1_body(_conn, 0), do: :ok

  defp read_h1_body(conn, left) when left > 0 do
    {:ok, bytes} = conn.transport.recv(conn.sock, 0, 60_000)
    read_h1_body(conn, left - byte_size(bytes))
  end

  ## ── who calls inspect (BENCH_INSPECT=1, use with BENCH_RUNS=1) ─────────

  defp trace_inspect(proxy_pids) do
    parent = self()

    tracer =
      spawn(fn ->
        send(parent, :inspect_tracer_ready)
        inspect_loop(%{})
      end)

    receive do
      :inspect_tracer_ready -> :ok
    end

    :erlang.trace_pattern(
      {Kernel, :inspect, 2},
      [{:_, [], [{:message, {:current_stacktrace}}]}],
      [
        :local
      ]
    )

    for {_label, pid} <- proxy_pids, Process.alive?(pid) do
      :erlang.trace(pid, true, [:call, {:tracer, tracer}])
    end

    {tracer, proxy_pids}
  end

  defp report_inspect({tracer, proxy_pids}, proto, dir) do
    for {_label, pid} <- proxy_pids, Process.alive?(pid), do: :erlang.trace(pid, false, [:call])
    :erlang.trace_pattern({Kernel, :inspect, 2}, false, [:local])
    ref = make_ref()
    send(tracer, {:report, self(), ref})

    receive do
      {^ref, counts} ->
        IO.puts("\n── inspect clients, #{proto} #{dir} ──")

        for {where, n} <- Enum.sort_by(counts, &(-elem(&1, 1))) do
          IO.puts("  #{n} × #{where}")
        end
    after
      10_000 -> :ok
    end
  end

  defp inspect_loop(counts) do
    receive do
      {:trace, _pid, :call, _mfa, stack} when is_list(stack) ->
        where =
          stack
          |> Enum.reject(fn {m, _f, _a, _loc} -> m in [Kernel, Inspect, Inspect.Algebra] end)
          |> Enum.take(2)
          |> Enum.map_join(" <- ", fn {m, f, a, loc} ->
            "#{inspect(m)}.#{f}/#{a}:#{Keyword.get(loc, :line)}"
          end)

        inspect_loop(Map.update(counts, where, 1, &(&1 + 1)))

      {:report, to, ref} ->
        send(to, {ref, counts})

      _other ->
        inspect_loop(counts)
    end
  end

  ## ── tracer: scheduled-in time and received messages per process ────────

  defp start_tracer(proxy_pids) do
    parent = self()
    pids = Enum.map(proxy_pids, &elem(&1, 1))

    tracer =
      spawn(fn ->
        send(parent, :tracer_ready)
        tracer_loop(%{}, %{})
      end)

    receive do
      :tracer_ready -> :ok
    end

    for pid <- pids, Process.alive?(pid) do
      :erlang.trace(pid, true, [:running, :receive, :monotonic_timestamp, {:tracer, tracer}])
    end

    {tracer, pids}
  end

  defp stop_tracer({tracer, pids}) do
    for pid <- pids, Process.alive?(pid), do: :erlang.trace(pid, false, [:running, :receive])
    ref = make_ref()
    # Behind every trace message already queued for the tracer.
    :erlang.trace_delivered(:all)

    receive do
      {:trace_delivered, :all, _} -> :ok
    end

    send(tracer, {:report, self(), ref})

    receive do
      {^ref, report} -> report
    after
      30_000 -> raise "tracer did not report"
    end
  end

  defp tracer_loop(acc, since) do
    receive do
      {:trace_ts, pid, :in, _mfa, ts} ->
        tracer_loop(acc, Map.put(since, pid, ts))

      {:trace_ts, pid, :out, _mfa, ts} ->
        case Map.pop(since, pid) do
          {nil, since} ->
            tracer_loop(acc, since)

          {t_in, since} ->
            us = :erlang.convert_time_unit(ts - t_in, :native, :microsecond)

            acc =
              Map.update(acc, pid, %{run_us: us, msgs: %{}, scheduled: 1}, fn e ->
                %{e | run_us: e.run_us + us, scheduled: e.scheduled + 1}
              end)

            tracer_loop(acc, since)
        end

      {:trace_ts, pid, :receive, msg, _ts} ->
        kind = msg_kind(msg)

        acc =
          Map.update(acc, pid, %{run_us: 0, msgs: %{kind => 1}, scheduled: 0}, fn e ->
            %{e | msgs: Map.update(e.msgs, kind, 1, &(&1 + 1))}
          end)

        tracer_loop(acc, since)

      {:report, to, ref} ->
        send(to, {ref, acc})

      _other ->
        tracer_loop(acc, since)
    end
  end

  defp msg_kind({:"$gen_cast", m}) when is_tuple(m), do: "cast #{elem(m, 0)}"
  defp msg_kind({:"$gen_call", _from, m}) when is_tuple(m), do: "call #{elem(m, 0)}"
  defp msg_kind({:"$gen_call", _from, m}), do: "call #{inspect(m)}"
  defp msg_kind({:h2_stream, _ref, e}) when is_tuple(e), do: "h2_stream #{elem(e, 0)}"
  defp msg_kind({:h2_stream, _ref, e}), do: "h2_stream #{inspect(e)}"
  defp msg_kind({tag, _sock, _data}) when tag in [:tcp, :ssl], do: "socket data"
  defp msg_kind({ref, _reply}) when is_reference(ref), do: "call reply"
  defp msg_kind({[:alias | ref], _reply}) when is_reference(ref), do: "call reply"
  defp msg_kind({:inet_reply, _, _}), do: "inet_reply"
  defp msg_kind(m) when is_tuple(m) and is_atom(elem(m, 0)), do: "#{elem(m, 0)}"
  defp msg_kind(m) when is_atom(m), do: "#{m}"
  defp msg_kind(_), do: "other"

  ## ── reporting ──────────────────────────────────────────────────────────

  defp report(proto, dir, mb, measured) do
    IO.puts("\n══ #{proto} #{dir} #{mb} MiB ══")

    for {run, i} <- Enum.with_index(measured, 1) do
      IO.puts("  run #{i}: wall #{div(run.wall_us, 1000)} ms")

      for p <- run.procs do
        msgs =
          p.msgs
          |> Enum.sort_by(&(-elem(&1, 1)))
          |> Enum.map_join(", ", fn {k, n} -> "#{k}=#{n}" end)

        IO.puts(
          "    #{String.pad_trailing(p.label, 10)} cpu #{pad(div(p.run_us, 1000))} ms  " <>
            "reductions #{pad(p.reductions)}  scheduled #{pad(p.scheduled)}  msgs: #{msgs}"
        )
      end
    end
  end

  defp summary(results, mb) do
    IO.puts("\n══ summary: median proxy-process CPU ms per #{mb} MiB (and per MiB) ══")

    for {{proto, dir}, measured} <- results do
      totals =
        measured
        |> Enum.map(fn r -> r.procs |> Enum.map(& &1.run_us) |> Enum.sum() end)
        |> Enum.sort()

      reds =
        measured
        |> Enum.map(fn r -> r.procs |> Enum.map(& &1.reductions) |> Enum.sum() end)
        |> Enum.sort()

      walls = measured |> Enum.map(& &1.wall_us) |> Enum.sort()
      med = Enum.at(totals, div(length(totals), 2))

      IO.puts(
        "  #{String.pad_trailing(to_string(proto), 10)} #{String.pad_trailing(to_string(dir), 8)} cpu #{pad(div(med, 1000))} ms " <>
          "(#{Float.round(med / 1000 / mb, 2)} ms/MiB)  reductions #{pad(Enum.at(reds, div(length(reds), 2)))}  " <>
          "wall #{pad(div(Enum.at(walls, div(length(walls), 2)), 1000))} ms"
      )
    end
  end

  defp pad(n), do: n |> Integer.to_string() |> String.pad_leading(9)
end
