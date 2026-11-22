defmodule AlterneraProxy.Proxy.Streaming.H2BodySpoolTest do
  @moduledoc """
  Bodies a pipeline holds on the H2 codec past the exchange's spool
  threshold: written to the body storage directory while the steps run
  (`Proxy.BodySpool`), sent from the file, and gone once the stream is done.

  async: false — the body storage directory is the global `:storage_paths`
  config (`BodySpoolHelpers.spool_storage/0`).
  """

  use AlterneraProxy.DataCase, async: false

  @moduletag :use_traffic_repo

  import AlterneraProxy.BodySpoolHelpers
  import AlterneraProxy.H2TestClient
  import AlterneraProxy.PipelineExecutionHelpers, only: [await_body_outcome: 2]
  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]
  import AlterneraProxy.TestHelpers, only: [create_tenant: 0]

  alias AlterneraProxy.BodyStorage
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Proxy.Streaming.H2HpackCodecPair

  # Echoes what it got to the test; answers with the body an `x-answer`
  # header names (`{:repeat, text, times}`, `{:json, text, times}`,
  # `{:gzip, answer}`, `{:hex, bytes}` or a small binary), else "upstream".
  defmodule UpstreamPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, opts) do
      {:ok, body, conn} = Plug.Conn.read_body(conn, length: 20_000_000)

      send(
        Keyword.fetch!(opts, :parent),
        {:upstream_hit, %{headers: conn.req_headers, body: body}}
      )

      case Plug.Conn.get_req_header(conn, "x-answer") do
        [encoded] ->
          {headers, answer} = encoded |> Base.decode64!() |> :erlang.binary_to_term()

          conn =
            Enum.reduce(headers, conn, fn {k, v}, conn ->
              Plug.Conn.put_resp_header(conn, k, v)
            end)

          Plug.Conn.send_resp(conn, 200, generated(answer))

        [] ->
          Plug.Conn.send_resp(conn, 200, "upstream")
      end
    end

    defp generated({:repeat, text, times}), do: String.duplicate(text, times)

    defp generated({:json, text, times}),
      do: ~s({"data":") <> String.duplicate(text, times) <> ~s("})

    defp generated({:gzip, answer}), do: :zlib.gzip(generated(answer))
    defp generated({:hex, bytes}), do: hex(bytes)
    defp generated(body), do: body

    @doc "Hex text of `bytes` pseudo-random bytes, the same on every call: it does not compress well."
    def hex(bytes) do
      {random, _state} = :rand.bytes_s(bytes, :rand.seed_s(:exsss, 42))
      Base.encode16(random)
    end
  end

  setup do
    tenant = create_tenant()
    port = start_bandit({UpstreamPlug, parent: self()})
    Map.merge(spool_storage(), %{tenant: tenant, authority: "127.0.0.1:#{port}"})
  end

  defp update_settings(tenant, attrs) do
    tenant =
      tenant
      |> Ash.Changeset.for_update(:update, attrs, authorize?: false)
      |> Ash.update!(authorize?: false)

    AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    tenant
  end

  defp spooling_pipeline(tenant, side, transformations, over_limit \\ "refuse") do
    key = if side == :request, do: :request_transformations, else: :response_transformations

    %{
      tenant_id: tenant.id,
      name: "spool #{System.unique_integer([:positive])}",
      host_pattern: "127.0.0.1",
      enabled: true,
      priority: 10,
      continue: true,
      conditions: [%{"type" => "path", "pattern" => "/orders", "operator" => "equals"}],
      body_max_bytes: 1_048_576,
      over_limit: over_limit
    }
    |> Map.put(key, transformations)
    |> insert_pipeline()

    Pipelines.Engine.clear_cache(tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)

    update_settings(tenant, %{body_transformations_enabled: true, spool_threshold_bytes: 65_536})
  end

  defp body_op(action, attrs), do: Map.merge(%{"type" => "body", "action" => action}, attrs)
  # The no-op regex keeps the body held: an append alone would stream
  # (`Runner.plan_body/4`) and never spool.
  defp append,
    do: [
      body_op("append", %{"value" => "!"}),
      body_op("regex_replace", %{"pattern" => "(?!)", "replacement" => ""})
    ]

  defp unchanged, do: [body_op("json_remove", %{"field" => "missing"})]

  defp post(ctx, body, extra_headers \\ []) do
    conn = connect(ctx.tenant.id, auth_info: %{})
    headers = post_headers(ctx.authority, "/orders") ++ extra_headers
    conn = send_request_streamed(conn, 1, headers, body)
    {_conn, status, resp_body, _} = read_response(conn, 1)
    {status, resp_body}
  end

  defp get(ctx, answer_headers, answer) do
    encoded = {answer_headers, answer} |> :erlang.term_to_binary() |> Base.encode64()
    conn = connect(ctx.tenant.id, auth_info: %{})
    conn = send_request(conn, 1, get_headers(ctx.authority, "/orders") ++ [{"x-answer", encoded}])
    conn = open_receive_windows(conn, 1, 16 * 1024 * 1024)
    {_conn, status, body, headers} = read_response(conn, 1)
    {status, body, headers}
  end

  defp upstream_hit do
    assert_receive {:upstream_hit, hit}, 2_000
    hit
  end

  defp header(headers, name), do: Enum.find_value(headers, fn {k, v} -> if k == name, do: v end)

  describe "a request body over the threshold" do
    test "is spooled, rewritten, and the file is gone after", ctx do
      tenant = spooling_pipeline(ctx.tenant, :request, append())
      body = :binary.copy("x", 200_000)

      assert {"200", "upstream"} = post(%{ctx | tenant: tenant}, body)

      hit = upstream_hit()
      assert hit.body == body <> "!"
      assert header(hit.headers, "content-length") == "200001"
      assert_received {:spilled, %{path: spool_path, record_id: record_id}}
      assert record_id =~ "-held-request"
      assert BodyStorage.held_file?(spool_path), spool_path
      # The steps' body went on from the file the runner wrote it out to
      # (`Runner`'s `settle_body/3`), gone after as well.
      assert_received {:spilled, %{record_id: edited_id}}
      assert edited_id =~ "-held-request-edited-"
      assert_no_held_files(ctx.scratch)
    end

    test "a body the steps leave as it was is sent from the file byte for byte", ctx do
      tenant = spooling_pipeline(ctx.tenant, :request, unchanged())
      body = ~s({"data":") <> :binary.copy("y", 200_000) <> ~s("})

      assert {"200", "upstream"} = post(%{ctx | tenant: tenant}, body)
      assert upstream_hit().body == body
      assert_received {:spilled, _}
      assert_no_held_files(ctx.scratch)
    end

    test "a gzip body is decoded into a spool of its own", ctx do
      tenant = spooling_pipeline(ctx.tenant, :request, append())
      plain = :binary.copy("abcdefgh", 25_000)

      assert {"200", "upstream"} =
               post(%{ctx | tenant: tenant}, :zlib.gzip(plain), [{"content-encoding", "gzip"}])

      assert :zlib.gunzip(upstream_hit().body) == plain <> "!"
      assert_received {:spilled, %{path: spool_path, record_id: record_id}}
      assert record_id =~ "-held-request-decoded"
      assert BodyStorage.held_file?(spool_path), spool_path
      assert_no_held_files(ctx.scratch)
    end

    # A body that does not shrink much compresses into a spool of its own
    # (`BodySpool.open_encoded/1`), sent from its file and gone after.
    test "a gzip body compressed again past the threshold is sent from a file", ctx do
      tenant = spooling_pipeline(ctx.tenant, :request, append())
      plain = Base.encode16(:crypto.strong_rand_bytes(150_000))

      assert {"200", "upstream"} =
               post(%{ctx | tenant: tenant}, :zlib.gzip(plain), [{"content-encoding", "gzip"}])

      assert :zlib.gunzip(upstream_hit().body) == plain <> "!"
      assert_encoded_spill(:request)
      assert_no_held_files(ctx.scratch)
    end

    test "with Bypass, a spool that cannot write bypasses the steps and sends the bytes untouched",
         ctx do
      tenant = spooling_pipeline(ctx.tenant, :request, append(), "bypass")
      break_storage(ctx.scratch)
      body = :binary.copy("x", 200_000)

      assert {"200", "upstream"} = post(%{ctx | tenant: tenant}, body)
      got = upstream_hit().body
      assert byte_size(got) == byte_size(body)
      assert got == body

      assert {%{"status" => "skipped", "reason" => "spool failed"}, _summary, _} =
               await_body_outcome(tenant.id, :request)
    end
  end

  # A Configuration step's `spool_threshold_bytes` replaces the tenant's
  # for the requests its pipeline matches (`BodySpool.threshold/2`, read
  # from the exchange metadata's `directives`): here 64 KiB under the
  # tenant's 1 MiB.
  describe "a Configuration step's spool threshold" do
    test "spools a request body under the tenant's threshold", ctx do
      update_settings(ctx.tenant, %{body_transformations_enabled: true})

      insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "spool override #{System.unique_integer([:positive])}",
        host_pattern: "127.0.0.1",
        enabled: true,
        priority: 10,
        body_max_bytes: 1_048_576,
        conditions: [%{"type" => "path", "pattern" => "/orders", "operator" => "equals"}],
        steps: [
          %{
            "plugin" => "transform",
            "settings" => %{
              "direction" => "request",
              # The no-op regex keeps the body held (an append alone streams).
              "actions" => [
                %{"action" => "append", "value" => "!"},
                %{"action" => "regex_replace", "pattern" => "(?!)", "replacement" => ""}
              ]
            }
          },
          %{"plugin" => "configuration", "settings" => %{"spool_threshold_bytes" => 65_536}}
        ]
      })

      Pipelines.Engine.clear_cache(ctx.tenant.id)
      Pipelines.Evaluator.invalidate_host_pipelines_cache(ctx.tenant.id)

      Licensing.put_test_override(:features, %{configuration_plugin: true})
      on_exit(fn -> Licensing.delete_test_override(:features) end)

      body = :binary.copy("x", 200_000)
      assert {"200", "upstream"} = post(ctx, body)
      assert upstream_hit().body == body <> "!"
      assert_received {:spilled, %{path: spool_path, record_id: record_id}}
      assert record_id =~ "-held-request"
      assert BodyStorage.held_file?(spool_path), spool_path
      assert_no_held_files(ctx.scratch)
    end

    # A streamed body is not held, but the recording's copy of it as sent
    # spools under the same threshold.
    test "spools a streamed request body's recorded copy under the tenant's threshold", ctx do
      update_settings(ctx.tenant, %{body_transformations_enabled: true})

      insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "spool override #{System.unique_integer([:positive])}",
        host_pattern: "127.0.0.1",
        enabled: true,
        priority: 10,
        conditions: [%{"type" => "path", "pattern" => "/orders", "operator" => "equals"}],
        steps: [
          %{
            "plugin" => "transform",
            "settings" => %{
              "direction" => "request",
              "actions" => [%{"action" => "append", "value" => "!"}]
            }
          },
          %{"plugin" => "configuration", "settings" => %{"spool_threshold_bytes" => 65_536}}
        ]
      })

      Pipelines.Engine.clear_cache(ctx.tenant.id)
      Pipelines.Evaluator.invalidate_host_pipelines_cache(ctx.tenant.id)

      Licensing.put_test_override(:features, %{configuration_plugin: true})
      on_exit(fn -> Licensing.delete_test_override(:features) end)

      body = :binary.copy("x", 200_000)
      assert {"200", "upstream"} = post(ctx, body)
      assert upstream_hit().body == body <> "!"
      assert_received {:spilled, %{path: spool_path, record_id: record_id}}
      assert record_id =~ "-held-streamed-request"
      assert BodyStorage.held_file?(spool_path), spool_path
      assert_no_held_files(ctx.scratch)
    end
  end

  describe "a response body over the threshold" do
    test "is spooled, rewritten, and the file is gone after", ctx do
      tenant = spooling_pipeline(ctx.tenant, :response, append())

      {"200", body, headers} = get(%{ctx | tenant: tenant}, [], {:repeat, "x", 200_000})
      assert body == :binary.copy("x", 200_000) <> "!"
      assert header(headers, "content-length") == "200001"
      assert_received {:spilled, %{path: spool_path, record_id: record_id}}
      assert record_id =~ "-held-response"
      assert BodyStorage.held_file?(spool_path), spool_path
      # The steps' body went on from the file the runner wrote it out to
      # (`Runner`'s `settle_body/3`), gone after as well.
      assert_received {:spilled, %{record_id: edited_id}}
      assert edited_id =~ "-held-response-edited-"
      assert_no_held_files(ctx.scratch)
    end

    test "a body the steps leave as it was is sent from the file byte for byte", ctx do
      tenant = spooling_pipeline(ctx.tenant, :response, unchanged())
      big = ~s({"data":") <> :binary.copy("y", 200_000) <> ~s("})

      {"200", body, _headers} = get(%{ctx | tenant: tenant}, [], {:json, "y", 200_000})
      assert body == big
      assert_received {:spilled, _}
      assert_no_held_files(ctx.scratch)
    end

    test "a gzip response is decoded into a spool of its own", ctx do
      tenant = spooling_pipeline(ctx.tenant, :response, append())
      plain = :binary.copy("abcdefgh", 25_000)

      {"200", body, _headers} =
        get(%{ctx | tenant: tenant}, [{"content-encoding", "gzip"}], :zlib.gzip(plain))

      assert :zlib.gunzip(body) == plain <> "!"
      assert_received {:spilled, %{path: spool_path, record_id: record_id}}
      assert record_id =~ "-held-response-decoded"
      assert BodyStorage.held_file?(spool_path), spool_path
      assert_no_held_files(ctx.scratch)
    end

    test "a gzip response compressed again past the threshold goes out from a file", ctx do
      tenant = spooling_pipeline(ctx.tenant, :response, append())
      # Made by the upstream: the answer travels in a request header.
      plain = UpstreamPlug.hex(150_000)

      {"200", body, _headers} =
        get(%{ctx | tenant: tenant}, [{"content-encoding", "gzip"}], {:gzip, {:hex, 150_000}})

      assert :zlib.gunzip(body) == plain <> "!"
      assert_encoded_spill(:response)
      assert_no_held_files(ctx.scratch)
    end

    test "with Bypass, a spool that cannot write bypasses the steps and sends the bytes untouched",
         ctx do
      tenant = spooling_pipeline(ctx.tenant, :response, append(), "bypass")
      break_storage(ctx.scratch)

      {"200", body, _headers} = get(%{ctx | tenant: tenant}, [], {:repeat, "x", 200_000})
      assert body == :binary.copy("x", 200_000)

      assert {%{"status" => "skipped", "reason" => "spool failed"}, _summary, _} =
               await_body_outcome(tenant.id, :response)
    end
  end

  # A held body goes to the HTTP/2 peer paced by its flow-control window: no
  # more than a fraction of the per-stream send queue is ever waiting, so a
  # body larger than that queue arrives whole instead of the stream being
  # reset. The queue cap is lowered for the test
  # (`:h2_max_pending_send_per_stream`, read by the codec and the holder).
  describe "a held body larger than the per-stream send queue" do
    setup do
      prev = Application.get_env(:alternera_proxy, :h2_max_pending_send_per_stream)
      Application.put_env(:alternera_proxy, :h2_max_pending_send_per_stream, 131_072)

      on_exit(fn ->
        if prev,
          do: Application.put_env(:alternera_proxy, :h2_max_pending_send_per_stream, prev),
          else: Application.delete_env(:alternera_proxy, :h2_max_pending_send_per_stream)
      end)

      test_pid = self()
      handler = {:h2_pacing, System.unique_integer()}

      :telemetry.attach(
        handler,
        [:alternera_proxy, :streaming, :send_queue, :overflow],
        fn _event, measurements, _metadata, _ -> send(test_pid, {:overflow, measurements}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)
      :ok
    end

    test "a rewritten request body reaches the upstream whole", ctx do
      tenant = spooling_pipeline(ctx.tenant, :request, append())
      body = :binary.copy("x", 900_000)

      assert {"200", "upstream"} = post(%{ctx | tenant: tenant}, body)
      assert upstream_hit().body == body <> "!"
      assert_no_held_files(ctx.scratch)
    end

    test "a rewritten response reaches a client with a small window whole", ctx do
      tenant = spooling_pipeline(ctx.tenant, :response, append())
      encoded = {[], {:repeat, "x", 900_000}} |> :erlang.term_to_binary() |> Base.encode64()

      conn = connect(tenant.id, auth_info: %{})

      conn =
        send_request(conn, 1, get_headers(ctx.authority, "/orders") ++ [{"x-answer", encoded}])

      {status, body} = read_crediting(conn, 1)
      assert status == "200"
      assert byte_size(body) == 900_001
      assert String.ends_with?(body, "x!")
      refute_received {:overflow, _}
      assert_no_held_files(ctx.scratch)
    end

    # Through the H2→H1 bridge the upload is paced by the translator's
    # `{:ack_recv, n}` instead of the holder's `{:data_sent, n}`.
    test "a rewritten request body reaches an H1 upstream through the bridge whole", ctx do
      tenant = spooling_pipeline(ctx.tenant, :request, append())
      tenant = update_settings(tenant, %{streaming_bridge_h2_to_h1: :force_on})
      body = :binary.copy("x", 900_000)
      tenant_id = tenant.id
      test_pid = self()
      handler = {:bridge_upload, System.unique_integer()}

      :telemetry.attach(
        handler,
        [:alternera_proxy, :streaming, :bridge, :decided],
        fn _event, _measurements, %{tenant_id: ^tenant_id} = meta, _ ->
          send(test_pid, {:bridged, meta.decision})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      assert {"200", "upstream"} = post(%{ctx | tenant: tenant}, body)
      hit = upstream_hit()
      assert_received {:bridged, :allowed}
      assert byte_size(hit.body) == 900_001
      assert hit.body == body <> "!"
      refute_received {:overflow, _}
      assert_no_held_files(ctx.scratch)
    end

    # The connection's queues together are capped too; at four times the
    # per-stream cap (the defaults' ratio), four paced held bodies on one
    # connection stay under it, where four unpaced 900 KB writes would not.
    test "four rewritten responses on one connection stay under its cap", ctx do
      tenant = spooling_pipeline(ctx.tenant, :response, append())
      encoded = {[], {:repeat, "x", 900_000}} |> :erlang.term_to_binary() |> Base.encode64()
      headers = get_headers(ctx.authority, "/orders") ++ [{"x-answer", encoded}]
      sids = [1, 3, 5, 7]

      conn = connect(tenant.id, auth_info: %{}, max_pending_send_per_connection: 4 * 131_072)
      conn = Enum.reduce(sids, conn, &send_request(&2, &1, headers))

      bodies = read_all_crediting(conn, sids)

      for sid <- sids do
        assert {"200", body} = Map.fetch!(bodies, sid)
        assert byte_size(body) == 900_001
        assert String.ends_with?(body, "x!")
      end

      refute_received {:overflow, _}
      assert_no_held_files(ctx.scratch)
    end
  end

  # Reads the responses on `sids`, interleaved, crediting each DATA frame
  # back as it arrives. `%{sid => {status, body}}`.
  defp read_all_crediting(conn, sids) do
    acc = Map.new(sids, &{&1, {nil, []}})
    read_all_loop(conn, acc, MapSet.new(sids))
  end

  defp read_all_loop(conn, acc, open) do
    if MapSet.size(open) == 0,
      do:
        Map.new(acc, fn {sid, {status, body}} -> {sid, {status, IO.iodata_to_binary(body)}} end),
      else: read_next(conn, acc, open)
  end

  defp read_next(conn, acc, open) do
    case recv_content_frame(conn) do
      {{:headers, sid, end_stream?, true, block}, conn} ->
        {:ok, decoded, hpack} = H2HpackCodecPair.decode(conn.hpack, block)
        status = Enum.find_value(decoded, fn {k, v} -> if k == ":status", do: v end)
        acc = Map.update!(acc, sid, fn {_, body} -> {status, body} end)
        open = if end_stream?, do: MapSet.delete(open, sid), else: open
        read_all_loop(%{conn | hpack: hpack}, acc, open)

      {{:data, sid, end_stream?, payload, _}, conn} ->
        conn =
          if byte_size(payload) > 0,
            do: open_receive_windows(conn, sid, byte_size(payload)),
            else: conn

        acc = Map.update!(acc, sid, fn {status, body} -> {status, [body | payload]} end)
        open = if end_stream?, do: MapSet.delete(open, sid), else: open
        read_all_loop(conn, acc, open)

      {{:rst_stream, sid, code}, _conn} ->
        flunk("stream #{sid} reset (#{code})")

      {_other, conn} ->
        read_all_loop(conn, acc, open)
    end
  end

  # Reads the response on `sid`, crediting each DATA frame back as it
  # arrives (the client's window never grows past its 65,535 default).
  defp read_crediting(conn, sid) do
    {{:headers, ^sid, end_stream?, true, block}, conn} = recv_content_frame(conn)
    {:ok, decoded, hpack} = H2HpackCodecPair.decode(conn.hpack, block)
    status = Enum.find_value(decoded, fn {k, v} -> if k == ":status", do: v end)
    conn = %{conn | hpack: hpack}
    if end_stream?, do: {status, ""}, else: {status, credit_loop(conn, sid, [])}
  end

  defp credit_loop(conn, sid, acc) do
    case recv_content_frame(conn) do
      {{:data, ^sid, end_stream?, payload, _}, conn} ->
        conn =
          if byte_size(payload) > 0,
            do: open_receive_windows(conn, sid, byte_size(payload)),
            else: conn

        acc = [acc | payload]
        if end_stream?, do: IO.iodata_to_binary(acc), else: credit_loop(conn, sid, acc)

      {{:rst_stream, ^sid, code}, _conn} ->
        flunk("stream reset (#{code}) after #{IO.iodata_length(acc)} bytes")

      {_other, conn} ->
        credit_loop(conn, sid, acc)
    end
  end
end
