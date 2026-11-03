defmodule AlterneraProxy.Proxy.Streaming.H1StepTimeoutTest do
  @moduledoc """
  The HTTP/1.1 forwarder runs a request's pipeline decision, and the
  response head's steps, in a task of its own (`H1PoolForwarder.run_in_task/2`):
  a step that runs past its timeout is stopped with the task
  (`Pipelines.StepWatchdog`) and the request answered as a pipeline
  failure, the connection intact; a step that keeps its time runs as
  before.

  async: false — the forwarder runs in a process of its own and reads the
  tenant's settings and pipelines from the global caches.
  """
  use AlterneraProxy.DataCase, async: false

  @moduletag :use_traffic_repo

  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Proxy.Streaming.H1PoolForwarder

  @sleep_ms 400

  defmodule Sleeper do
    use AlterneraProxy.Plugin,
      id: "h1_timeout_sleeper",
      name: "Sleeper",
      description: "Sleeps in the request phase.",
      feature: nil

    def init(settings), do: {:ok, settings}
    def requirements(%{"side" => "response"}), do: [:response]
    def requirements(_opts), do: [:request]

    def request(request, _opts, _context) do
      Process.sleep(400)
      {:ok, request, %{}}
    end

    def response(response, _opts, _context) do
      Process.sleep(400)
      {:ok, %{response | headers: Map.put(response.headers, "x-slept", "yes")}, %{}}
    end

    def editor, do: __MODULE__
    def describe(_settings), do: "sleeper"
  end

  setup do
    tenant = create_tenant()
    {:ok, tenant: tenant, pipeline: slow_pipeline(tenant)}
  end

  # A stored pipeline matching `/slow`, its cached request side ending with
  # `Sleeper` (the registry is a compile-time list, so the cache entry is
  # rewritten with a prepared step, as the HTTP/2 pending-decision test does).
  defp slow_pipeline(tenant) do
    pipeline =
      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "slow",
        host_pattern: "127.0.0.1",
        enabled: true,
        priority: 10,
        continue: true,
        conditions: [%{"type" => "path", "operator" => "equals", "pattern" => "/slow"}],
        request_transformations: [%{"type" => "headers", "add" => %{"x-slow" => "yes"}}]
      })

    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)
    _ = Pipelines.Engine.get_stats()
    :ets.delete(:pipelines_cache, {tenant.id, :pipelines})

    {:ok, _request, _applied} =
      Pipelines.Engine.apply_pipelines(
        %{
          method: "GET",
          host: "127.0.0.1",
          path: "/slow",
          url: "http://127.0.0.1/slow",
          headers: %{},
          tenant_id: tenant.id
        },
        tenant.id
      )

    pipeline
  end

  # `Sleeper` as the last step of the cached pipeline's request side, or
  # of its response side (`side: :response`), with `step_opts`.
  defp put_sleeper(tenant, pipeline, step_opts) do
    {side, step_opts} = Keyword.pop(step_opts, :side, :request)
    cached = Pipelines.Engine.cached_pipelines(tenant.id)
    assert is_list(cached)
    identity = %{tenant_id: tenant.id, pipeline_id: pipeline.id, pipeline_name: "slow"}
    settings = if side == :response, do: %{"side" => "response"}, else: %{}

    cached =
      Enum.map(cached, fn %{flow: flow} = entry ->
        steps = Enum.reject(Map.get(flow, side), &(Map.get(&1, :id) == "sleeper"))
        path = "flow/#{length(steps)}"
        sleeper = Runner.prepare_with(Sleeper, settings, path, identity, "sleeper", step_opts)
        %{entry | flow: Map.put(flow, side, steps ++ [sleeper])}
      end)

    :ets.insert(:pipelines_cache, {{tenant.id, :pipelines}, cached})
  end

  # The kill a served exchange reports for the Metrics tab
  # (`[:alternera_proxy, :pipelines, :step, :killed]`), this test's tenant's
  # alone, as `{:step_killed, metadata}`.
  defp watch_kills(tenant_id) do
    id = {__MODULE__, make_ref()}

    :telemetry.attach(
      id,
      [:alternera_proxy, :pipelines, :step, :killed],
      &__MODULE__.forward_kill/4,
      {self(), tenant_id}
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  @doc false
  def forward_kill(_event, _measurements, %{tenant_id: tenant_id} = meta, {pid, tenant_id}),
    do: send(pid, {:step_killed, meta})

  def forward_kill(_event, _measurements, _meta, _config), do: :ok

  defp start_upstream do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    parent = self()

    spawn_link(fn ->
      case :gen_tcp.accept(listener, 5_000) do
        {:ok, sock} ->
          {:ok, head} = :gen_tcp.recv(sock, 0, 2_000)
          send(parent, {:upstream_request, head})

          :gen_tcp.send(
            sock,
            "HTTP/1.1 200 OK\r\nContent-Length: 8\r\nConnection: close\r\n\r\nupstream"
          )

          :gen_tcp.close(sock)

        {:error, _} ->
          :ok
      end
    end)

    port
  end

  # A GET through the forwarder, which serves one connection in a task of
  # this test's: the response's status line and body, and how long the
  # answer took.
  defp get(tenant, path) do
    upstream_port = start_upstream()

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

    started = System.monotonic_time(:millisecond)

    :ok =
      :gen_tcp.send(
        client,
        "GET #{path} HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\nConnection: close\r\n\r\n"
      )

    response = recv_all(client)
    took_ms = System.monotonic_time(:millisecond) - started
    assert Task.await(task, 3_000) == :ok

    [head, body] = :binary.split(response, "\r\n\r\n")
    [status_line | _] = String.split(head, "\r\n")
    {status_line, body, took_ms}
  end

  defp recv_all(sock, acc \\ <<>>) do
    case :gen_tcp.recv(sock, 0, 2_000) do
      {:ok, bytes} -> recv_all(sock, acc <> bytes)
      {:error, _} -> acc
    end
  end

  test "a step that keeps its time decides in the task as it did inline", ctx do
    watch_kills(ctx.tenant.id)
    put_sleeper(ctx.tenant, ctx.pipeline, policy: :continue)
    assert {"HTTP/1.1 200 OK", "upstream", _took} = get(ctx.tenant, "/slow")
    assert_receive {:upstream_request, head}, 2_000
    assert head =~ "x-slow: yes"
    refute_received {:step_killed, _meta}
  end

  test "a step past its timeout is stopped with the task and the request answered", ctx do
    watch_kills(ctx.tenant.id)
    put_sleeper(ctx.tenant, ctx.pipeline, policy: :continue, timeout_ms: 50)
    {status_line, _body, took_ms} = get(ctx.tenant, "/slow")
    assert status_line =~ "502"
    assert took_ms < @sleep_ms
    refute_receive {:upstream_request, _head}, 100

    pipeline_id = ctx.pipeline.id

    assert_receive {:step_killed,
                    %{step_id: "sleeper", phase: :request, pipeline_id: ^pipeline_id}}
  end

  test "a response step that keeps its time runs in its task", ctx do
    put_sleeper(ctx.tenant, ctx.pipeline, side: :response, policy: :continue)
    assert {"HTTP/1.1 200 OK", "upstream", _took} = get(ctx.tenant, "/slow")
  end

  test "a response step past its timeout is stopped and the response replaced", ctx do
    watch_kills(ctx.tenant.id)
    put_sleeper(ctx.tenant, ctx.pipeline, side: :response, policy: :continue, timeout_ms: 50)
    {status_line, _body, took_ms} = get(ctx.tenant, "/slow")
    assert status_line =~ "502"
    assert took_ms < @sleep_ms
    # The upstream was called: the kill came in the response phase.
    assert_receive {:upstream_request, _head}, 2_000
    assert_receive {:step_killed, %{step_id: "sleeper", phase: :response}}
  end
end
