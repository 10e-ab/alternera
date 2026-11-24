defmodule AlterneraProxy.Resources.CacheTwoNodesTest do
  @moduledoc """
  A resource edit on one node, seen by a lookup on another (spec 069, FR-032,
  T049): a real BEAM peer on the same database with its own
  `Resources.Cache`. The record is committed (outside the sandbox) because
  the peer has to read it, and removed afterwards.
  """

  # async: false — turns this VM into a distributed node with :net_kernel.
  use ExUnit.Case, async: false

  alias AlterneraProxy.Repo
  alias AlterneraProxy.Resources.Cache
  alias AlterneraProxy.Resources.Records
  alias AlterneraProxy.Resources.Registry
  alias AlterneraProxy.Resources.ResourceCachePeer
  alias Ecto.Adapters.SQL.Sandbox

  @moduletag timeout: 120_000

  setup_all do
    {_, 0} = System.cmd("epmd", ["-daemon"])
    was_alive = Node.alive?()

    unless was_alive do
      name = :"resource_cache_test_#{System.unique_integer([:positive])}@127.0.0.1"
      {:ok, _} = :net_kernel.start([name, :longnames])
    end

    on_exit(fn -> unless was_alive, do: :net_kernel.stop() end)
    :ok
  end

  setup do
    %{peer: start_peer()}
  end

  test "an edit on this node is what the other node's next lookup finds", %{peer: peer} do
    # No foreign key to tenants: a bare id is a tenant to the resource tables.
    tenant_id = Ecto.UUID.generate()
    ctx = %{tenant_id: tenant_id, actor: %{system: true}}
    vat = Registry.get("finance.vat_code")

    Sandbox.unboxed_run(Repo, fn ->
      try do
        {:ok, se} = Records.create(vat, ctx, %{code: "SE25", rate: "25", country_code: "SE"})

        # The peer reads it once and keeps its copy (cache on, 60 s).
        assert {:ok, %{"rate" => "25"}} = peer_lookup(peer, tenant_id)
        assert {:ok, %{"rate" => "25"}} = peer_lookup(peer, tenant_id)

        {:ok, _} = Records.update(vat, ctx, se, %{rate: "12"})
        await_rate(peer, tenant_id, "12")
      after
        for table <- ~w(vat_codes vat_codes_versions) do
          Repo.query!("DELETE FROM resources_finance.#{table} WHERE tenant_id = $1", [
            Ecto.UUID.dump!(tenant_id)
          ])
        end
      end
    end)
  end

  defp peer_lookup(peer, tenant_id),
    do: :erpc.call(peer, Cache, :lookup, [tenant_id, "finance.vat_code", "SE25"])

  defp await_rate(peer, tenant_id, rate, attempts \\ 200) do
    case peer_lookup(peer, tenant_id) do
      {:ok, %{"rate" => ^rate}} ->
        :ok

      other ->
        if attempts == 0,
          do: flunk("the other node kept answering #{inspect(other)}"),
          else: Process.sleep(10) && await_rate(peer, tenant_id, rate, attempts - 1)
    end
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

    envs =
      for app <- [:alternera_proxy, :alternera_resource_sdk, :ash, :ash_postgres],
          do: {app, Application.get_all_env(app)}

    :ok = :erpc.call(node, ResourceCachePeer, :boot, [node(), envs], 60_000)
    await_joined(node)
    node
  end

  # The PubSub groups sync after the connection: a broadcast sent before that
  # would reach nothing.
  defp await_joined(node, attempts \\ 200) do
    topic = "two_nodes:#{System.unique_integer([:positive])}"
    :ok = :erpc.call(node, ResourceCachePeer, :echo, [topic, self()])
    Process.sleep(10)
    Phoenix.PubSub.broadcast(AlterneraProxy.PubSub, topic, :ping)

    receive do
      :pong -> :ok
    after
      100 ->
        if attempts == 0,
          do: flunk("the peer never joined the PubSub"),
          else: await_joined(node, attempts - 1)
    end
  end
end
