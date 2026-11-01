defmodule AlterneraProxy.Pipelines.EngineRollingDeployTest do
  @moduledoc """
  What keeps nodes on old and new code apart during a rolling deploy: release
  control's messages are not on the topic an older engine listens to, and an
  engine survives a message it does not know.
  """

  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines.Engine
  alias AlterneraProxy.Pipelines.Releases

  test "an engine outlives a message it does not know" do
    {:ok, engine} = GenServer.start_link(Engine, test_mode: true)

    send(engine, {:message_from_newer_code, "tenant", node()})

    assert GenServer.call(engine, :get_stats)
    assert Process.alive?(engine)
    GenServer.stop(engine)
  end

  test "a tenant's deletion stays off the older topic" do
    Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, "pipelines:changes")

    Engine.announce_tenant_deleted("gone")

    refute_receive {:tenant_deleted, "gone", _node}, 50
  end

  test "release settings arrive on their own topic, the older one gets its clear" do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})

    Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, "pipelines:changes")
    {:ok, _tenant} = Releases.turn_on(tenant, user)

    tenant_id = tenant.id
    assert_receive {:pipeline_changed, ^tenant_id, _node}
    refute_received {:release_settings_changed, ^tenant_id, _node}

    Phoenix.PubSub.unsubscribe(AlterneraProxy.PubSub, "pipelines:changes")
    Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, "pipelines:releases")
    {:ok, _token, _tenant} = Releases.new_preview_token(reload(tenant), user)

    assert_receive {:release_settings_changed, ^tenant_id, _node}
  end

  defp reload(tenant) do
    Ash.get!(AlterneraProxy.Accounts.Tenant, tenant.id, authorize?: false)
  end
end
