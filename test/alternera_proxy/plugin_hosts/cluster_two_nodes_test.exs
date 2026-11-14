defmodule AlterneraProxy.PluginHosts.ClusterTwoNodesTest do
  @moduledoc """
  A plugin host on one node of two (`PluginHosts.Cluster`): this node runs
  a Camel host, a `:peer` node runs the hosts runtime with none
  (`PluginHosts.ClusterPeer`), and what the peer asks of the host goes here.

  async: false — turns this VM into a distributed node, configures the
  hosts through the application env, and the HTTP call's exchange is
  written by the application's recorder in shared sandbox mode.
  """
  use ExUnit.Case, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.PluginHosts
  alias AlterneraProxy.PluginHosts.{Cluster, ClusterPeer, Definition, HttpCall}
  alias AlterneraProxy.Plugins.Camel
  alias AlterneraProxy.Plugins.Camel.HostSpec

  @root Path.expand("../../../packages/alternera_plugin_camel/plugin_host", __DIR__)
  @routes "file:" <> Path.join(@root, "examples/routes") <> "/*.yaml"

  if not HostSpec.built?(@root) do
    @moduletag skip: "the Camel package's plugin_host is not built (mvn package)"
  end

  @moduletag :tmp_dir
  @moduletag timeout: 180_000

  @written """
  - route:
      from:
        uri: direct:main
        steps:
          - setBody:
              simple: "Hi ${body[name]}"
  """

  setup_all do
    {_, 0} = System.cmd("epmd", ["-daemon"])
    was_alive = Node.alive?()

    unless was_alive do
      name = :"plugin_hosts_test_#{System.unique_integer([:positive])}@127.0.0.1"
      {:ok, _} = :net_kernel.start([name, :longnames])
    end

    on_exit(fn -> unless was_alive, do: :net_kernel.stop() end)
    :ok
  end

  setup %{tmp_dir: tmp_dir} do
    checkout_proxy_repos!()
    tenant = create_tenant(%{body_transformations_enabled: false})
    previous = Application.get_env(:alternera_plugin_camel, :hosts)

    base = %{
      pool: %{min: 1, max: 1},
      root: @root,
      routes: [@routes],
      tenants: [tenant.id],
      reload: true,
      written_routes: %{calls: ["greet"]}
    }

    frames = Map.merge(base, %{name: "camel-here", log_path: Path.join(tmp_dir, "frames.log")})

    http =
      Map.merge(base, %{
        name: "camel-here-http",
        protocol: :http2,
        log_path: Path.join(tmp_dir, "http.log")
      })

    Application.put_env(:alternera_plugin_camel, :hosts, [frames, http])
    start_supervised!(PluginHosts.pool_child(Camel, frames))
    start_supervised!(PluginHosts.pool_child(Camel, http))

    on_exit(fn ->
      if previous,
        do: Application.put_env(:alternera_plugin_camel, :hosts, previous),
        else: Application.delete_env(:alternera_plugin_camel, :hosts)
    end)

    peer = start_peer()

    for name <- ["camel-here", "camel-here-http"] do
      assert wait_until(fn -> at(peer, Cluster, :nodes, [Camel, name]) == [node()] end),
             "#{name} was not announced to the peer"
    end

    %{tenant: tenant, peer: peer}
  end

  defp start_peer do
    {:ok, peer, node} =
      :peer.start_link(%{
        name: :peer.random_name(),
        host: ~c"127.0.0.1",
        longnames: true,
        connection: :standard_io,
        args: Enum.flat_map(:code.get_path(), &[~c"-pa", &1])
      })

    on_exit(fn ->
      try do
        :peer.stop(peer)
      catch
        :exit, _ -> :ok
      end
    end)

    Node.connect(node)
    :ok = :erpc.call(node, ClusterPeer, :boot, [node()])
    node
  end

  defp at(node, module, fun, args), do: :erpc.call(node, module, fun, args, 30_000)

  defp wait_until(fun, timeout \\ 60_000), do: wait_until(fun, now() + timeout, :deadline)

  defp wait_until(fun, deadline, :deadline) do
    cond do
      fun.() ->
        true

      now() >= deadline ->
        false

      true ->
        Process.sleep(25)
        wait_until(fun, deadline, :deadline)
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  test "a node without the host knows it as the node that runs it says, and nothing more",
       %{tenant: tenant, peer: peer} do
    assert %{name: "camel-here", tenants: [tenant_id], reload: true, remote?: true} =
             entry = at(peer, PluginHosts, :host, [Camel, "camel-here"])

    assert tenant_id == tenant.id
    refute Map.has_key?(entry, :root)
    refute Map.has_key?(entry, :routes)
    refute Map.has_key?(entry, :log_path)

    assert at(peer, PluginHosts, :names_for, [Camel, tenant.id]) ==
             ["camel-here", "camel-here-http"]

    assert at(peer, PluginHosts, :written_routes?, [Camel, "camel-here"])
    assert at(peer, PluginHosts, :http?, [Camel, "camel-here-http"])
    assert at(peer, PluginHosts, :configured, [Camel]) == []
    assert at(peer, PluginHosts, :status, [Camel, "camel-here"]) == {:error, :not_found}
  end

  test "a call, a written document's call, a check and the catalogue go to the node with the host",
       %{tenant: tenant, peer: peer} do
    assert {:ok, %{"body" => "Hello Ada"}} =
             at(peer, PluginHosts, :call, [
               Camel,
               "camel-here",
               "greet",
               %{"name" => "Ada"},
               [tenant_id: tenant.id]
             ])

    definition = Definition.new(tenant.id, @written)

    assert {:ok, %{"body" => "Hi Ada"}} =
             at(peer, PluginHosts, :call, [
               Camel,
               "camel-here",
               "main",
               %{"name" => "Ada"},
               [definition: definition, tenant_id: tenant.id]
             ])

    assert {:ok, %{"routes" => ["main"], "diagnostics" => []}} =
             at(peer, PluginHosts, :check, [Camel, "camel-here", tenant.id, @written, "main", []])

    assert {:ok, ops} = at(peer, PluginHosts, :catalogue, [Camel, "camel-here"])
    assert "greet" in Enum.map(ops, & &1["name"])

    assert {:ok, _ops} = at(peer, PluginHosts, :reload, [Camel, "camel-here"])
  end

  test "an HTTP call is made, and recorded, on the node with the host; a large spooled body is refused",
       %{tenant: tenant, peer: peer} do
    # As the runner gives a Camel step: its plugin, its tenant.
    context = %{tenant_id: tenant.id, plugin: Camel, time_left_ms: 10_000}

    assert {{:ok, "Hello Ada", _type}, [%{} = _record], %{response: %{exchange_id: id}}} =
             at(peer, HttpCall, :call, [
               Camel,
               "camel-here-http",
               "greet",
               {%{"name" => "Ada"}, %{}},
               nil,
               context,
               10_000
             ])

    assert is_binary(id)

    spooled = {{:file, "/nonexistent", 9 * 1024 * 1024}, "application/octet-stream"}

    assert {{:error, "invalid_input", message}, [], nil} =
             at(peer, HttpCall, :call, [
               Camel,
               "camel-here-http",
               "greet",
               {%{}, %{}},
               spooled,
               context,
               10_000
             ])

    assert message =~ "runs on another node"
  end

  test "with the host down everywhere, a call is unavailable and the host is gone",
       %{tenant: tenant, peer: peer} do
    stop_supervised!({AlterneraProxy.PluginHosts.Pool, "camel-here"})
    assert wait_until(fn -> at(peer, Cluster, :names, [Camel]) == ["camel-here-http"] end)

    assert {:error, :no_ready_host} =
             at(peer, PluginHosts, :call, [
               Camel,
               "camel-here",
               "greet",
               %{"name" => "Ada"},
               [tenant_id: tenant.id]
             ])

    assert {:error, :not_found} = at(peer, PluginHosts, :catalogue, [Camel, "camel-here"])
    assert at(peer, PluginHosts, :host, [Camel, "camel-here"]) == nil
  end

  test "a tenant the host's node does not list is refused, there and before it is sent",
       %{peer: peer} do
    other = Ecto.UUID.generate()
    call = [Camel, "camel-here", "greet", %{"name" => "Ada"}, [tenant_id: other]]

    # The peer sends it to no node: none that runs the host lists the tenant.
    assert at(peer, Cluster, :nodes, [Camel, "camel-here", other]) == []
    assert {:error, :not_allowed} = at(peer, PluginHosts, :call, call)

    assert {:error, :not_allowed} =
             at(peer, PluginHosts, :check, [Camel, "camel-here", other, @written, "main", []])

    # And the node that runs it refuses it when it comes all the same.
    forced = [
      Camel,
      "camel-here",
      "greet",
      %{"name" => "Ada"},
      [tenant_id: other, forwarded: true]
    ]

    assert {:ok, {:error, :not_allowed}} =
             at(peer, Cluster, :forward, [[node()], "camel-here", :call_here, forced, 5_000])

    context = %{tenant_id: other, plugin: Camel, forwarded_from: peer, time_left_ms: 5_000}

    assert {{:error, "unavailable", message}, [], nil} =
             HttpCall.call(Camel, "camel-here-http", "greet", {%{}, %{}}, nil, context, 5_000)

    assert message =~ "not available to this tenant"
  end

  test "a node that runs the host itself never falls back to another node's",
       %{tenant: tenant, peer: peer} do
    entry = %{
      name: "camel-here",
      tenants: [tenant.id],
      pool: %{min: 1, max: 1},
      root: @root,
      routes: [@routes],
      written_routes: %{}
    }

    :ok = at(peer, ClusterPeer, :down_pool, [entry])
    assert at(peer, PluginHosts, :local?, [Camel, "camel-here"])

    assert {:error, :no_ready_host} =
             at(peer, PluginHosts, :call, [
               Camel,
               "camel-here",
               "greet",
               %{"name" => "Ada"},
               [tenant_id: tenant.id]
             ])

    assert {:error, :not_ready} =
             at(peer, PluginHosts, :check, [Camel, "camel-here", tenant.id, @written, "main", []])
  end

  test "an HTTP call goes only to a node whose host serves HTTP", %{tenant: tenant, peer: peer} do
    context = %{tenant_id: tenant.id, plugin: Camel, time_left_ms: 5_000}

    assert {{:error, "unavailable", message}, [], nil} =
             at(peer, HttpCall, :call, [
               Camel,
               "camel-here",
               "greet",
               {%{}, %{}},
               nil,
               context,
               5_000
             ])

    assert message =~ "over HTTP"
  end

  test "a forwarded call that fails or hangs on the other node says so", %{peer: peer} do
    assert {:error, :remote_failed} =
             at(peer, Cluster, :forward, [[node()], "x", {String, :to_integer}, ["x"], 1_000])

    assert {:error, :timeout} =
             at(peer, Cluster, :forward, [[node()], "x", {Process, :sleep}, [3_000], 100])
  end

  test "the context sent with an HTTP call leaves out the bodies it holds" do
    big = String.duplicate("x", 100_000)

    context = %{
      tenant_id: "t",
      view: %{request: %{id: "e1", headers: [{"a", "b"}], body: big}, response: %{body: big}},
      exchange_request: %{id: "e1", raw: big, spooled: {:file, "/tmp/x", 10}},
      secrets: %{"K" => "v"}
    }

    sent = HttpCall.sent_context(context)
    assert sent.view == %{request: %{id: "e1", headers: [{"a", "b"}]}}
    assert sent.exchange_request == %{id: "e1"}
    assert sent.secrets == %{"K" => "v"}
    assert sent.forwarded_from == node()
  end
end
