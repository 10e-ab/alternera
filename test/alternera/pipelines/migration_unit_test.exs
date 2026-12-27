defmodule Alternera.Pipelines.MigrationUnitTest do
  @moduledoc """
  `Pipelines.MigrationUnit`: a migration's pipeline is out of what clients get
  (`Releases.live_pipelines/1`), and is not let go while it is enabled.
  """
  use Alternera.DataCase, async: true

  import Alternera.PipelineFactory, only: [insert_pipeline: 1]
  import Alternera.ReverseProxyTestHelpers, only: [create_reverse_site!: 2]
  import Alternera.TestHelpers, only: [create_tenant: 0]

  alias Alternera.MaskingFixtures
  alias Alternera.Pipelines.CallTargets
  alias Alternera.Pipelines.MigrationUnit
  alias Alternera.Pipelines.Releases
  alias Alternera.Repo
  alias Alternera.Testing.MigrationComparison
  alias Alternera.Testing.MigrationFinding

  setup do
    tenant = create_tenant()

    site =
      create_reverse_site!(tenant,
        hostname: "old-#{System.unique_integer([:positive])}.example.com",
        upstream_port: 9
      )

    pipeline = insert_pipeline(%{tenant_id: tenant.id, name: "Orders (new)", enabled: true})

    %{
      tenant: tenant,
      site: site,
      pipeline: pipeline,
      actor: MaskingFixtures.member(tenant, "developer", %{name: "Developer"})
    }
  end

  defp create_unit(ctx, attrs, actor \\ nil) do
    MigrationUnit
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(%{name: "Orders", site_ids: [ctx.site.id]}, attrs),
      actor: actor || ctx.actor,
      tenant: ctx.tenant.id
    )
    |> Ash.create()
  end

  defp change_unit(ctx, unit, attrs) do
    unit
    |> Ash.Changeset.for_update(:update, attrs, actor: ctx.actor, tenant: ctx.tenant.id)
    |> Ash.update()
  end

  defp change_site(ctx, unit, action, attrs) do
    %{sites: [site]} = Ash.load!(unit, :sites, actor: ctx.actor, tenant: ctx.tenant.id)

    site
    |> Ash.Changeset.for_update(action, attrs, actor: ctx.actor, tenant: ctx.tenant.id)
    |> Ash.update()
  end

  defp switch(pipeline, enabled) do
    pipeline
    |> Ash.Changeset.for_update(:update, %{enabled: enabled}, authorize?: false)
    |> Ash.update!()
  end

  defp live(ctx) do
    {:ok, pipelines} = Releases.live_pipelines(ctx.tenant.id)
    Enum.map(pipelines, & &1.name)
  end

  defp message({:error, error}), do: Exception.message(error)

  test "comparing goes on after the switch only where the old platform can be asked", ctx do
    methods = fn value, negate ->
      [%{"type" => "method", "value" => value, "negate" => negate}]
    end

    assert MigrationUnit.reads?(%{conditions: []})
    assert MigrationUnit.reads?(%{conditions: methods.(["POST", "get"], false)})
    assert MigrationUnit.reads?(%{conditions: methods.(["GET"], true)})
    refute MigrationUnit.reads?(%{conditions: methods.(["GET", "HEAD"], true)})
    refute MigrationUnit.reads?(%{conditions: methods.("PUT", false)})

    {:ok, unit} = create_unit(ctx, %{pipeline_id: ctx.pipeline.id})
    {:ok, _site} = change_site(ctx, unit, :compare, %{compare: true})
    assert {:ok, %{compare: true}} = change_site(ctx, unit, :answer, %{answers: :new})
    assert {:ok, %{compare: false}} = change_site(ctx, unit, :finish, %{done: true})
    assert message(change_site(ctx, unit, :compare, %{compare: true})) =~ "marked as done"

    # With no platform behind the site there is none to ask.
    ctx.site
    |> Ash.Changeset.for_update(
      :update,
      %{upstream_scheme: nil, upstream_host: nil, upstream_port: nil},
      authorize?: false
    )
    |> Ash.update!(tenant: ctx.tenant.id)

    {:ok, _site} = change_site(ctx, unit, :finish, %{done: false})
    assert message(change_site(ctx, unit, :compare, %{compare: true})) =~ "no old platform"
  end

  test "nor where clients have to sign in: their sign-in is not recorded", ctx do
    {:ok, unit} = create_unit(ctx, %{pipeline_id: ctx.pipeline.id})
    {:ok, _site} = change_site(ctx, unit, :compare, %{compare: true})
    Repo.query!("UPDATE reverse_sites SET sign_in = 'required'")
    assert {:ok, %{compare: false}} = change_site(ctx, unit, :answer, %{answers: :new})
    assert message(change_site(ctx, unit, :compare, %{compare: true})) =~ "sign in"
  end

  test "another pipeline starts over, and does not answer because the deleted one did", ctx do
    other = insert_pipeline(%{tenant_id: ctx.tenant.id, name: "Other", enabled: false})
    {:ok, unit} = create_unit(ctx, %{pipeline_id: ctx.pipeline.id})
    {:ok, site} = change_site(ctx, unit, :answer, %{answers: :new})
    at = DateTime.utc_now()

    for record <- [unit, site] do
      record
      |> Ash.Changeset.for_update(:compared, %{compared_at: at}, authorize?: false)
      |> Ash.update!(tenant: ctx.tenant.id)
    end

    MigrationFinding
    |> Ash.Changeset.for_create(
      :found,
      %{
        unit_id: unit.id,
        key: "k",
        outcome: :different,
        where: "answer",
        part: "body",
        last_seen_at: at
      },
      authorize?: false,
      tenant: ctx.tenant.id
    )
    |> Ash.create!()

    Ash.destroy!(ctx.pipeline, authorize?: false, tenant: ctx.tenant.id)
    unit = Ash.reload!(unit, authorize?: false, tenant: ctx.tenant.id)
    assert unit.pipeline_id == nil

    {:ok, unit} = change_unit(ctx, unit, %{pipeline_id: other.id})
    assert unit.compared_at == nil
    [site] = Ash.load!(unit, :sites, actor: ctx.actor, tenant: ctx.tenant.id).sites
    assert %{answers: :old, compared_at: nil, compared_ids: []} = site
    assert {:ok, []} = MigrationComparison.findings(unit, ctx.actor)

    switch(other, true)
    refute "Other" in live(ctx)
  end

  test "a unit's pipeline is kept from clients until it is made to answer", ctx do
    insert_pipeline(%{tenant_id: ctx.tenant.id, name: "Other", enabled: true})
    assert Enum.sort(live(ctx)) == ["Orders (new)", "Other"]

    # Recording needs no pipeline and holds none.
    {:ok, unit} = create_unit(ctx, %{conditions: [%{"type" => "method", "value" => "post"}]})
    assert length(live(ctx)) == 2

    {:ok, unit} = change_unit(ctx, unit, %{pipeline_id: ctx.pipeline.id})
    assert live(ctx) == ["Other"]
    {:ok, _site} = change_site(ctx, unit, :compare, %{compare: true})
    assert live(ctx) == ["Other"]

    assert message(change_site(ctx, unit, :finish, %{done: true})) =~ "old platform still answers"

    # The old platform cannot be asked again to do what the pipeline did.
    assert {:ok, %{compare: false}} = change_site(ctx, unit, :answer, %{answers: :new})
    assert Enum.sort(live(ctx)) == ["Orders (new)", "Other"]
    assert message(change_site(ctx, unit, :compare, %{compare: true})) =~ "each request twice"

    # Done is a mark, and goes when the old platform answers again.
    assert {:ok, %{done: true}} = change_site(ctx, unit, :finish, %{done: true})
    assert Enum.sort(live(ctx)) == ["Orders (new)", "Other"]
    assert {:ok, %{done: false}} = change_site(ctx, unit, :answer, %{answers: :old})
    assert {:ok, %{done: false}} = change_site(ctx, unit, :answer, %{answers: :new})

    {:ok, _site} = change_site(ctx, unit, :answer, %{answers: :old})
    assert live(ctx) == ["Other"]
  end

  test "a pipeline that is off does not answer", ctx do
    switch(ctx.pipeline, false)
    {:ok, unit} = create_unit(ctx, %{pipeline_id: ctx.pipeline.id})
    assert message(change_site(ctx, unit, :answer, %{answers: :new})) =~ "switch the pipeline"
  end

  test "a unit whose pipeline answers everywhere can go, and the pipeline stays", ctx do
    {:ok, unit} = create_unit(ctx, %{pipeline_id: ctx.pipeline.id})
    {:ok, _site} = change_site(ctx, unit, :answer, %{answers: :new})
    assert message(change_unit(ctx, unit, %{pipeline_id: nil})) =~ "switch back"
    assert :ok = Ash.destroy(unit, actor: ctx.actor, tenant: ctx.tenant.id)
    assert live(ctx) == ["Orders (new)"]
  end

  test "a trigger or a Call step no longer finds the pipeline, on a list already read", ctx do
    id = to_string(ctx.pipeline.id)
    assert CallTargets.served?(ctx.tenant.id, id)
    {:ok, _unit} = create_unit(ctx, %{pipeline_id: ctx.pipeline.id})
    refute CallTargets.served?(ctx.tenant.id, id)
  end

  test "an enabled pipeline is not let go, by deleting the unit or giving it another", ctx do
    other = insert_pipeline(%{tenant_id: ctx.tenant.id, name: "Other", enabled: true})
    {:ok, unit} = create_unit(ctx, %{pipeline_id: ctx.pipeline.id})
    assert message(change_unit(ctx, unit, %{pipeline_id: nil})) =~ "switch the pipeline"
    assert message(change_unit(ctx, unit, %{pipeline_id: other.id})) =~ "switch the pipeline"
    destroy = &Ash.destroy(&1, actor: ctx.actor, tenant: ctx.tenant.id)
    assert message(destroy.(unit)) =~ "switch the pipeline Orders (new) off first"

    switch(ctx.pipeline, false)
    assert :ok = destroy.(unit)
    assert live(ctx) == ["Other"]
  end

  test "a site in a migration is not deleted, and keeps its environment", ctx do
    {:ok, unit} = create_unit(ctx, %{pipeline_id: ctx.pipeline.id})
    refused = Ash.destroy(ctx.site, authorize?: false, tenant: ctx.tenant.id)
    assert message(refused) =~ "is in the migration Orders"

    switch(ctx.pipeline, false)
    :ok = Ash.destroy(unit, actor: ctx.actor, tenant: ctx.tenant.id)
    assert :ok = Ash.destroy(ctx.site, authorize?: false, tenant: ctx.tenant.id)
  end

  test "a pipeline that another one calls is not taken", ctx do
    insert_pipeline(%{
      tenant_id: ctx.tenant.id,
      name: "Caller",
      implementation: [
        %{
          "id" => "call",
          "plugin" => "call",
          "settings" => %{"pipeline_id" => ctx.pipeline.id}
        }
      ]
    })

    assert message(create_unit(ctx, %{pipeline_id: ctx.pipeline.id})) =~ "is called by Caller"
  end

  test "what a unit needs", ctx do
    assert message(create_unit(ctx, %{site_ids: []})) =~ "choose the site"
    {:ok, bare} = create_unit(ctx, %{name: "Bare"})
    assert message(change_site(ctx, bare, :compare, %{compare: true})) =~ "add the new pipeline"
    assert message(change_site(ctx, bare, :answer, %{answers: :new})) =~ "add the new pipeline"

    assert message(create_unit(ctx, %{conditions: [%{"value" => "x"}]})) =~
             "Invalid condition"

    elsewhere = insert_pipeline(%{tenant_id: create_tenant().id, name: "Elsewhere"})
    assert message(create_unit(ctx, %{pipeline_id: elsewhere.id})) =~ "does not exist"

    other_tenant = create_tenant()
    host = "other-#{System.unique_integer([:positive])}.example.com"
    site = create_reverse_site!(other_tenant, hostname: host, upstream_port: 9)
    assert message(create_unit(ctx, %{site_ids: [site.id]})) =~ "the site does not exist"

    viewer = MaskingFixtures.member(ctx.tenant, "log_viewer", %{name: "Viewer"})
    assert {:error, %Ash.Error.Forbidden{}} = create_unit(ctx, %{}, viewer)

    # A second site of the same environment.
    host = "second-#{System.unique_integer([:positive])}.example.com"
    second = create_reverse_site!(ctx.tenant, hostname: host, upstream_port: 9)

    assert message(create_unit(ctx, %{site_ids: [ctx.site.id, second.id]})) =~
             "are both in Live"

    {:ok, unit} = create_unit(ctx, %{pipeline_id: ctx.pipeline.id})

    assert {:error, %Ash.Error.Forbidden{}} =
             change_site(%{ctx | actor: viewer}, unit, :answer, %{answers: :new})

    assert message(create_unit(ctx, %{name: "Two", pipeline_id: ctx.pipeline.id})) =~
             "has this pipeline"
  end
end
