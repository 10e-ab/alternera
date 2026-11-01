defmodule MyScript.ProxyTest do
  # My Script built into the proxy through config/plugins.exs, on a real
  # response. CI copies this file into test/ for the build with a plugins file.
  use AlterneraProxy.DataCase, async: false
  use AlterneraProxy.Plugin.Test.Contract

  @moduletag :use_traffic_repo

  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Pipelines.StepAnalysis
  alias AlterneraProxy.Plugin.Provisional.Store
  alias AlterneraProxy.Proxy.Streaming.H1PoolForwarder
  alias AlterneraProxy.SettingsCache

  plugin_contract(MyScript.Plugin,
    settings: [%{"direction" => "response", "source" => "upper"}]
  )

  setup do
    tenant =
      create_tenant()
      |> Ash.Changeset.for_update(:update, %{body_transformations_enabled: true},
        authorize?: false
      )
      |> Ash.update!(authorize?: false)

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    {:ok, tenant: tenant}
  end

  defp step(source), do: %{"plugin" => "my_script", "settings" => %{"source" => source}}

  defp pipeline(tenant, name, attrs) do
    insert_pipeline(
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: name,
          host_pattern: "127.0.0.1",
          enabled: true,
          priority: 10,
          continue: true,
          conditions: [%{"type" => "path", "pattern" => "/orders", "operator" => "equals"}]
        },
        attrs
      )
    )

    Pipelines.Engine.clear_cache(tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)
  end

  defp start_upstream(response) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    spawn_link(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 5_000)
      {:ok, _request} = :gen_tcp.recv(sock, 0, 2_000)
      :gen_tcp.send(sock, response)
      :gen_tcp.close(sock)
    end)

    port
  end

  defp get(tenant, body) do
    upstream =
      start_upstream(
        "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n" <>
          "Content-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n" <> body
      )

    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    {:ok, inbound} = :gen_tcp.accept(listener, 2_000)

    task =
      Task.async(fn ->
        H1PoolForwarder.handle_connection(inbound, tenant_id: tenant.id, upstream_scheme: :http)
      end)

    :ok = :gen_tcp.controlling_process(inbound, task.pid)

    :gen_tcp.send(
      client,
      "GET /orders HTTP/1.1\r\nHost: 127.0.0.1:#{upstream}\r\nConnection: close\r\n\r\n"
    )

    response = recv_all(client)
    assert Task.await(task, 5_000) == :ok
    response |> :binary.split("\r\n\r\n") |> List.last()
  end

  defp recv_all(sock, acc \\ <<>>) do
    case :gen_tcp.recv(sock, 0, 3_000) do
      {:ok, bytes} -> recv_all(sock, acc <> bytes)
      {:error, _closed} -> acc
    end
  end

  test "the registry holds it, and the build check agrees" do
    assert {:ok, MyScript.Plugin} = Pipelines.PluginRegistry.fetch("my_script")
    assert Pipelines.PluginRegistry.check_build!() == :ok
  end

  test "a script rewrites a response and counts it in the tenant's store", %{tenant: tenant} do
    pipeline(tenant, "shout", %{on_send: [step(~s(upper\ncount "visits" "total"))]})

    assert get(tenant, "hello gleam") == "HELLO GLEAM"
    assert {:ok, %{value: 1}} = Store.get(tenant.id, "visits", "total")
  end

  test "a script calls a pipeline by name and goes on from its body", %{tenant: tenant} do
    pipeline(tenant, "callee", %{
      conditions: [%{"type" => "path", "pattern" => "/never", "operator" => "equals"}],
      on_send: [step(~s(suffix "!"))]
    })

    pipeline(tenant, "caller", %{on_send: [step(~s(call "callee"\nupper\nsuffix "?"))]})

    assert get(tenant, "hello") == "HELLO!?"
  end

  test "the proxy reads what a script calls and writes without running it" do
    step = step(~s(count "visits" "total"\ncall "callee"))
    assert StepAnalysis.pipelines_called(step) == ["callee"]
    assert StepAnalysis.stores(step) == {MapSet.new(), MapSet.new(["visits"])}
  end
end
