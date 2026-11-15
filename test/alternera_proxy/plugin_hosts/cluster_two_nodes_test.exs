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
  alias AlterneraProxy.PluginHosts.{Cluster, ClusterPeer, Definition, HttpCall, Pool}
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
      tenant: tenant.slug,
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
    start_supervised!(PluginHosts.pool_child(Camel, frames, tenant.id))
    start_supervised!(PluginHosts.pool_child(Camel, http, tenant.id))

    on_exit(fn ->
      if previous,
        do: Application.put_env(:alternera_plugin_camel, :hosts, previous),
        else: Application.delete_env(:alternera_plugin_camel, :hosts)
    end)

    peer = start_peer()

    for name <- ["camel-here", "camel-here-http"] do
      assert wait_until(fn ->
               at(peer, Cluster, :nodes, [Camel, PluginHosts.key(tenant.id, name)]) == [node()]
             end),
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
    assert %{name: "camel-here", tenant_id: tenant_id, reload: true, remote?: true} =
             entry = at(peer, PluginHosts, :host, [Camel, "camel-here", tenant.id])

    assert tenant_id == tenant.id
    refute Map.has_key?(entry, :root)
    refute Map.has_key?(entry, :routes)
    refute Map.has_key?(entry, :log_path)

    assert at(peer, PluginHosts, :names_for, [Camel, tenant.id]) ==
             ["camel-here", "camel-here-http"]

    assert at(peer, PluginHosts, :written_routes?, [Camel, "camel-here", tenant.id])
    assert at(peer, PluginHosts, :http?, [Camel, "camel-here-http", tenant.id])
    assert at(peer, PluginHosts, :configured, [Camel]) == []

    assert at(peer, PluginHosts, :status, [Camel, "camel-here", tenant.id]) ==
             {:error, :not_found}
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

    assert {:ok, ops} = at(peer, PluginHosts, :catalogue, [Camel, "camel-here", tenant.id])
    assert "greet" in Enum.map(ops, & &1["name"])

    assert {:ok, _ops} = at(peer, PluginHosts, :reload, [Camel, "camel-here", tenant.id])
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
    stop_supervised!({AlterneraProxy.PluginHosts.Pool, PluginHosts.key(tenant.id, "camel-here")})

    assert wait_until(fn ->
             at(peer, Cluster, :keys, [Camel]) == [PluginHosts.key(tenant.id, "camel-here-http")]
           end)

    assert {:error, :no_ready_host} =
             at(peer, PluginHosts, :call, [
               Camel,
               "camel-here",
               "greet",
               %{"name" => "Ada"},
               [tenant_id: tenant.id]
             ])

    assert {:error, :not_found} =
             at(peer, PluginHosts, :catalogue, [Camel, "camel-here", tenant.id])

    assert at(peer, PluginHosts, :host, [Camel, "camel-here", tenant.id]) == nil
  end

  test "another tenant's request names no host, there or before it is sent",
       %{peer: peer} do
    other = Ecto.UUID.generate()
    call = [Camel, "camel-here", "greet", %{"name" => "Ada"}, [tenant_id: other]]

    # Host names are per tenant: the peer knows no host of that name for it.
    assert at(peer, Cluster, :nodes, [Camel, PluginHosts.key(other, "camel-here")]) == []
    assert {:error, :no_ready_host} = at(peer, PluginHosts, :call, call)

    assert {:error, :not_found} =
             at(peer, PluginHosts, :check, [Camel, "camel-here", other, @written, "main", []])

    # And the node that runs the tenant's host of that name finds none for
    # the other tenant when the call comes all the same.
    forced = [
      Camel,
      "camel-here",
      "greet",
      %{"name" => "Ada"},
      [tenant_id: other, forwarded: true]
    ]

    assert {:ok, {:error, :no_ready_host}} =
             at(peer, Cluster, :forward, [[node()], "camel-here", :call_here, forced, 5_000])

    context = %{tenant_id: other, plugin: Camel, forwarded_from: peer, time_left_ms: 5_000}

    assert {{:error, "unavailable", _message}, [], nil} =
             HttpCall.call(Camel, "camel-here-http", "greet", {%{}, %{}}, nil, context, 5_000)
  end

  test "a node that runs the host itself never falls back to another node's",
       %{tenant: tenant, peer: peer} do
    entry = %{
      name: "camel-here",
      tenant: tenant.slug,
      pool: %{min: 1, max: 1},
      root: @root,
      routes: [@routes],
      written_routes: %{}
    }

    :ok = at(peer, ClusterPeer, :down_pool, [entry, [tenant_id: tenant.id]])
    assert at(peer, PluginHosts, :here?, [Camel, "camel-here", tenant.id])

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

  test "two tenants' hosts of one name on two nodes: each tenant sees, calls and reloads its own",
       %{tenant: tenant, peer: peer} do
    other = create_tenant()

    # The peer's camel-here is the other tenant's, frames, with its reload
    # off; this node's is the tenant's, with its reload on.
    theirs = %{
      name: "camel-here",
      tenant: other.slug,
      pool: %{min: 0, max: 1},
      root: @root,
      routes: [@routes]
    }

    :ok = at(peer, ClusterPeer, :down_pool, [theirs, [tenant_id: other.id, announce: true]])

    assert wait_until(fn ->
             Cluster.entry(Camel, PluginHosts.key(other.id, "camel-here")) != nil
           end),
           "the peer's host was not announced"

    # Each tenant's view, on either node, is its own host's.
    assert %{reload: true} = PluginHosts.host(Camel, "camel-here", tenant.id)
    assert %{reload: false, tenant_id: other_id} = PluginHosts.host(Camel, "camel-here", other.id)
    assert other_id == other.id

    assert %{reload: true, remote?: true} =
             at(peer, PluginHosts, :host, [Camel, "camel-here", tenant.id])

    refute PluginHosts.written_routes?(Camel, "camel-here", other.id)
    assert "camel-here" in PluginHosts.names_for(Camel, other.id)

    # The other tenant's catalogue and reload never reach this node's host,
    # nor the tenant's the peer's.
    refute match?({:ok, _}, PluginHosts.catalogue(Camel, "camel-here", other.id))
    assert {:error, :not_reloadable} = PluginHosts.reload(Camel, "camel-here", other.id)
    assert {:ok, ops} = at(peer, PluginHosts, :catalogue, [Camel, "camel-here", tenant.id])
    assert "greet" in Enum.map(ops, & &1["name"])

    # A call from the peer for the tenant goes to this node, though the peer
    # runs a host of that name itself.
    assert {:ok, %{"body" => "Hello Ada"}} =
             at(peer, PluginHosts, :call, [
               Camel,
               "camel-here",
               "greet",
               %{"name" => "Ada"},
               [tenant_id: tenant.id]
             ])
  end

  test "a host this node configures but has not started yet is listed once, though another node runs it",
       %{tenant: tenant, peer: peer} do
    shared = %{name: "camel-shared", tenant: tenant.slug, pool: %{min: 0, max: 1}}

    # Configured here, its slug not looked up here (no pool); running on the peer.
    Application.put_env(
      :alternera_plugin_camel,
      :hosts,
      Application.get_env(:alternera_plugin_camel, :hosts) ++ [shared]
    )

    :ok = at(peer, ClusterPeer, :down_pool, [shared, [tenant_id: tenant.id, announce: true]])
    key = PluginHosts.key(tenant.id, "camel-shared")

    assert wait_until(fn -> Cluster.entry(Camel, key) != nil end),
           "the peer's host was not announced"

    assert %{tenant: slug} = Cluster.entry(Camel, key)
    assert slug == tenant.slug
    # Once, as this node's own entry, not also as the peer's description.
    assert [listed] = Enum.filter(PluginHosts.hosts(Camel), &(&1.name == "camel-shared"))
    refute Map.has_key?(listed, :remote?)
  end

  test "a node that configures a host at min 0 is known while none runs, and starts one for a forwarded call",
       %{tenant: tenant, peer: peer, tmp_dir: tmp_dir} do
    cold = %{
      name: "camel-cold",
      pool: %{min: 0, max: 1},
      root: @root,
      routes: [@routes],
      tenant: tenant.slug,
      reload: true,
      written_routes: %{calls: ["greet"]},
      log_path: Path.join(tmp_dir, "cold.log")
    }

    cold_http =
      Map.merge(cold, %{
        name: "camel-cold-http",
        protocol: :http2,
        log_path: Path.join(tmp_dir, "cold-http.log")
      })

    Application.put_env(
      :alternera_plugin_camel,
      :hosts,
      Application.get_env(:alternera_plugin_camel, :hosts) ++ [cold, cold_http]
    )

    # The last member stops 300 ms after its last call. A call may reach it
    # as it stops: it then waits for the next member (`Pool.call/4`).
    for entry <- [cold, cold_http] do
      {Pool, opts} = PluginHosts.pool_child(Camel, entry, tenant.id)
      start_supervised!({Pool, Keyword.put(opts, :idle_ms, 300)})
    end

    for name <- ["camel-cold", "camel-cold-http"] do
      assert wait_until(fn ->
               at(peer, Cluster, :nodes, [Camel, PluginHosts.key(tenant.id, name)]) == [node()]
             end),
             "#{name} was not announced to the peer while it runs nothing"

      assert {:ok, %{running: 0}} = PluginHosts.pool_status(Camel, name, tenant.id)
    end

    assert at(peer, PluginHosts, :names_for, [Camel, tenant.id]) ==
             ["camel-cold", "camel-cold-http", "camel-here", "camel-here-http"]

    # The catalogue of a host no member ever ran: the node starts one.
    assert {:ok, ops} = at(peer, PluginHosts, :catalogue, [Camel, "camel-cold-http", tenant.id])
    assert "greet" in Enum.map(ops, & &1["name"])
    assert {:ok, %{running: 1}} = PluginHosts.pool_status(Camel, "camel-cold-http", tenant.id)

    # The forwarded call waits here for the member it starts.
    assert {:ok, %{"body" => "Hello Ada"}} =
             at(peer, PluginHosts, :call, [
               Camel,
               "camel-cold",
               "greet",
               %{"name" => "Ada"},
               [tenant_id: tenant.id, deadline_ms: 20_000]
             ])

    context = %{tenant_id: tenant.id, plugin: Camel, time_left_ms: 20_000}

    answered =
      at(peer, HttpCall, :call, [
        Camel,
        "camel-cold-http",
        "greet",
        {%{"name" => "Ada"}, %{}},
        nil,
        context,
        20_000
      ])

    assert match?({{:ok, "Hello Ada", _type}, [%{}], _meta}, answered), inspect(answered)

    # Once its member stopped idle the host is still this node's, and the
    # peer still forwards to it: the catalogue is the last one it had.
    assert wait_until(fn ->
             match?(
               {:ok, %{running: 0, catalogue: [_ | _]}},
               PluginHosts.pool_status(Camel, "camel-cold", tenant.id)
             )
           end)

    assert at(peer, Cluster, :nodes, [Camel, PluginHosts.key(tenant.id, "camel-cold")]) == [
             node()
           ]

    assert {:ok, ops} = at(peer, PluginHosts, :catalogue, [Camel, "camel-cold", tenant.id])
    assert "greet" in Enum.map(ops, & &1["name"])
    assert {:ok, %{running: 0}} = PluginHosts.pool_status(Camel, "camel-cold", tenant.id)

    # A reload reaches a node that runs nothing: it reads the files at its
    # next start, so no node ran one.
    assert {:error, :not_running} =
             at(peer, PluginHosts, :reload, [Camel, "camel-cold", tenant.id])

    # A check needs a member: the forwarded one starts it.
    assert {:ok, %{"routes" => ["main"], "diagnostics" => []}} =
             at(peer, PluginHosts, :check, [
               Camel,
               "camel-cold",
               tenant.id,
               @written,
               "main",
               [deadline_ms: 20_000]
             ])

    assert {:ok, %{running: 1}} = PluginHosts.pool_status(Camel, "camel-cold", tenant.id)
  end

  test "nodes with a ready member come first, then those that run none, those in an outage last",
       %{tenant: tenant, peer: peer} do
    second = start_peer()

    far = %{
      name: "camel-far",
      tenant: tenant.slug,
      pool: %{min: 0, max: 1},
      root: @root,
      routes: [@routes],
      written_routes: %{}
    }

    for node <- [peer, second],
        do: :ok = at(node, ClusterPeer, :down_pool, [far, [announce: true, tenant_id: tenant.id]])

    both = Enum.sort([peer, second])
    key = PluginHosts.key(tenant.id, "camel-far")

    assert wait_until(fn -> Enum.sort(Cluster.nodes(Camel, key)) == both end),
           "the two nodes that configure the host were not both announced"

    assert Cluster.nodes(Camel, PluginHosts.key(Ecto.UUID.generate(), "camel-far")) == []

    # Both run none: the same order every time, so a burst starts one.
    cold = Cluster.nodes(Camel, key)
    for _ <- 1..20, do: assert(Cluster.nodes(Camel, key) == cold)

    # The first of them in an outage: it goes last.
    [first, other] = cold
    outage = at(first, ClusterPeer, :stand_in_outage, [key])
    assert wait_until(fn -> Cluster.nodes(Camel, key) == [other, first] end)

    # Its outage over, the order is the shared one again.
    true = at(first, Process, :exit, [outage, :kill])
    assert wait_until(fn -> Cluster.nodes(Camel, key) == cold end)

    for node <- cold, do: at(node, ClusterPeer, :stand_in_ready, [key])

    # Both with a ready member: in random order.
    assert wait_until(fn ->
             orders = for _ <- 1..40, into: MapSet.new(), do: Cluster.nodes(Camel, key)
             MapSet.size(orders) == 2
           end)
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

    assert message =~ "serves HTTP on no node"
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
