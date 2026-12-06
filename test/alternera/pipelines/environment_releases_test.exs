defmodule Alternera.Pipelines.EnvironmentReleasesTest do
  @moduledoc """
  Each named environment serves its own pipelines
  (`Pipelines.EnvironmentReleases`, `Pipelines.Engine`): one that takes
  releases serves the default environment's until a release is made live
  in it, then that release's set; one that follows saves serves what is
  saved; a request in no environment, or without the licence, gets the
  tenant's live list, but for one in the built-in Saved environment, which
  follows saves either way. A Call step finds its callee in the same set.

  async: false — the licence is overridden for the whole node.
  """
  use Alternera.DataCase, async: false

  import Alternera.TestHelpers

  alias Alternera.Licensing
  alias Alternera.Licensing.FeatureNotLicensed
  alias Alternera.Pipelines.Engine
  alias Alternera.Pipelines.EnvironmentReleases
  alias Alternera.Pipelines.EnvironmentSettings
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.ReleaseApi
  alias Alternera.Pipelines.Releases
  alias Alternera.SettingsCache
  alias Alternera.Testing.Environment

  @host "environments.example.com"

  setup do
    licence(true)
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    on_exit(fn ->
      Licensing.delete_test_override(:features)
      EnvironmentSettings.clear()
    end)

    pipeline = create!(tenant, user, "Orders")

    ctx = %{tenant: tenant, user: user, pipeline: pipeline}

    %{
      tenant: tenant,
      user: user,
      pipeline: pipeline,
      qa: environment!(ctx, "QA", :releases),
      dev: environment!(ctx, "Dev", :saves)
    }
  end

  defp licence(enabled?) do
    Licensing.put_test_override(
      :features,
      Map.merge(Map.new(Licensing.configured_features()), %{environments: enabled?})
    )
  end

  defp environment!(ctx, name, source) do
    Environment
    |> Ash.Changeset.for_create(:create, %{name: name, source: source}, tenant: ctx.tenant.id)
    |> Ash.create!(authorize?: false)
  end

  defp create!(tenant, user, name, attrs \\ %{}) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: name,
          host_pattern: @host,
          priority: 100,
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        attrs
      ),
      tenant: tenant.id,
      actor: user
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp update!(pipeline, attrs, ctx) do
    pipeline
    |> Ash.Changeset.for_update(:update, attrs, tenant: ctx.tenant.id, actor: ctx.user)
    |> Ash.update!(tenant: ctx.tenant.id)
  end

  defp ready!(ctx, opts \\ []) do
    {:ok, release} = Releases.create(ctx.tenant.id, ctx.user, opts)
    release
  end

  defp request(ctx, environment) do
    %{
      method: "GET",
      host: @host,
      path: "/",
      url: "http://#{@host}/",
      query_string: nil,
      headers: %{},
      tenant_id: ctx.tenant.id,
      auth_info: environment && %{environment_id: environment.id}
    }
  end

  # Which revision of each pipeline ran for a request in `environment`.
  defp served(ctx, environment) do
    {:ok, _tracked, applied} = Engine.apply_pipelines(request(ctx, environment), ctx.tenant.id)
    Map.new(applied, &{&1.id, &1.revision})
  end

  test "a release made live in an environment is what it serves, and only there", ctx do
    release = ready!(ctx)
    updated = update!(ctx.pipeline, %{priority: 50}, ctx)
    id = ctx.pipeline.id

    # No release in QA yet: it serves what the default serves (release
    # control is off, so that is what is saved).
    assert served(ctx, ctx.qa) == %{id => updated.revision}

    assert {:ok, activation} =
             EnvironmentReleases.activate(ctx.tenant.id, release.id, ctx.qa.id, ctx.user)

    assert activation.items == %{id => 1}
    assert activation.activated_by_id == ctx.user.id

    assert served(ctx, ctx.qa) == %{id => 1}
    assert served(ctx, nil) == %{id => updated.revision}
    assert served(ctx, ctx.dev) == %{id => updated.revision}

    # The release is still ready: the default environment did not take it.
    assert {:ok, %{activated_at: nil}} = Releases.get(ctx.tenant.id, release.id, ctx.user)
  end

  test "a later release goes over the set, and going back restores it", ctx do
    first = ready!(ctx)
    other = create!(ctx.tenant, ctx.user, "Payments")
    {:ok, _} = EnvironmentReleases.activate(ctx.tenant.id, first.id, ctx.qa.id, ctx.user)

    updated = update!(ctx.pipeline, %{priority: 60}, ctx)
    second = ready!(ctx, pipeline_ids: [ctx.pipeline.id])

    {:ok, activation} =
      EnvironmentReleases.activate(ctx.tenant.id, second.id, ctx.qa.id, ctx.user)

    # The first release's Payments stays: the second holds Orders alone.
    assert activation.items == %{ctx.pipeline.id => updated.revision, other.id => 1}

    {:ok, back} = EnvironmentReleases.roll_back(ctx.tenant.id, first.id, ctx.qa.id, ctx.user)
    assert back.items == %{ctx.pipeline.id => 1, other.id => 1}
    # Orders runs first on the host and ends the cascade.
    assert served(ctx, ctx.qa) == %{ctx.pipeline.id => 1}

    assert {:error, :never_active_here} =
             EnvironmentReleases.roll_back(
               ctx.tenant.id,
               ready!(ctx).id,
               ctx.qa.id,
               ctx.user
             )
  end

  test "going back keeps the earlier cutoff and leaves out pipelines deleted since", ctx do
    other = create!(ctx.tenant, ctx.user, "Payments")
    first = ready!(ctx)
    {:ok, earlier} = EnvironmentReleases.activate(ctx.tenant.id, first.id, ctx.qa.id, ctx.user)
    assert earlier.items == %{ctx.pipeline.id => 1, other.id => 1}

    update!(ctx.pipeline, %{priority: 40}, ctx)
    second = ready!(ctx, pipeline_ids: [ctx.pipeline.id])
    {:ok, _} = EnvironmentReleases.activate(ctx.tenant.id, second.id, ctx.qa.id, ctx.user)

    Ash.destroy!(other, actor: ctx.user, tenant: ctx.tenant.id)

    {:ok, back} = EnvironmentReleases.roll_back(ctx.tenant.id, first.id, ctx.qa.id, ctx.user)
    assert back.items == %{ctx.pipeline.id => 1}
    assert back.api_releases_as_of == earlier.api_releases_as_of
    assert back.api_versions == earlier.api_versions
  end

  test "a remote environment takes a release whose variables are not set here", ctx do
    create!(ctx.tenant, ctx.user, "Calls out", %{
      before: [
        %{
          "id" => "set-header",
          "plugin" => "rewrite",
          "settings" => %{
            "rewrites" => [%{"type" => "headers", "set" => %{"X-Region" => "{{REGION}}"}}]
          }
        }
      ]
    })

    release = ready!(ctx)

    assert {:error, {:missing_variables, [%{name: "REGION"}]}} =
             EnvironmentReleases.activate(ctx.tenant.id, release.id, ctx.qa.id, ctx.user)

    # Its variables are on its own installation, which checks them.
    prod =
      Environment
      |> Ash.Changeset.for_create(
        :create,
        %{name: "Prod", source: :releases, location: :remote, git_branch: "release/prod"},
        tenant: ctx.tenant.id
      )
      |> Ash.create!(authorize?: false)

    assert {:ok, _activation} =
             EnvironmentReleases.activate(ctx.tenant.id, release.id, prod.id, ctx.user)
  end

  test "a release made live in an environment cannot be deleted", ctx do
    live = ready!(ctx)
    other = ready!(ctx)
    {:ok, _} = EnvironmentReleases.activate(ctx.tenant.id, live.id, ctx.qa.id, ctx.user)

    assert {:error, error} = Releases.discard(ctx.tenant, live.id, ctx.user)
    assert Exception.message(error) =~ "made live in an environment"
    assert {:ok, _still} = Releases.get(ctx.tenant.id, live.id, ctx.user)
    assert served(ctx, ctx.qa) == %{ctx.pipeline.id => 1}

    assert :ok = Releases.discard(ctx.tenant, other.id, ctx.user)
  end

  test "an environment that follows saves serves each save, kept between requests", ctx do
    assert served(ctx, ctx.dev) == %{ctx.pipeline.id => 1}
    assert served(ctx, ctx.dev) == %{ctx.pipeline.id => 1}

    updated = update!(ctx.pipeline, %{priority: 30}, ctx)
    assert served(ctx, ctx.dev) == %{ctx.pipeline.id => updated.revision}
  end

  test "an environment that follows saves takes no release", ctx do
    release = ready!(ctx)

    assert {:error, :not_releases} =
             EnvironmentReleases.activate(ctx.tenant.id, release.id, ctx.dev.id, ctx.user)
  end

  test "without the licence every request gets the tenant's live list", ctx do
    release = ready!(ctx)
    {:ok, _} = EnvironmentReleases.activate(ctx.tenant.id, release.id, ctx.qa.id, ctx.user)
    updated = update!(ctx.pipeline, %{priority: 70}, ctx)

    licence(false)
    assert served(ctx, ctx.qa) == %{ctx.pipeline.id => updated.revision}
  end

  test "without the licence no release is made live in or rolled back in an environment",
       ctx do
    release = ready!(ctx)
    {:ok, _} = EnvironmentReleases.activate(ctx.tenant.id, release.id, ctx.qa.id, ctx.user)

    licence(false)

    assert {:error, :not_licensed} =
             EnvironmentReleases.activate(ctx.tenant.id, release.id, ctx.qa.id, ctx.user)

    assert {:error, :not_licensed} =
             EnvironmentReleases.roll_back(ctx.tenant.id, release.id, ctx.qa.id, ctx.user)

    context = %{tenant: ctx.tenant.id, actor: ctx.user}

    # The API answers as every licence gate does: 403 `feature_not_licensed`.
    assert {:error, %FeatureNotLicensed{feature: :environments}} =
             ReleaseApi.activate(%{id: release.id, environment_id: ctx.qa.id}, context)

    assert {:error, %FeatureNotLicensed{feature: :environments}} =
             ReleaseApi.roll_back(%{id: release.id, environment_id: ctx.qa.id}, context)
  end

  test "without the licence a request in Saved still gets what is saved", ctx do
    {:ok, tenant} = Releases.turn_on(ctx.tenant, ctx.user)
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    {:ok, saved} = Environment.saved(ctx.tenant.id)
    updated = update!(ctx.pipeline, %{priority: 70}, ctx)

    licence(false)
    assert served(ctx, saved) == %{ctx.pipeline.id => updated.revision}
    # Live keeps the release turning control on made, of revision 1.
    assert served(ctx, nil) == %{ctx.pipeline.id => 1}
  end

  test "a Call step finds its callee in the environment's set", ctx do
    callee = create!(ctx.tenant, ctx.user, "Callee", %{host_pattern: "callee.internal"})
    release = ready!(ctx)
    update!(callee, %{priority: 10}, ctx)
    {:ok, _} = EnvironmentReleases.activate(ctx.tenant.id, release.id, ctx.qa.id, ctx.user)

    {:ok, tracked, _applied} = Engine.apply_pipelines(request(ctx, ctx.qa), ctx.tenant.id)
    assert %{revision: 1} = Map.fetch!(tracked.pipeline_call_targets, callee.id)

    {:ok, tracked, _applied} = Engine.apply_pipelines(request(ctx, ctx.dev), ctx.tenant.id)
    assert %{revision: 2} = Map.fetch!(tracked.pipeline_call_targets, callee.id)
  end

  test "the API makes a release live in an environment", ctx do
    release = ready!(ctx)
    context = %{tenant: ctx.tenant.id, actor: ctx.user}

    assert {:ok, view} =
             ReleaseApi.activate(%{id: release.id, environment_id: ctx.qa.id}, context)

    assert view.environment_id == ctx.qa.id
    assert view.environment_items == %{ctx.pipeline.id => 1}
    assert view.state == "ready"

    assert {:error, %{field: :environment_id}} =
             ReleaseApi.activate(%{id: release.id, environment_id: ctx.dev.id}, context)
  end
end
