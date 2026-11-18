defmodule AlterneraProxy.Pipelines.OverLimitNoticesTest do
  @moduledoc """
  `Pipelines.OverLimitNotices`: a pipeline whose `over_limit` is `"warn"`
  counts each body over its number; the counts become one tenant
  notification per pipeline, refreshed rather than repeated, and the
  notification clears when the pipeline's live settings stop warning on
  the largest body: on a save, or under release control on the release's
  activation. Each test runs its own instance.
  """
  use AlterneraProxy.DataCase, async: true

  import ExUnit.CaptureLog

  alias AlterneraProxy.LogLevelHelpers
  alias AlterneraProxy.Monitoring.SystemNotifications
  alias AlterneraProxy.PipelineFactory
  alias AlterneraProxy.Pipelines.OverLimitNotices
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Releases
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxy.TestHelpers
  alias Ecto.Adapters.SQL.Sandbox

  setup do
    LogLevelHelpers.raise_module_level(OverLimitNotices, :warning)
    tenant = TestHelpers.create_tenant()
    name = :"over_limit_notices_#{System.unique_integer([:positive])}"
    pid = start_supervised!({OverLimitNotices, name: name, flush_ms: 3_600_000})
    Sandbox.allow(AlterneraProxy.Repo, self(), pid)

    pipeline =
      %{tenant_id: tenant.id, name: "warns", over_limit: "warn", body_max_bytes: 2_000_000}
      |> PipelineFactory.pipeline_attrs()
      |> then(
        &Ash.Changeset.for_create(Pipeline, :create, &1, authorize?: false, tenant: tenant.id)
      )
      |> Ash.create!(tenant: tenant.id)

    identity = %{tenant_id: tenant.id, pipeline_id: pipeline.id, pipeline_name: "warns"}
    {:ok, tenant: tenant, server: name, pipeline: pipeline, identity: identity}
  end

  defp notice(ctx),
    do:
      SystemNotifications.fetch_active(OverLimitNotices.reference(ctx.pipeline.id),
        tenant_id: ctx.tenant.id
      )

  test "counts become one notification with the count and the largest body", ctx do
    OverLimitNotices.note(ctx.identity, :request, 3_000_000, 2_000_000, ctx.server)
    OverLimitNotices.note(ctx.identity, :response, 5_000_000, 2_000_000, ctx.server)

    log = capture_log(fn -> OverLimitNotices.flush(ctx.server) end)

    assert log =~
             "pipeline warns ran its body steps on 2 request and response bodies over the 1.9 MiB body limit"

    notification = notice(ctx)
    assert notification.severity == :warning
    assert notification.tenant_id == ctx.tenant.id

    assert notification.message =~
             "on 2 bodies over the body limit in force for them (lately 1.9 MiB"

    assert notification.message =~ "the largest 4.8 MiB"
    assert notification.message =~ "Body limit to at least 5000000 bytes"
    assert %{"count" => 2, "largest_bytes" => 5_000_000} = notification.metadata
    assert notification.link == "/pipelines/#{ctx.pipeline.id}/flow"
  end

  test "a later minute adds to the count the notification carries", ctx do
    OverLimitNotices.note(ctx.identity, :request, 3_000_000, 2_000_000, ctx.server)
    capture_log(fn -> OverLimitNotices.flush(ctx.server) end)
    OverLimitNotices.note(ctx.identity, :request, 2_500_000, 2_000_000, ctx.server)
    capture_log(fn -> OverLimitNotices.flush(ctx.server) end)

    assert %{"count" => 2, "largest_bytes" => 3_000_000} = notice(ctx).metadata
  end

  test "a minute with nothing counted writes nothing", ctx do
    OverLimitNotices.flush(ctx.server)
    assert notice(ctx) == nil
  end

  test "a pipeline without a tenant or id is not counted", ctx do
    assert :ok =
             OverLimitNotices.note(
               %{tenant_id: nil, pipeline_id: nil},
               :request,
               1,
               0,
               ctx.server
             )

    OverLimitNotices.flush(ctx.server)
    assert notice(ctx) == nil
  end

  describe "saving the pipeline" do
    setup ctx do
      OverLimitNotices.note(ctx.identity, :request, 3_000_000, 2_000_000, ctx.server)
      capture_log(fn -> OverLimitNotices.flush(ctx.server) end)
      assert notice(ctx)
      :ok
    end

    defp save(ctx, attrs) do
      ctx.pipeline
      |> Ash.Changeset.for_update(:update, attrs, authorize?: false, tenant: ctx.tenant.id)
      |> Ash.update!(tenant: ctx.tenant.id, authorize?: false)
    end

    test "with a limit that takes the largest body clears the notification", ctx do
      save(ctx, %{body_max_bytes: 3_000_000})
      assert notice(ctx) == nil
    end

    test "with a limit of 0 clears it", ctx do
      save(ctx, %{body_max_bytes: 0})
      assert notice(ctx) == nil
    end

    test "with a limit still under the largest body keeps it", ctx do
      save(ctx, %{body_max_bytes: 2_500_000})
      assert notice(ctx)
    end

    test "without changing the limit keeps it", ctx do
      save(ctx, %{description: "renamed"})
      assert notice(ctx)
    end

    test "with Over the limit no longer Warn clears it", ctx do
      save(ctx, %{over_limit: "refuse"})
      assert notice(ctx) == nil
    end

    test "drops what this node counted and had not yet written", ctx do
      OverLimitNotices.note(ctx.identity, :request, 4_000_000, 2_000_000, ctx.server)
      save(ctx, %{body_max_bytes: 0})
      capture_log(fn -> OverLimitNotices.flush(ctx.server) end)

      assert notice(ctx) == nil
    end
  end

  test "saving with an empty limit clears it when the tenant's cap takes the largest body",
       ctx do
    OverLimitNotices.note(ctx.identity, :request, 500_000, 400_000, ctx.server)
    capture_log(fn -> OverLimitNotices.flush(ctx.server) end)

    ctx.pipeline
    |> Ash.Changeset.for_update(:update, %{body_max_bytes: nil},
      authorize?: false,
      tenant: ctx.tenant.id
    )
    |> Ash.update!(tenant: ctx.tenant.id, authorize?: false)

    assert notice(ctx) == nil
  end

  describe "under release control" do
    setup ctx do
      {:ok, _pid} = SettingsCache.start_test_instance(self())
      user = TestHelpers.create_user(%{current_tenant_id: ctx.tenant.id})
      SettingsCache.update_tenant_settings_sync(ctx.tenant.id, ctx.tenant)
      {:ok, _tenant} = Releases.turn_on(ctx.tenant, user)

      OverLimitNotices.note(ctx.identity, :request, 3_000_000, 2_000_000, ctx.server)
      capture_log(fn -> OverLimitNotices.flush(ctx.server) end)
      %{user: user}
    end

    test "a save is not live, so it keeps the notice", ctx do
      ctx.pipeline
      |> Ash.Changeset.for_update(:update, %{body_max_bytes: 0},
        tenant: ctx.tenant.id,
        actor: ctx.user
      )
      |> Ash.update!(tenant: ctx.tenant.id)

      assert notice(ctx)
    end

    test "activating a release that carries the raised limit clears it", ctx do
      saved =
        ctx.pipeline
        |> Ash.Changeset.for_update(:update, %{body_max_bytes: 0},
          tenant: ctx.tenant.id,
          actor: ctx.user
        )
        |> Ash.update!(tenant: ctx.tenant.id)

      OverLimitNotices.release_activated(ctx.tenant.id, %{saved.id => saved.revision})

      assert notice(ctx) == nil
    end

    test "activating a release that still warns on the body keeps it", ctx do
      OverLimitNotices.release_activated(ctx.tenant.id, %{
        ctx.pipeline.id => ctx.pipeline.revision
      })

      assert notice(ctx)
    end
  end
end
