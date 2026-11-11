defmodule AlterneraProxy.Proxy.Streaming.H2ResponseCacheStreamingTest do
  @moduledoc """
  The response cache at the HTTP/2 door with streamed bodies (spec 062
  S4, FR-036–FR-039b): the body goes to the client as it arrives and the
  cache keeps a copy beside it; a hit sends the copy paced by the
  client's window, with its trailers. The copy is dropped past the body
  limit, on a client `RST_STREAM`, an upstream reset and an upstream that
  goes away; two streams of one connection asking for one key share one
  upstream call (the second waits for the entry, FR-039b).

  Async, with `@moduletag :use_traffic_repo`: `H2TestClient` starts the
  codec with the test's `$callers` and its settings-cache entries.
  """
  use AlterneraProxy.DataCase, async: true

  @moduletag :use_traffic_repo

  import AlterneraProxy.H2TestClient
  import AlterneraProxy.TestHelpers, only: [create_tenant: 0]

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Store
  alias AlterneraProxy.Pipelines.Store.ResponseFill
  alias AlterneraProxy.Proxy.Streaming.H2FrameRouter
  alias AlterneraProxy.Proxy.Streaming.H2HpackCodecPair

  @store "pages"

  setup do
    tenant = create_tenant()
    on_exit(fn -> File.rm_rf(ResponseFill.cache_dir(tenant.id)) end)
    %{tenant: tenant}
  end

  defp pipeline!(tenant, cache_extra \\ %{}, sections \\ %{}) do
    cache =
      Map.update!(
        %{
          "type" => "around",
          "plugin" => "response_cache",
          "settings" => %{"store" => @store, "limits" => %{"spill_threshold_bytes" => 1024}},
          "id" => "rc",
          "steps" => [%{"id" => "up", "type" => "upstream"}]
        },
        "settings",
        &Map.merge(&1, cache_extra)
      )

    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "response cache",
          host_pattern: "127.0.0.1",
          enabled: true,
          implementation: [cache]
        },
        sections
      ),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)

    Pipelines.Engine.clear_cache(tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)
  end

  # An HTTP/2 upstream answering each request with `frames` (or what the
  # function makes of the request), telling the test of each call.
  defp upstream(frames) do
    parent = self()

    start_raw_upstream(fn request ->
      send(parent, {:upstream_called, request})
      if is_function(frames, 0), do: frames.(), else: frames
    end)
  end

  defp head(extra \\ []), do: [{":status", "200"}, {"content-type", "text/plain"} | extra]

  defp request(authority), do: get_headers(authority, "/big")

  defp fetch(tenant, authority, window \\ 16 * 1024 * 1024) do
    conn = send_request(connect(tenant.id), 1, request(authority))
    conn = open_receive_windows(conn, 1, window)
    read_with_trailers(conn, 1)
  end

  # The head, the body and the trailers (nil without) of `sid`.
  defp read_with_trailers(conn, sid) do
    {{:headers, ^sid, end_stream?, true, block}, conn} = recv_content_frame(conn)
    {:ok, head, hpack} = H2HpackCodecPair.decode(conn.hpack, block)
    conn = %{conn | hpack: hpack}
    if end_stream?, do: {conn, head, "", nil}, else: read_rest(conn, sid, head, [])
  end

  defp read_rest(conn, sid, head, acc) do
    case recv_content_frame(conn) do
      {{:data, ^sid, true, payload, _}, conn} ->
        {conn, head, IO.iodata_to_binary([acc, payload]), nil}

      {{:data, ^sid, false, payload, _}, conn} ->
        read_rest(conn, sid, head, [acc, payload])

      {{:headers, ^sid, true, true, block}, conn} ->
        {:ok, trailers, hpack} = H2HpackCodecPair.decode(conn.hpack, block)
        {%{conn | hpack: hpack}, head, IO.iodata_to_binary(acc), trailers}

      {_other, conn} ->
        read_rest(conn, sid, head, acc)
    end
  end

  # The bodies of `sids`, whichever order their frames arrive in. Header
  # blocks are decoded as they come: HPACK state follows arrival order.
  defp read_bodies(conn, sids, bodies \\ %{}) do
    if Enum.all?(sids, &match?({:done, _}, bodies[&1])) do
      Map.new(bodies, fn {sid, {:done, body}} -> {sid, body} end)
    else
      {conn, bodies} = read_body_frame(conn, bodies)
      read_bodies(conn, sids, bodies)
    end
  end

  defp read_body_frame(conn, bodies) do
    case recv_content_frame(conn) do
      {{:headers, sid, end_stream?, true, block}, conn} ->
        {:ok, _decoded, hpack} = H2HpackCodecPair.decode(conn.hpack, block)
        acc = body_so_far(bodies[sid])
        state = if end_stream?, do: {:done, acc}, else: acc
        {%{conn | hpack: hpack}, Map.put(bodies, sid, state)}

      {{:data, sid, end_stream?, payload, _}, conn} ->
        acc = body_so_far(bodies[sid]) <> payload
        {conn, Map.put(bodies, sid, if(end_stream?, do: {:done, acc}, else: acc))}

      {_other, conn} ->
        {conn, bodies}
    end
  end

  defp body_so_far(nil), do: ""
  defp body_so_far(acc) when is_binary(acc), do: acc

  defp header(headers, name), do: Enum.find_value(headers, fn {k, v} -> if k == name, do: v end)

  defp entries(tenant), do: Store.list_keys(tenant.id, {:named, @store}).keys

  # The entry, once the door has written it (it does so as the body ends,
  # which can trail the client's last byte on a loaded machine).
  defp stored_body(tenant, attempts \\ 40) do
    case entries(tenant) do
      [%{stored_key: key}] ->
        {:ok, %{value: value}} = Store.lookup(tenant.id, {:named, @store}, key)
        value["body"]

      [] when attempts > 0 ->
        Process.sleep(50)
        stored_body(tenant, attempts - 1)
    end
  end

  defp settle, do: Process.sleep(100)

  defp pieces(body, size) do
    for <<piece::binary-size(^size) <- body>>, do: {:data, piece, false}
  end

  # A function, not an attribute: a large literal makes the compile crawl.
  defp big, do: :binary.copy("0123456789abcdef", 16_384)

  test "a streamed miss is kept in a file; the hit is identical", %{tenant: t} do
    pipeline!(t)

    authority =
      upstream([{:headers, head(), false} | pieces(big(), 16_384)] ++ [{:data, "", true}])

    {_conn, _head, body, _trailers} = fetch(t, authority)
    assert body == big()
    assert_receive {:upstream_called, _request}
    settle()
    assert {:file, _path, size} = stored_body(t)
    assert size == byte_size(big())

    {_conn, head, body, _trailers} = fetch(t, authority)
    assert body == big()
    assert header(head, "age")
    assert header(head, "content-length") == Integer.to_string(byte_size(big()))
    refute_received {:upstream_called, _request}
  end

  test "a hit keeps to the client's window", %{tenant: t} do
    pipeline!(t)

    authority =
      upstream([{:headers, head(), false} | pieces(big(), 16_384)] ++ [{:data, "", true}])

    {_conn, _head, body, _trailers} = fetch(t, authority)
    assert body == big()
    settle()

    # The default 65,535-byte window: that much arrives, then nothing until
    # the client opens it.
    conn = send_request(connect(t.id), 1, request(authority))
    {{:headers, 1, false, true, _block}, conn} = recv_content_frame(conn)
    {got, conn} = take_data(conn, 1, 0)
    assert got == 65_535

    conn = open_receive_windows(conn, 1, 16 * 1024 * 1024)
    {rest, _conn} = drain_body(conn, 1)
    assert got + byte_size(rest) == byte_size(big())
  end

  # DATA until none comes for a while: the bytes received.
  defp take_data(conn, sid, got) do
    case :gen_tcp.recv(conn.sock, 0, 300) do
      {:ok, bytes} ->
        {:ok, frames, router} = H2FrameRouter.feed(conn.router, bytes)

        conn = %{conn | router: router}

        got =
          Enum.reduce(frames, got, fn
            {:data, ^sid, _end?, payload, _}, acc -> acc + byte_size(payload)
            _frame, acc -> acc
          end)

        take_data(conn, sid, got)

      {:error, :timeout} ->
        {got, conn}
    end
  end

  test "trailers are kept and sent after the hit's body", %{tenant: t} do
    pipeline!(t)

    authority =
      upstream([
        {:headers, head(), false},
        {:data, "hello world", false},
        {:headers, [{"x-checksum", "abc"}], true}
      ])

    {_conn, _head, "hello world", trailers} = fetch(t, authority)
    assert header(trailers, "x-checksum") == "abc"
    settle()

    {_conn, _head, body, trailers} = fetch(t, authority)
    assert body == "hello world"
    assert header(trailers, "x-checksum") == "abc"
  end

  test "over max_body_bytes the client gets the whole body, nothing is kept", %{tenant: t} do
    pipeline!(t, %{"limits" => %{"spill_threshold_bytes" => 1024, "max_body_bytes" => 50_000}})

    authority =
      upstream([{:headers, head(), false} | pieces(big(), 16_384)] ++ [{:data, "", true}])

    {_conn, _head, body, _trailers} = fetch(t, authority)
    assert body == big()
    settle()
    assert entries(t) == []
  end

  test "a client RST_STREAM mid-body leaves nothing stored", %{tenant: t} do
    pipeline!(t)
    # The upstream sends a piece and stalls: the body never ends.
    authority = upstream([{:headers, head(), false}, {:data, "first piece", false}])

    conn = send_request(connect(t.id), 1, request(authority))
    {{:headers, 1, false, true, _block}, conn} = recv_content_frame(conn)
    {{:data, 1, false, "first piece", _}, conn} = recv_content_frame(conn)
    :ok = :gen_tcp.send(conn.sock, encode_frame(0x3, 0, 1, <<8::32>>))
    settle()
    assert entries(t) == []
  end

  test "an upstream reset or one that goes away leaves nothing stored", %{tenant: t} do
    pipeline!(t)
    reset = upstream([{:headers, head(), false}, {:data, "part", false}, {:rst_stream, 2}])
    conn = send_request(connect(t.id), 1, request(reset))
    {{:headers, 1, false, true, _block}, conn} = recv_content_frame(conn)
    _ = recv_until_reset(conn)
    settle()
    assert entries(t) == []

    gone = upstream([{:headers, head(), false}, {:data, "part", false}, :close])
    conn = send_request(connect(t.id), 1, request(gone))
    {{:headers, 1, false, true, _block}, conn} = recv_content_frame(conn)
    _ = recv_until_reset(conn)
    settle()
    assert entries(t) == []
  end

  defp recv_until_reset(conn) do
    case recv_content_frame(conn) do
      {{:rst_stream, 1, _code}, conn} -> conn
      {{:goaway, _, _, _}, conn} -> conn
      {_frame, conn} -> recv_until_reset(conn)
    end
  end

  # One connection process serves both streams: the second never waits on
  # the flight the first leads, it would block the stream that must end it
  # (`Store.Flight`). It goes upstream uncached; the first stream's copy
  # is kept.
  test "two streams on one connection: the second does not wait on the first",
       %{tenant: t} do
    pipeline!(t)
    parent = self()
    first? = :atomics.new(1, [])

    authority =
      upstream(fn ->
        if :atomics.compare_exchange(first?, 1, 0, 1) == :ok do
          send(parent, {:leading, self()})

          receive do
            :go -> :ok
          after
            5_000 -> :ok
          end
        end

        [{:headers, head(), false}, {:data, "shared", true}]
      end)

    conn = connect(t.id)
    conn = send_request(conn, 1, request(authority))
    assert_receive {:leading, up}, 2_000
    conn = send_request(conn, 3, request(authority))
    Process.sleep(100)
    send(up, :go)

    # Either stream may answer first (stream 3 not waiting on stream 1 is
    # the point), so the frames are read as they come.
    assert %{1 => "shared", 3 => "shared"} = read_bodies(conn, [1, 3])
    assert_received {:upstream_called, _request}
    assert_received {:upstream_called, _request}
    settle()
    assert stored_body(t) == "shared"
  end
end
