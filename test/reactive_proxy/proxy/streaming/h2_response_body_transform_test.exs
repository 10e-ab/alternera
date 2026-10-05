defmodule ReactiveProxy.Proxy.Streaming.H2ResponseBodyTransformTest do
  @moduledoc """
  Response body transformations of pipelines on the H2 codec: with the
  tenant's `body_transformations_enabled` on, the upstream response a pipeline
  with a response `body` transformation fired for is held, rewritten
  (`BodyRewrite`) and sent with its new length.

  Async, with `@moduletag :use_traffic_repo`: `H2TestClient` starts the codec
  with the test's `$callers` and its settings-cache entries.
  """

  use ReactiveProxy.DataCase, async: true

  @moduletag :use_traffic_repo

  import ReactiveProxy.H2TestClient
  import ReactiveProxy.PipelineFactory, only: [insert_pipeline: 1]
  import ReactiveProxy.TestHelpers, only: [create_tenant: 0]

  alias ReactiveProxy.Pipelines
  # Answers with the body, headers and status the test put in the request's
  # `x-answer` header (as a term), so each test chooses the upstream response.
  defmodule AnswerPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      [encoded] = Plug.Conn.get_req_header(conn, "x-answer")
      {status, headers, body} = encoded |> Base.decode64!() |> :erlang.binary_to_term()

      headers
      |> Enum.reduce(conn, fn {k, v}, conn -> Plug.Conn.put_resp_header(conn, k, v) end)
      |> Plug.Conn.send_resp(status, body)
    end
  end

  @buffered_event [:reactive_proxy, :streaming, :body_inspection, :buffered]
  @skipped_event [:reactive_proxy, :streaming, :body_inspection, :skipped]

  setup do
    tenant = create_tenant()
    test_pid = self()
    tenant_id = tenant.id
    handler_id = {:h2_response_body_transform, System.unique_integer()}

    # Telemetry is global and this module is async: only this test's tenant.
    :telemetry.attach_many(
      handler_id,
      [@buffered_event, @skipped_event],
      fn [_, _, _, kind], _measurements, metadata, _config ->
        if metadata.tenant_id == tenant_id, do: send(test_pid, {kind, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    port = start_bandit({AnswerPlug, []})
    {:ok, tenant: tenant, authority: "127.0.0.1:#{port}"}
  end

  defp update_settings(tenant, attrs) do
    tenant =
      tenant
      |> Ash.Changeset.for_update(:update, attrs, authorize?: false)
      |> Ash.update!(authorize?: false)

    ReactiveProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    tenant
  end

  defp path_condition(path),
    do: %{"type" => "path", "pattern" => path, "operator" => "equals"}

  defp create_pipeline(tenant, conditions, transformations) do
    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "rewrite #{System.unique_integer([:positive])}",
      host_pattern: "127.0.0.1",
      enabled: true,
      priority: 10,
      continue: true,
      conditions: conditions,
      response_transformations: transformations
    })

    Pipelines.Engine.clear_cache(tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)
  end

  defp allow_transformations(tenant, attrs \\ %{}),
    do: update_settings(tenant, Map.merge(%{body_transformations_enabled: true}, attrs))

  defp body_op(action, attrs), do: Map.merge(%{"type" => "body", "action" => action}, attrs)

  defp fetch(ctx, status, headers, body) do
    answer = {status, headers, body} |> :erlang.term_to_binary() |> Base.encode64()
    conn = connect(ctx.tenant.id)

    conn =
      send_request(conn, 1, get_headers(ctx.authority, "/orders") ++ [{"x-answer", answer}])

    {_conn, status, resp_body, resp_headers} = read_response(conn, 1)
    {status, resp_headers, resp_body}
  end

  defp header(headers, name),
    do: Enum.find_value(headers, fn {k, v} -> if k == name, do: v end)

  test "body transformations off: the response goes through untouched", ctx do
    create_pipeline(ctx.tenant, [path_condition("/orders")], [
      body_op("append", %{"value" => "!"})
    ])

    assert {"200", _headers, "hello"} = fetch(ctx, 200, [], "hello")
  end

  test "a JSON transformation is sent with its new length", ctx do
    create_pipeline(ctx.tenant, [path_condition("/orders")], [
      body_op("json_remove", %{"field" => "secret"})
    ])

    allow_transformations(ctx.tenant)

    {"200", headers, body} = fetch(ctx, 200, [], ~s({"keep":1,"secret":"s"}))
    assert body == ~s({"keep":1})

    # The upstream declared a length; the client is told the new one.
    assert header(headers, "content-length") == Integer.to_string(byte_size(body))
  end

  test "a compressed response is decoded, rewritten and compressed again", ctx do
    create_pipeline(ctx.tenant, [path_condition("/orders")], [
      body_op("append", %{"value" => "!"})
    ])

    allow_transformations(ctx.tenant)

    {"200", headers, body} =
      fetch(ctx, 200, [{"content-encoding", "gzip"}], :zlib.gzip("hello"))

    assert header(headers, "content-encoding") == "gzip"
    assert :zlib.gunzip(body) == "hello!"
  end

  test "a body over the cap goes through untouched", ctx do
    create_pipeline(ctx.tenant, [path_condition("/orders")], [
      body_op("append", %{"value" => "!"})
    ])

    allow_transformations(ctx.tenant, %{body_inspect_max_bytes: 8})
    big = String.duplicate("x", 64)

    assert {"200", _headers, ^big} = fetch(ctx, 200, [], big)
  end

  test "a 206 is not rewritten", ctx do
    create_pipeline(ctx.tenant, [path_condition("/orders")], [
      body_op("append", %{"value" => "!"})
    ])

    allow_transformations(ctx.tenant)

    assert {"206", _headers, "part"} =
             fetch(ctx, 206, [{"content-range", "bytes 0-3/10"}], "part")
  end
end
