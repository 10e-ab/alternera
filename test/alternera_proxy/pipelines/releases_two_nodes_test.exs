defmodule AlterneraProxy.Pipelines.ReleasesTwoNodesTest do
  @moduledoc """
  A release made on one node, seen from another: a real BEAM peer on the same
  database with its own `SettingsCache` and `Pipelines.Engine`, the per-node
  state that the broadcasts exist for. What the tenant does here is committed
  (outside the sandbox), because the peer has to read it.
  """

  # async: false — turns this VM into a distributed node with :net_kernel.
  use ExUnit.Case, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Pipelines.Engine
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.ReleasePeer
  alias AlterneraProxy.Pipelines.Releases
  alias AlterneraProxy.Repo
  alias AlterneraProxy.SettingsCache
  alias Ecto.Adapters.SQL.Sandbox

  @moduletag timeout: 120_000

  setup_all do
    {_, 0} = System.cmd("epmd", ["-daemon"])
    was_alive = Node.alive?()

    unless was_alive do
      # Long names on loopback, as in `ClusterRelayTwoNodesTest`.
      name = :"releases_test_#{System.unique_integer([:positive])}@127.0.0.1"
      {:ok, _} = :net_kernel.start([name, :longnames])
    end

    on_exit(fn -> unless was_alive, do: :net_kernel.stop() end)
    :ok
  end

  setup do
    %{peer: start_peer()}
  end

  test "the other node follows the switch, the token and a release", %{peer: peer} do
    Sandbox.unboxed_run(Repo, fn ->
      tenant = create_tenant()
      user = create_user(%{current_tenant_id: tenant.id})

      try do
        SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
        first = create_pipeline(tenant, user)

        {:ok, tenant} = Releases.turn_on(tenant, user)
        await(peer, Releases, :control?, [tenant.id], true)

        {:ok, token, tenant} = Releases.new_preview_token(tenant, user)
        request = %{headers: %{Releases.header() => token}, query_string: nil}
        await_preview(peer, request, tenant.id, :candidate)

        # What stands in for the engine's list: served once, then a save that
        # waits for a release, and the release.
        assert served_revision(peer, tenant.id) == first.revision

        saved =
          first
          |> Ash.Changeset.for_update(:update, %{priority: 7}, tenant: tenant.id, actor: user)
          |> Ash.update!(tenant: tenant.id)

        assert served_revision(peer, tenant.id) == first.revision

        {:ok, ready} = Releases.create(tenant.id, user)
        {:ok, _active} = Releases.activate(tenant, ready.id, user)
        await_served(peer, tenant.id, saved.revision)

        {:ok, tenant} = Releases.revoke_preview_token(tenant, user)
        await_preview(peer, request, tenant.id, :live)

        {:ok, _tenant} = Releases.turn_off(tenant, user)
        await(peer, Releases, :control?, [tenant.id], false)

        assert :erpc.call(peer, ReleasePeer, :served?, [tenant.id])
        Engine.announce_tenant_deleted(tenant.id)
        await(peer, ReleasePeer, :served?, [tenant.id], false)
      after
        forget(tenant, user)
      end
    end)
  end

  defp create_pipeline(tenant, user) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "Released",
        host_pattern: "two-nodes.example.com",
        priority: 100,
        implementation: [%{"id" => "upstream", "plugin" => "upstream"}]
      },
      tenant: tenant.id,
      actor: user
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp served_revision(peer, tenant_id) do
    [pipeline] = :erpc.call(peer, Engine, :tenant_pipelines, [tenant_id])
    pipeline.revision
  end

  defp await_served(peer, tenant_id, revision, attempts \\ 200) do
    cond do
      served_revision(peer, tenant_id) == revision -> :ok
      attempts == 0 -> flunk("the other node never served revision #{revision}")
      true -> Process.sleep(10) && await_served(peer, tenant_id, revision, attempts - 1)
    end
  end

  defp await_preview(peer, request, tenant_id, expected, attempts \\ 200) do
    {answer, _request} = :erpc.call(peer, Releases, :preview, [request, tenant_id])

    cond do
      answer == expected -> :ok
      attempts == 0 -> flunk("the other node kept answering #{answer}")
      true -> Process.sleep(10) && await_preview(peer, request, tenant_id, expected, attempts - 1)
    end
  end

  defp await(peer, module, function, args, expected, attempts \\ 200) do
    cond do
      :erpc.call(peer, module, function, args) == expected -> :ok
      attempts == 0 -> flunk("#{function} never became #{inspect(expected)}")
      true -> Process.sleep(10) && await(peer, module, function, args, expected, attempts - 1)
    end
  end

  # Committed rows: a test counting every user of the database would see them.
  defp forget(%Tenant{id: id}, user) do
    tenant = Ecto.UUID.dump!(id)

    for table <- ~w(pipeline_releases pipelines_versions pipelines) do
      Repo.query!("DELETE FROM #{table} WHERE tenant_id = $1", [tenant])
    end

    Repo.query!("DELETE FROM tenants_versions WHERE version_source_id = $1", [tenant])
    Repo.query!("DELETE FROM users WHERE id = $1", [Ecto.UUID.dump!(user.id)])
    Repo.query!("DELETE FROM tenants WHERE id = $1", [tenant])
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

    env = Application.get_all_env(:alternera_proxy)
    :ok = :erpc.call(node, ReleasePeer, :boot, [node(), env], 60_000)
    await_joined(node)
    node
  end

  # The PubSub groups sync after the connection: a broadcast sent before that
  # would reach nothing.
  defp await_joined(node, attempts \\ 200) do
    topic = "two_nodes:#{System.unique_integer([:positive])}"
    :ok = :erpc.call(node, ReleasePeer, :echo, [topic, self()])
    Process.sleep(10)
    Phoenix.PubSub.broadcast(AlterneraProxy.PubSub, topic, :ping)

    receive do
      :pong -> :ok
    after
      100 ->
        if attempts == 0 do
          flunk("the peer never joined the PubSub")
        else
          await_joined(node, attempts - 1)
        end
    end
  end
end
