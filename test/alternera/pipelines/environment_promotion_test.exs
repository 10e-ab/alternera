defmodule Alternera.Pipelines.EnvironmentPromotionTest do
  @moduledoc """
  What each environment runs (`EnvironmentReleases.overview/1`), in the
  tenant's order with the default environment last, and Promote: a
  release goes live in the next environment that takes releases after the
  furthest one it is live in, a pipeline in the next one after the
  environment it is promoted from.

  async: false — the licence is overridden for the whole node.
  """
  use Alternera.DataCase, async: false

  import Alternera.TestHelpers

  alias Alternera.Licensing
  alias Alternera.Pipelines.EnvironmentReleases
  alias Alternera.Pipelines.EnvironmentSettings
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.PipelineRelease
  alias Alternera.Pipelines.ReleaseApi
  alias Alternera.Pipelines.Releases
  alias Alternera.SettingsCache
  alias Alternera.TenantFeatures
  alias Alternera.Testing.Environment

  setup do
    licence(true)
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    on_exit(fn ->
      Licensing.delete_test_override(:features)
      EnvironmentSettings.clear()
    end)

    ctx = %{tenant: tenant, user: user}
    pipeline = create!(ctx, "Orders")
    {:ok, tenant} = Releases.turn_on(tenant, user)

    %{
      tenant: tenant,
      user: user,
      pipeline: pipeline,
      dev: environment!(ctx, "Dev", :saves),
      qa: environment!(ctx, "QA", :releases),
      staging: environment!(ctx, "Staging", :releases)
    }
  end

  defp licence(enabled?) do
    Licensing.put_test_override(
      :features,
      Map.merge(Map.new(Licensing.configured_features()), %{environments: enabled?})
    )
  end

  # A new environment goes last in the order.
  defp environment!(ctx, name, source) do
    Environment
    |> Ash.Changeset.for_create(:create, %{name: name, source: source}, tenant: ctx.tenant.id)
    |> Ash.create!(authorize?: false)
  end

  defp create!(ctx, name) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: ctx.tenant.id,
        name: name,
        host_pattern: "promote.example.com",
        priority: 100,
        implementation: [%{"id" => "upstream", "type" => "upstream"}]
      },
      tenant: ctx.tenant.id,
      actor: ctx.user
    )
    |> Ash.create!(tenant: ctx.tenant.id)
  end

  defp save!(ctx, pipeline) do
    pipeline
    |> Ash.Changeset.for_update(:update, %{description: "saved again"},
      tenant: ctx.tenant.id,
      actor: ctx.user
    )
    |> Ash.update!(tenant: ctx.tenant.id)
  end

  defp column(columns, key), do: Enum.find(columns, &(&1.key == key))

  test "lists the environments in order, the default one last as Live", ctx do
    {:ok, columns} = EnvironmentReleases.overview(ctx.tenant.id)

    # The built-in Saved environment first, as every tenant has it.
    assert Enum.map(columns, & &1.name) == ["Saved", "Dev", "QA", "Staging", "Live"]
    assert Enum.map(columns, & &1.source) == [:saves, :saves, :releases, :releases, :default]

    # Release control took what was served: the default one runs revision 1,
    # QA follows it until a release is made live there.
    live = column(columns, :default)
    assert live.items == %{ctx.pipeline.id => 1}
    assert %{follows_default: true, items: items} = column(columns, ctx.qa.id)
    assert items == live.items
  end

  test "a save shows in the environment that follows saves only", ctx do
    save!(ctx, ctx.pipeline)
    {:ok, columns} = EnvironmentReleases.overview(ctx.tenant.id)

    assert column(columns, ctx.dev.id).items == %{ctx.pipeline.id => 2}
    assert column(columns, ctx.qa.id).items == %{ctx.pipeline.id => 1}
    assert column(columns, :default).items == %{ctx.pipeline.id => 1}
  end

  test "without the licence only the default environment", ctx do
    licence(false)
    assert {:ok, [%{key: :default, name: "Live"}]} = EnvironmentReleases.overview(ctx.tenant.id)
  end

  test "promote walks a release along the order, skipping saves, to Live", ctx do
    save!(ctx, ctx.pipeline)
    {:ok, release} = Releases.create(ctx.tenant.id, ctx.user, pipeline_ids: [ctx.pipeline.id])

    assert {:ok, %{key: qa}} = EnvironmentReleases.promote(ctx.tenant, release.id, ctx.user)
    assert qa == ctx.qa.id

    {:ok, columns} = EnvironmentReleases.overview(ctx.tenant.id)
    assert %{release: %{id: id}, follows_default: false, items: items} = column(columns, qa)
    assert id == release.id
    assert items == %{ctx.pipeline.id => 2}
    assert column(columns, :default).items == %{ctx.pipeline.id => 1}

    assert {:ok, %{key: staging}} = EnvironmentReleases.promote(ctx.tenant, release.id, ctx.user)
    assert staging == ctx.staging.id

    assert {:ok, %{key: :default}} = EnvironmentReleases.promote(ctx.tenant, release.id, ctx.user)
    {:ok, columns} = EnvironmentReleases.overview(ctx.tenant.id)
    assert column(columns, :default).items == %{ctx.pipeline.id => 2}

    assert {:error, :no_next_environment} =
             EnvironmentReleases.promote(ctx.tenant, release.id, ctx.user)
  end

  test "promote to Live needs release control", ctx do
    {:ok, release} = Releases.create(ctx.tenant.id, ctx.user, pipeline_ids: [ctx.pipeline.id])

    {:ok, _activation} =
      EnvironmentReleases.activate(ctx.tenant.id, release.id, ctx.staging.id, ctx.user)

    {:ok, tenant} = Releases.turn_off(ctx.tenant, ctx.user)

    assert {:error, :release_control_off} =
             EnvironmentReleases.promote(tenant, release.id, ctx.user)
  end

  test "a pipeline is promoted from the environment it runs in to the next", ctx do
    save!(ctx, ctx.pipeline)

    assert {:ok, release, %{key: qa}} =
             EnvironmentReleases.promote_pipeline(
               ctx.tenant,
               ctx.pipeline.id,
               ctx.dev.id,
               ctx.user
             )

    assert qa == ctx.qa.id
    assert release.selection == %{ctx.pipeline.id => 2}

    {:ok, columns} = EnvironmentReleases.overview(ctx.tenant.id)
    assert column(columns, qa).items == %{ctx.pipeline.id => 2}

    assert {:error, :no_next_environment} =
             EnvironmentReleases.promote_pipeline(ctx.tenant, ctx.pipeline.id, :default, ctx.user)
  end

  test "with Releases off a pipeline is not promoted, and no release is left", ctx do
    save!(ctx, ctx.pipeline)
    {:ok, tenant} = Releases.turn_off(ctx.tenant, ctx.user)
    {:ok, tenant} = TenantFeatures.put(tenant, :releases, false, ctx.user)
    before = release_ids(ctx)

    assert {:error, %Ash.Error.Invalid{}} =
             EnvironmentReleases.promote_pipeline(tenant, ctx.pipeline.id, ctx.dev.id, ctx.user)

    assert release_ids(ctx) == before
  end

  test "without the licence an environment's release does not keep Releases on", ctx do
    {:ok, release} = Releases.create(ctx.tenant.id, ctx.user, pipeline_ids: [ctx.pipeline.id])
    {:ok, _} = EnvironmentReleases.activate(ctx.tenant.id, release.id, ctx.qa.id, ctx.user)
    {:ok, tenant} = Releases.turn_off(ctx.tenant, ctx.user)

    assert TenantFeatures.put(tenant, :releases, false, ctx.user) == {:error, :releases_in_use}

    licence(false)
    assert TenantFeatures.releases_in_use(tenant.id) == {:ok, nil}
    assert {:ok, _} = TenantFeatures.put(tenant, :releases, false, ctx.user)
  end

  defp release_ids(ctx) do
    PipelineRelease
    |> Ash.read!(authorize?: false, tenant: ctx.tenant.id)
    |> Enum.map(& &1.id)
    |> Enum.sort()
  end

  describe "the API" do
    test "promotes, rolls back in an environment and lists what each runs", ctx do
      save!(ctx, ctx.pipeline)
      {:ok, release} = Releases.create(ctx.tenant.id, ctx.user, pipeline_ids: [ctx.pipeline.id])
      context = %{tenant: ctx.tenant.id, actor: ctx.user}
      qa_id = ctx.qa.id

      assert {:ok, %{id: id, environment: %{id: ^qa_id, name: "QA"}}} =
               ReleaseApi.promote(%{id: release.id}, context)

      assert id == release.id

      assert {:ok, %{environments: environments}} = ReleaseApi.environments(%{}, context)
      assert Enum.map(environments, & &1.name) == ["Saved", "Dev", "QA", "Staging", "Live"]
      qa = Enum.find(environments, &(&1.id == qa_id))
      assert %{source: :releases, follows_default: false, release: %{id: ^id}} = qa
      assert qa.pipelines == %{ctx.pipeline.id => 2}
      assert %{id: nil, source: :default} = List.last(environments)

      {:ok, other} = Releases.create(ctx.tenant.id, ctx.user, pipeline_ids: [ctx.pipeline.id])
      {:ok, _} = EnvironmentReleases.activate(ctx.tenant.id, other.id, qa_id, ctx.user)

      assert {:ok, %{environment_id: ^qa_id}} =
               ReleaseApi.roll_back(%{id: release.id, environment_id: qa_id}, context)

      assert {:ok, columns} = EnvironmentReleases.overview(ctx.tenant.id)
      assert column(columns, qa_id).release.id == release.id
    end

    test "refusals name what to fix", ctx do
      {:ok, release} = Releases.create(ctx.tenant.id, ctx.user, pipeline_ids: [ctx.pipeline.id])
      context = %{tenant: ctx.tenant.id, actor: ctx.user}

      assert {:error, %{field: :environment_id}} =
               ReleaseApi.roll_back(%{id: release.id, environment_id: ctx.staging.id}, context)

      assert {:error, %{field: :environment_id}} =
               ReleaseApi.roll_back(%{id: release.id, environment_id: ctx.dev.id}, context)

      for _ <- 1..3, do: {:ok, _} = ReleaseApi.promote(%{id: release.id}, context)

      assert {:error, %{field: :id, message: message}} =
               ReleaseApi.promote(%{id: release.id}, context)

      assert message =~ "last environment"
    end
  end
end
