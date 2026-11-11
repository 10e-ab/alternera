defmodule AlterneraProxy.Proxy.Streaming.H2PipelineStepFailureExchangeTest do
  @moduledoc """
  A pipeline step that fails on the H2 codec names the exchange it failed
  for: the `[:alternera_proxy, :pipelines, :step, :error]` telemetry (and the
  log line built from the same id, `Pipelines.Runner`) carries the id the
  stream's `http_exchanges` row is recorded under. The codec mints that id
  when the stream's HEADERS arrive and uses it for the pipelines, for
  mock/spy matching and for every recording site, so a mocked stream still
  records under the id its test execution links to. The last test checks
  the H1 forwarder, which mints its id when it reads the head, the same way.

  async: false — the rows are written by the application's recorder
  buffers, which reach the test's sandbox only in shared mode.
  """

  use ExUnit.Case, async: false

  import AlterneraProxy.H2TestClient
  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Proxy.Streaming.H1PoolForwarder
  alias AlterneraProxy.Testing.Test
  alias AlterneraProxy.Testing.TestExecutionBuffer
  alias AlterneraProxy.Testing.TestMatcher
  alias AlterneraProxy.TrafficRepo

  defmodule Raiser do
    use AlterneraProxy.Plugin,
      id: "h2_exchange_raiser",
      name: "Raiser",
      description: "Raises in the request and response phases.",
      feature: nil,
      directional: true

    def init(settings), do: {:ok, settings}
    def call(_inputs, _opts, %{phase: :request}), do: raise("request boom")
    def call(_inputs, _opts, %{phase: :response}), do: raise("response boom")
    def editor, do: __MODULE__
    def describe(_settings), do: "raiser"
  end

  defmodule AnswerPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      {:ok, _body, conn} = Plug.Conn.read_body(conn)

      conn
      |> Plug.Conn.put_resp_content_type("text/plain")
      |> Plug.Conn.send_resp(200, "from upstream")
    end
  end

  setup do
    AlterneraProxy.TestHelpers.checkout_proxy_repos!()

    tenant = AlterneraProxy.TestHelpers.create_tenant()
    test_pid = self()
    tenant_id = tenant.id
    handler_id = {:h2_step_failure_exchange, System.unique_integer()}

    :telemetry.attach(
      handler_id,
      [:alternera_proxy, :pipelines, :step, :error],
      fn _event, _measurements, metadata, _config ->
        if metadata.tenant_id == tenant_id, do: send(test_pid, {:step_error, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    {:ok, tenant: tenant, authority: "127.0.0.1:#{start_bandit({AnswerPlug, []})}"}
  end

  # A stored pipeline whose cached flow ends its request and response
  # sides with `Raiser`, under the `continue` policy (the failure is
  # recorded and the exchange goes on; under `fail` it would fail closed).
  # The plugin registry is a compile-time list, so a stored step cannot name
  # a test plugin; the engine's cache entry is rewritten instead, the same
  # prepared step `Runner.prepare_with/6` makes for a registered plugin.
  defp raising_pipeline(tenant, conditions \\ []) do
    pipeline =
      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "raises",
        host_pattern: "127.0.0.1",
        enabled: true,
        priority: 10,
        continue: true,
        conditions: conditions,
        request_transformations: [%{"type" => "headers", "add" => %{"x-after" => "yes"}}]
      })

    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)
    # Drains any `{:pipeline_changed, _}` the insert broadcast, which would
    # otherwise drop the entry rewritten below.
    _ = Pipelines.Engine.get_stats()
    :ets.delete(:pipelines_cache, {tenant.id, :pipelines})

    {:ok, _request, _applied} =
      Pipelines.Engine.apply_pipelines(
        %{
          method: "GET",
          host: "127.0.0.1",
          path: "/",
          url: "http://127.0.0.1/",
          headers: %{},
          tenant_id: tenant.id
        },
        tenant.id
      )

    key = {tenant.id, :pipelines}
    cached = Pipelines.Engine.cached_pipelines(tenant.id)
    assert is_list(cached)

    identity = %{tenant_id: tenant.id, pipeline_id: pipeline.id, pipeline_name: "raises"}

    cached =
      Enum.map(cached, fn %{flow: flow} = entry ->
        # Paths as the stored flow would number them: the request raiser
        # after the request steps, the pivot after it, the response raiser
        # after the response steps.
        request_index = length(flow.request)
        response_index = request_index + 2 + length(flow.response)

        flow = %{
          flow
          | request: append_raiser(flow.request, request_index, identity, "request"),
            response: append_raiser(flow.response, response_index, identity, "response")
        }

        %{entry | flow: flow}
      end)

    :ets.insert(:pipelines_cache, {key, cached})
    pipeline
  end

  # `Raiser` after a side's nodes, at flow path `index`.
  defp append_raiser(nodes, index, identity, direction) do
    path = "flow/#{index}"
    settings = %{"direction" => direction}
    nodes ++ [Runner.prepare_with(Raiser, settings, path, identity, nil, policy: :continue)]
  end

  defp create_mock(tenant, path, body) do
    {:ok, mock} =
      Test
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "GET #{path}",
        type: :mock,
        enabled: true,
        priority: 100,
        conditions: %{
          "1" => %{"type" => "path", "pattern" => path, "operator" => "equals", "enabled" => true}
        },
        status_code: 200,
        response_text_body: body,
        response_headers: %{"content-type" => "text/plain"}
      })
      |> Ash.create(authorize?: false, tenant: tenant.id)

    :ok = TestMatcher.invalidate_test_list_cache(tenant.id)
    :ok = TestMatcher.invalidate_host_no_match_cache(tenant.id)
    mock
  end

  defp allow_body_matching(tenant) do
    tenant =
      tenant
      |> Ash.Changeset.for_update(
        :update,
        %{body_matching_enabled: true, body_match_max_bytes: 1_024},
        authorize?: false
      )
      |> Ash.update!(authorize?: false)

    AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    tenant
  end

  defp await_recorded_ids(tenant_id, attempts \\ 150) do
    result =
      TrafficRepo.query(
        "SELECT id FROM http_exchanges WHERE tenant_id = $1",
        [Ecto.UUID.dump!(tenant_id)]
      )

    case result do
      {:ok, %{rows: [_ | _] = rows}} ->
        Enum.map(rows, fn [id] -> Ecto.UUID.cast!(id) end)

      _ when attempts > 0 ->
        Process.sleep(20)
        await_recorded_ids(tenant_id, attempts - 1)

      other ->
        flunk("no recorded exchange: #{inspect(other)}")
    end
  end

  defp await_execution_exchange_id(test_id, attempts \\ 150) do
    {:ok, _flushed} = TestExecutionBuffer.flush()

    result =
      TrafficRepo.query(
        "SELECT http_exchange_id FROM test_executions WHERE test_id = $1",
        [Ecto.UUID.dump!(test_id)]
      )

    case result do
      {:ok, %{rows: [[id]]}} when not is_nil(id) ->
        Ecto.UUID.cast!(id)

      _ when attempts > 0 ->
        Process.sleep(20)
        await_execution_exchange_id(test_id, attempts - 1)

      other ->
        flunk("no test execution linked to an exchange: #{inspect(other)}")
    end
  end

  defp step_errors(acc \\ []) do
    receive do
      {:step_error, metadata} -> step_errors([metadata | acc])
    after
      200 -> Enum.reverse(acc)
    end
  end

  # Recording on: the client's default turns it off for the codec tests.
  defp request(tenant, headers, body \\ nil) do
    conn = connect(tenant.id, auth_info: %{})

    conn =
      if body,
        do: send_request(conn, 1, headers, body),
        else: send_request(conn, 1, headers)

    {_conn, status, resp_body, _headers} = read_response(conn, 1)
    {status, resp_body}
  end

  # The H1 forwarder, for parity: it mints its id when the head is read.
  defp h1_request(tenant, authority) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    parent = self()
    ref = make_ref()

    spawn_link(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 5_000)
      :gen_tcp.close(listener)
      :ok = :gen_tcp.controlling_process(sock, parent)
      send(parent, {ref, sock})
    end)

    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    inbound =
      receive do
        {^ref, sock} -> sock
      after
        2_000 -> raise "inbound accept timeout"
      end

    task =
      Task.async(fn ->
        H1PoolForwarder.handle_connection(inbound, tenant_id: tenant.id, upstream_scheme: :http)
      end)

    :ok =
      :gen_tcp.send(
        client,
        "GET /h1 HTTP/1.1\r\nHost: #{authority}\r\nConnection: close\r\n\r\n"
      )

    response = recv_all(client)
    assert Task.await(task, 3_000) == :ok
    response
  end

  defp recv_all(sock, acc \\ <<>>) do
    case :gen_tcp.recv(sock, 0, 2_000) do
      {:ok, bytes} -> recv_all(sock, acc <> bytes)
      {:error, _} -> acc
    end
  end

  test "a forwarded stream: both phases' failures name the recorded exchange", ctx do
    raising_pipeline(ctx.tenant)

    assert {"200", "from upstream"} = request(ctx.tenant, get_headers(ctx.authority, "/up"))

    [exchange_id] = await_recorded_ids(ctx.tenant.id)
    errors = step_errors()

    assert Enum.map(errors, & &1.phase) |> Enum.sort() == [:request, :response]
    assert Enum.all?(errors, &(&1.exchange_id == exchange_id))
  end

  test "a mocked stream records under the id its pipelines and test execution name", ctx do
    raising_pipeline(ctx.tenant)
    mock = create_mock(ctx.tenant, "/mocked", "from mock")

    assert {"200", "from mock"} = request(ctx.tenant, get_headers(ctx.authority, "/mocked"))

    [exchange_id] = await_recorded_ids(ctx.tenant.id)

    assert [%{phase: :request, exchange_id: ^exchange_id}] =
             Enum.filter(step_errors(), &(&1.phase == :request))

    assert await_execution_exchange_id(mock.id) == exchange_id
  end

  test "a stream held for a body condition names the recorded exchange", ctx do
    allow_body_matching(ctx.tenant)

    raising_pipeline(ctx.tenant, [
      %{"type" => "request_body", "operator" => "contains", "value" => "needle"}
    ])

    assert {"200", "from upstream"} =
             request(ctx.tenant, post_headers(ctx.authority, "/held"), "a needle")

    [exchange_id] = await_recorded_ids(ctx.tenant.id)
    errors = step_errors()

    assert :request in Enum.map(errors, & &1.phase)
    assert Enum.all?(errors, &(&1.exchange_id == exchange_id))
  end

  test "H1: both phases' failures name the recorded exchange", ctx do
    raising_pipeline(ctx.tenant)

    assert h1_request(ctx.tenant, ctx.authority) =~ "from upstream"

    [exchange_id] = await_recorded_ids(ctx.tenant.id)
    errors = step_errors()

    assert Enum.map(errors, & &1.phase) |> Enum.sort() == [:request, :response]
    assert Enum.all?(errors, &(&1.exchange_id == exchange_id))
  end
end
