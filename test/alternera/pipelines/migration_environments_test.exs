defmodule Alternera.Pipelines.MigrationEnvironmentsTest do
  @moduledoc """
  A migration says for each environment who answers (`Pipelines.MigrationSite`):
  its pipeline runs where it was made to answer and nowhere else, in an
  environment that follows saves, in one with a release of its own, and in one
  that still runs Live's list.

  async: false, since the licence is overridden for the whole node.
  """
  use Alternera.DataCase, async: false

  import Alternera.PipelineFactory, only: [insert_pipeline: 1]
  import Alternera.ReverseProxyTestHelpers, only: [create_reverse_site!: 2]
  import Alternera.TestHelpers

  alias Alternera.Licensing
  alias Alternera.MaskingFixtures
  alias Alternera.Pipelines.Engine
  alias Alternera.Pipelines.EnvironmentCompiles
  alias Alternera.Pipelines.EnvironmentReleases
  alias Alternera.Pipelines.EnvironmentSettings
  alias Alternera.Pipelines.MigrationUnit
  alias Alternera.Pipelines.Releases
  alias Alternera.Testing.Environment

  @host "migrations.example.com"

  setup do
    Licensing.put_test_override(
      :features,
      Map.merge(Map.new(Licensing.configured_features()), %{environments: true})
    )

    on_exit(fn ->
      Licensing.delete_test_override(:features)
      EnvironmentSettings.clear()
    end)

    tenant = create_tenant()

    ctx = %{
      tenant: tenant,
      actor: MaskingFixtures.member(tenant, "developer", %{name: "Developer"}),
      pipeline:
        insert_pipeline(%{
          tenant_id: tenant.id,
          name: "Orders (new)",
          host_pattern: @host,
          enabled: true
        })
    }

    Map.merge(ctx, %{
      live: nil,
      dev: environment!(ctx, "Dev", :saves),
      qa: environment!(ctx, "QA", :releases)
    })
  end

  defp environment!(ctx, name, source) do
    Environment
    |> Ash.Changeset.for_create(:create, %{name: name, source: source}, tenant: ctx.tenant.id)
    |> Ash.create!(authorize?: false)
  end

  defp site!(ctx, environment) do
    host = "old-#{System.unique_integer([:positive])}.example.com"
    site = create_reverse_site!(ctx.tenant, hostname: host, upstream_port: 9)

    site
    |> Ash.Changeset.for_update(:update, %{environment_id: environment && environment.id})
    |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)
  end

  defp unit!(ctx, sites) do
    MigrationUnit
    |> Ash.Changeset.for_create(
      :create,
      %{name: "Orders", pipeline_id: ctx.pipeline.id, site_ids: Enum.map(sites, & &1.id)},
      actor: ctx.actor,
      tenant: ctx.tenant.id
    )
    |> Ash.create!()
  end

  defp answer(ctx, unit, site, who) do
    unit
    |> Ash.load!(:sites, actor: ctx.actor, tenant: ctx.tenant.id)
    |> Map.fetch!(:sites)
    |> Enum.find(&(&1.reverse_site_id == site.id))
    |> Ash.Changeset.for_update(:answer, %{answers: who}, actor: ctx.actor, tenant: ctx.tenant.id)
    |> Ash.update()
  end

  defp runs?(ctx, environment, auth \\ %{}) do
    request = %{
      method: "GET",
      host: @host,
      path: "/",
      url: "http://#{@host}/",
      query_string: nil,
      headers: %{},
      tenant_id: ctx.tenant.id,
      auth_info: if(environment, do: Map.put(auth, :environment_id, environment.id), else: auth)
    }

    {:ok, _request, applied} = Engine.apply_pipelines(request, ctx.tenant.id)
    applied != []
  end

  test "Test can run the pipeline while Live stays with the old platform, and back", ctx do
    [dev, live] = [site!(ctx, ctx.dev), site!(ctx, nil)]
    assert runs?(ctx, ctx.dev) and runs?(ctx, nil)

    unit = unit!(ctx, [dev, live])
    refute runs?(ctx, ctx.dev) or runs?(ctx, nil)

    {:ok, _site} = answer(ctx, unit, dev, :new)
    assert runs?(ctx, ctx.dev)
    refute runs?(ctx, nil)

    {:ok, _site} = answer(ctx, unit, dev, :old)
    {:ok, _site} = answer(ctx, unit, live, :new)
    refute runs?(ctx, ctx.dev)
    assert runs?(ctx, nil)
  end

  test "a draft call runs the pipeline before it answers", ctx do
    unit!(ctx, [site!(ctx, ctx.dev), site!(ctx, nil)])

    saved = %{
      draft_call: %{kind: :saved, token_id: "token", name: "t", request_id: nil, reference: nil}
    }

    for environment <- [ctx.dev, nil] do
      refute runs?(ctx, environment)
      assert runs?(ctx, environment, saved)
    end
  end

  test "an environment that runs Live's list has its own answer, and else Live's", ctx do
    [qa, live] = [site!(ctx, ctx.qa), site!(ctx, nil)]
    unit = unit!(ctx, [live])
    # QA is not in the migration: it goes on running what Live runs.
    refute runs?(ctx, ctx.qa)

    {:ok, unit} =
      unit
      |> Ash.Changeset.for_update(:update, %{site_ids: [live.id, qa.id]},
        actor: ctx.actor,
        tenant: ctx.tenant.id
      )
      |> Ash.update()

    {:ok, _site} = answer(ctx, unit, qa, :new)
    assert runs?(ctx, ctx.qa)
    refute runs?(ctx, nil)

    {:ok, _site} = answer(ctx, unit, qa, :old)
    {:ok, _site} = answer(ctx, unit, live, :new)
    refute runs?(ctx, ctx.qa)
    assert runs?(ctx, nil)
  end

  test "an environment's release keeps the pipeline, and runs it once it answers", ctx do
    qa = site!(ctx, ctx.qa)
    {:ok, release} = Releases.create(ctx.tenant.id, ctx.actor, [])
    {:ok, _} = EnvironmentReleases.activate(ctx.tenant.id, release.id, ctx.qa.id, ctx.actor)
    assert runs?(ctx, ctx.qa)

    {:ok, active} = EnvironmentReleases.active(ctx.tenant.id, ctx.qa.id)
    {:ok, with_it} = EnvironmentCompiles.key(ctx.tenant.id, active)

    unit = unit!(ctx, [qa])
    refute runs?(ctx, ctx.qa)
    assert Map.has_key?(active.items, to_string(ctx.pipeline.id))
    # Another set, so not the module compiled with the pipeline in it.
    {:ok, without} = EnvironmentCompiles.key(ctx.tenant.id, active)
    assert without != with_it

    {:ok, _site} = answer(ctx, unit, qa, :new)
    assert runs?(ctx, ctx.qa)
    assert EnvironmentCompiles.key(ctx.tenant.id, active) == {:ok, with_it}
  end

  test "a pipeline the environment's release does not have cannot answer there", ctx do
    qa = site!(ctx, ctx.qa)
    {:ok, release} = Releases.create(ctx.tenant.id, ctx.actor, [])
    {:ok, _} = EnvironmentReleases.activate(ctx.tenant.id, release.id, ctx.qa.id, ctx.actor)
    later = insert_pipeline(%{tenant_id: ctx.tenant.id, name: "Later", enabled: true})
    unit = unit!(%{ctx | pipeline: later}, [qa])
    assert {:error, error} = answer(ctx, unit, qa, :new)
    assert Exception.message(error) =~ "make a release with Later live in QA first"
  end

  test "what would change who answers behind the migration's back is refused", ctx do
    dev = site!(ctx, ctx.dev)
    unit = unit!(ctx, [dev])

    move = Ash.Changeset.for_update(dev, :update, %{environment_id: nil})
    assert {:error, error} = Ash.update(move, authorize?: false, tenant: ctx.tenant.id)
    assert Exception.message(error) =~ "in the migration Orders"

    assert {:error, error} = Ash.destroy(ctx.dev, authorize?: false, tenant: ctx.tenant.id)
    assert Exception.message(error) =~ "in the migration Orders"

    without = fn unit ->
      live = site!(ctx, nil)

      unit
      |> Ash.Changeset.for_update(:update, %{site_ids: [live.id]},
        actor: ctx.actor,
        tenant: ctx.tenant.id
      )
      |> Ash.update()
    end

    assert {:error, error} = without.(unit)
    assert Exception.message(error) =~ "switch the pipeline Orders (new) off first"
    {:ok, _site} = answer(ctx, unit, dev, :new)
    assert {:error, error} = without.(unit)
    assert Exception.message(error) =~ "switch back there first"
  end
end
