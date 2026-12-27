defmodule Alternera.Pipelines.EnvironmentCompilesTest do
  @moduledoc """
  A named environment that takes releases runs its set compiled
  (`Pipelines.EnvironmentCompiles`, `Pipelines.Engine`): the compile is
  recorded on its newest activation, environments that run the same set
  share a version, the tenant's own compile status is left alone, and the
  pruner keeps every version an environment runs.

  async: false — the licence is overridden for the whole node.
  """
  use Alternera.DataCase, async: false

  import Alternera.TestHelpers

  require Ash.Query

  alias Alternera.CompiledVersionPruner
  alias Alternera.Licensing
  alias Alternera.Monitoring.SystemNotifications
  alias Alternera.Pipelines.CompilationSupervisor
  alias Alternera.Pipelines.CompiledModule
  alias Alternera.Pipelines.Engine
  alias Alternera.Pipelines.EnvironmentCompiles
  alias Alternera.Pipelines.EnvironmentReleases
  alias Alternera.Pipelines.EnvironmentSettings
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.ReleaseApi
  alias Alternera.Pipelines.Releases
  alias Alternera.Pipelines.Storage
  alias Alternera.Repo
  alias Alternera.SettingsCache
  alias Alternera.Testing.Environment
  alias Ecto.Adapters.SQL

  @host "environment-compiles.example.com"

  setup do
    licence(%{environments: true, compiled_pipelines: true})
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    on_exit(fn ->
      Licensing.delete_test_override(:features)
      EnvironmentSettings.clear()
    end)

    ctx = %{tenant: tenant, user: user}
    pipeline = create!(ctx, "Orders")

    Map.merge(ctx, %{
      pipeline: pipeline,
      qa: environment!(ctx, "QA"),
      prod: environment!(ctx, "Prod")
    })
  end

  defp licence(features) do
    Licensing.put_test_override(
      :features,
      Map.merge(Map.new(Licensing.configured_features()), features)
    )
  end

  defp environment!(ctx, name, compile? \\ true) do
    Environment
    |> Ash.Changeset.for_create(
      :create,
      %{name: name, source: :releases, compile_releases: compile?},
      tenant: ctx.tenant.id
    )
    |> Ash.create!(authorize?: false)
  end

  defp setting!(ctx, environment, compile?) do
    environment
    |> Ash.Changeset.for_update(:update, %{compile_releases: compile?}, tenant: ctx.tenant.id)
    |> Ash.update!(authorize?: false)
  end

  defp create!(ctx, name) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: ctx.tenant.id,
        name: name,
        host_pattern: @host,
        priority: 100,
        implementation: [%{"id" => "upstream", "type" => "upstream"}]
      },
      tenant: ctx.tenant.id,
      actor: ctx.user
    )
    |> Ash.create!(tenant: ctx.tenant.id)
  end

  defp update!(ctx, pipeline, attrs) do
    pipeline
    |> Ash.Changeset.for_update(:update, attrs, tenant: ctx.tenant.id, actor: ctx.user)
    |> Ash.update!(tenant: ctx.tenant.id)
  end

  defp ready!(ctx) do
    {:ok, release} = Releases.create(ctx.tenant.id, ctx.user, [])
    release
  end

  defp activate!(ctx, release, environment) do
    {:ok, activation} =
      EnvironmentReleases.activate(ctx.tenant.id, release.id, environment.id, ctx.user)

    activation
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
      auth_info: %{environment_id: environment.id}
    }
  end

  defp run(ctx, environment) do
    {:ok, tracked, applied} = Engine.apply_pipelines(request(ctx, environment), ctx.tenant.id)
    {tracked, applied}
  end

  defp module_versions(ctx) do
    CompiledModule
    |> Ash.Query.filter(tenant_id == ^ctx.tenant.id)
    |> Ash.Query.select([:version, :metadata])
    |> Ash.read!(authorize?: false, tenant: ctx.tenant.id)
    |> Enum.map(& &1.version)
    |> Enum.sort()
  end

  defp newest(ctx, environment) do
    {:ok, active} = EnvironmentReleases.active(ctx.tenant.id, environment.id)
    active.activation
  end

  test "an environment's set compiles, is recorded on its activation and runs compiled", ctx do
    release = ready!(ctx)
    activate!(ctx, release, ctx.qa)

    # Until the compile: interpreted.
    {tracked, [applied]} = run(ctx, ctx.qa)
    assert tracked.pipeline_evaluation_mode != :compiled
    assert applied.id == ctx.pipeline.id

    assert {:ok, version} = EnvironmentCompiles.compile(ctx.tenant.id, ctx.qa.id)

    assert %{compile_state: :compiled, compiled_version: ^version, compile_error: nil} =
             newest(ctx, ctx.qa)

    {tracked, [applied]} = run(ctx, ctx.qa)
    assert tracked.pipeline_evaluation_mode == :compiled
    assert tracked.compiled_pipelines_version == version
    assert applied.id == ctx.pipeline.id
    assert applied.revision == 1

    # The version is kept with its share key and is not the tenant's: its
    # status neither lists nor activates it.
    assert [%{metadata: metadata}] =
             CompiledModule
             |> Ash.Query.filter(tenant_id == ^ctx.tenant.id and version == ^version)
             |> Ash.read!(authorize?: false, tenant: ctx.tenant.id)

    assert is_binary(metadata["share_key"])
    assert metadata["environment_id"] == ctx.qa.id

    case Storage.get_compilation_status(ctx.tenant.id) do
      {:ok, status} ->
        assert status.active_version == nil
        refute version in (status.available_versions || [])

      {:error, :not_found} ->
        :ok
    end
  end

  test "the compiled module runs the release's revision, not what is saved since", ctx do
    release = ready!(ctx)
    activate!(ctx, release, ctx.qa)
    update!(ctx, ctx.pipeline, %{priority: 50})

    assert {:ok, _version} = EnvironmentCompiles.compile(ctx.tenant.id, ctx.qa.id)

    {tracked, [applied]} = run(ctx, ctx.qa)
    assert tracked.pipeline_evaluation_mode == :compiled
    assert applied.revision == 1
  end

  test "a compiled run's Call steps find their callees in the environment's set", ctx do
    callee =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: ctx.tenant.id,
          name: "Callee",
          host_pattern: "callee.internal",
          priority: 100,
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        tenant: ctx.tenant.id,
        actor: ctx.user
      )
      |> Ash.create!(tenant: ctx.tenant.id)

    release = ready!(ctx)
    update!(ctx, callee, %{priority: 10})
    activate!(ctx, release, ctx.qa)
    assert {:ok, _version} = EnvironmentCompiles.compile(ctx.tenant.id, ctx.qa.id)

    {tracked, [applied]} = run(ctx, ctx.qa)
    assert tracked.pipeline_evaluation_mode == :compiled
    assert %{revision: 1} = Map.fetch!(tracked.pipeline_call_targets, callee.id)
    # The phase checks, which get no request, find the same ones.
    assert %{revision: 1} = Map.fetch!(applied.callees.targets, callee.id)
  end

  test "environments running the same set share one version", ctx do
    release = ready!(ctx)
    activate!(ctx, release, ctx.qa)
    assert {:ok, version} = EnvironmentCompiles.compile(ctx.tenant.id, ctx.qa.id)

    activate!(ctx, release, ctx.prod)
    assert {:ok, ^version} = EnvironmentCompiles.compile(ctx.tenant.id, ctx.prod.id)

    assert module_versions(ctx) == [version]

    {tracked, _applied} = run(ctx, ctx.prod)
    assert tracked.compiled_pipelines_version == version

    # The overview says so, and so does the API.
    {:ok, columns} = EnvironmentReleases.overview(ctx.tenant.id)

    assert %{compile: %{state: :compiled, version: ^version}} =
             Enum.find(columns, &(&1.key == ctx.prod.id))

    assert {:ok, %{environments: environments}} =
             ReleaseApi.environments(%{}, %{tenant: ctx.tenant.id, actor: ctx.user})

    assert %{compile: %{state: :compiled, version: ^version}} =
             Enum.find(environments, &(&1.id == ctx.prod.id))
  end

  test "a new activation runs interpreted until compiled, and going back reuses its version",
       ctx do
    first = ready!(ctx)
    activate!(ctx, first, ctx.qa)
    assert {:ok, first_version} = EnvironmentCompiles.compile(ctx.tenant.id, ctx.qa.id)

    update!(ctx, ctx.pipeline, %{priority: 50})
    second = ready!(ctx)
    activate!(ctx, second, ctx.qa)

    assert %{compile_state: nil} = newest(ctx, ctx.qa)
    {tracked, [applied]} = run(ctx, ctx.qa)
    assert tracked.pipeline_evaluation_mode != :compiled
    assert applied.revision == 2

    assert {:ok, second_version} = EnvironmentCompiles.compile(ctx.tenant.id, ctx.qa.id)
    assert second_version != first_version

    assert {:ok, _activation} =
             EnvironmentReleases.roll_back(ctx.tenant.id, first.id, ctx.qa.id, ctx.user)

    assert {:ok, ^first_version} = EnvironmentCompiles.compile(ctx.tenant.id, ctx.qa.id)

    {tracked, [applied]} = run(ctx, ctx.qa)
    assert tracked.compiled_pipelines_version == first_version
    assert applied.revision == 1
  end

  # SQL on the environment's newest activation, as a stopped node or a
  # broken set would leave it.
  defp set_newest!(ctx, environment, assignments, params \\ []) do
    activation = newest(ctx, environment)

    SQL.query!(
      Repo,
      "UPDATE pipeline_release_activations SET #{assignments} WHERE id = $1",
      [Ecto.UUID.dump!(activation.id) | params]
    )
  end

  defp module_sql!(ctx, statement, version) do
    SQL.query!(
      Repo,
      statement <> " WHERE tenant_id = $1 AND version = $2",
      [Ecto.UUID.dump!(ctx.tenant.id), version]
    )
  end

  defp notice(ctx, environment) do
    SystemNotifications.fetch_active(EnvironmentCompiles.notice_reference(environment.id),
      tenant_id: ctx.tenant.id,
      category: :system
    )
  end

  test "a failed compile is recorded and noticed, and the next good one clears it", ctx do
    release = ready!(ctx)
    activate!(ctx, release, ctx.qa)
    items = newest(ctx, ctx.qa).items

    set_newest!(ctx, ctx.qa, "items = $2", [%{Ecto.UUID.generate() => 1}])
    assert {:error, :unread} = EnvironmentCompiles.compile(ctx.tenant.id, ctx.qa.id)

    assert %{compile_state: :failed, compiled_version: nil, compile_error: error} =
             newest(ctx, ctx.qa)

    assert error =~ "could not be read"
    assert %{severity: :warning} = notice(ctx, ctx.qa)

    {tracked, _applied} = run(ctx, ctx.qa)
    assert tracked.pipeline_evaluation_mode != :compiled

    set_newest!(ctx, ctx.qa, "items = $2", [items])
    assert {:ok, version} = EnvironmentCompiles.compile(ctx.tenant.id, ctx.qa.id)
    assert %{compile_state: :compiled, compiled_version: ^version} = newest(ctx, ctx.qa)
    assert notice(ctx, ctx.qa) == nil
  end

  describe "in the background" do
    setup do
      Application.put_env(:alternera, :environment_compiles, true)
      on_exit(fn -> Application.put_env(:alternera, :environment_compiles, false) end)
    end

    test "an activation starts the compile of its set", ctx do
      assert EnvironmentCompiles.background?()
      release = ready!(ctx)
      activate!(ctx, release, ctx.qa)

      assert Enum.any?(1..100, fn _ ->
               newest(ctx, ctx.qa).compile_state == :compiled or
                 (Process.sleep(100) && false)
             end)

      # The compile holds the environment's lock to its end: taking it
      # waits for the task, so nothing it writes outlives the test.
      :global.trans({{EnvironmentCompiles, ctx.tenant.id, ctx.qa.id}, self()}, fn -> :ok end)

      {tracked, _applied} = run(ctx, ctx.qa)
      assert tracked.pipeline_evaluation_mode == :compiled
    end

    test "turning compile on compiles what the environment runs now", ctx do
      stage = environment!(ctx, "Stage", false)
      activate!(ctx, ready!(ctx), stage)
      assert %{compile_state: nil} = newest(ctx, stage)

      setting!(ctx, stage, true)

      assert Enum.any?(1..100, fn _ ->
               newest(ctx, stage).compile_state == :compiled or
                 (Process.sleep(100) && false)
             end)

      :global.trans({{EnvironmentCompiles, ctx.tenant.id, stage.id}, self()}, fn -> :ok end)
    end
  end

  describe "the environment's compile setting" do
    test "off, the default, a release made live runs interpreted", ctx do
      stage = environment!(ctx, "Stage", false)
      refute stage.compile_releases
      activate!(ctx, ready!(ctx), stage)

      assert :off = EnvironmentCompiles.compile(ctx.tenant.id, stage.id)
      assert {:ok, 0} = EnvironmentCompiles.recover(ctx.tenant.id)
      assert %{compile_state: nil} = newest(ctx, stage)

      {tracked, [_applied]} = run(ctx, stage)
      assert tracked.pipeline_evaluation_mode != :compiled
    end

    test "turned off, the environment runs interpreted at once", ctx do
      activate!(ctx, ready!(ctx), ctx.qa)
      assert {:ok, _version} = EnvironmentCompiles.compile(ctx.tenant.id, ctx.qa.id)
      {tracked, _applied} = run(ctx, ctx.qa)
      assert tracked.pipeline_evaluation_mode == :compiled

      qa = setting!(ctx, ctx.qa, false)
      assert %{compile_state: nil, compiled_version: nil} = newest(ctx, qa)
      {tracked, _applied} = run(ctx, qa)
      assert tracked.pipeline_evaluation_mode != :compiled

      # Nothing compiles it again, on its own or by hand.
      assert {:ok, 0} = EnvironmentCompiles.recover(ctx.tenant.id)
      assert :off = EnvironmentCompiles.compile(ctx.tenant.id, qa.id)

      # Turned on again: compiled (in the background, by hand here).
      setting!(ctx, qa, true)
      assert {:ok, _version} = EnvironmentCompiles.compile(ctx.tenant.id, qa.id)
    end

    test "a remote environment cannot compile: its traffic runs elsewhere", ctx do
      assert {:error, error} =
               Environment
               |> Ash.Changeset.for_create(
                 :create,
                 %{
                   name: "Remote",
                   source: :releases,
                   location: :remote,
                   git_branch: "release/remote",
                   compile_releases: true
                 },
                 tenant: ctx.tenant.id
               )
               |> Ash.create(authorize?: false)

      assert Exception.message(error) =~ "a remote one's traffic runs elsewhere"
    end
  end

  describe "recover/1 compiles again what was left undone" do
    test "a set activated before the licence allowed compiles", ctx do
      licence(%{environments: true, compiled_pipelines: false})
      activate!(ctx, ready!(ctx), ctx.qa)
      assert {:ok, 0} = EnvironmentCompiles.recover(ctx.tenant.id)

      licence(%{environments: true, compiled_pipelines: true})
      assert {:ok, 1} = EnvironmentCompiles.recover(ctx.tenant.id)
      assert %{compile_state: :compiled} = newest(ctx, ctx.qa)
      assert {:ok, 0} = EnvironmentCompiles.recover(ctx.tenant.id)
    end

    test "a compile a stopped node left marked compiling", ctx do
      activate!(ctx, ready!(ctx), ctx.qa)
      assert {:ok, version} = EnvironmentCompiles.compile(ctx.tenant.id, ctx.qa.id)
      set_newest!(ctx, ctx.qa, "compile_state = 'compiling', compiled_version = NULL")

      assert {:ok, 1} = EnvironmentCompiles.recover(ctx.tenant.id)
      assert %{compile_state: :compiled, compiled_version: ^version} = newest(ctx, ctx.qa)
    end

    test "but not one a compile is running now", ctx do
      activate!(ctx, ready!(ctx), ctx.qa)
      set_newest!(ctx, ctx.qa, "compile_state = 'compiling'")
      test = self()

      holder =
        spawn(fn ->
          :global.set_lock({{EnvironmentCompiles, ctx.tenant.id, ctx.qa.id}, self()})
          send(test, :locked)
          receive do: (:release -> :ok)
        end)

      assert_receive :locked
      assert {:ok, 0} = EnvironmentCompiles.recover(ctx.tenant.id)
      assert %{compile_state: :compiling} = newest(ctx, ctx.qa)
      send(holder, :release)
    end

    test "a version that is gone", ctx do
      activate!(ctx, ready!(ctx), ctx.qa)
      assert {:ok, version} = EnvironmentCompiles.compile(ctx.tenant.id, ctx.qa.id)
      module_sql!(ctx, "DELETE FROM compiled_pipeline_modules", version)

      assert module_versions(ctx) == []

      # Built again; with no row left, the numbering may take the same one.
      assert {:ok, 1} = EnvironmentCompiles.recover(ctx.tenant.id)
      assert %{compile_state: :compiled, compiled_version: rebuilt} = newest(ctx, ctx.qa)
      assert module_versions(ctx) == [rebuilt]
    end

    test "a version built under other matching semantics", ctx do
      activate!(ctx, ready!(ctx), ctx.qa)
      assert {:ok, version} = EnvironmentCompiles.compile(ctx.tenant.id, ctx.qa.id)

      module_sql!(
        ctx,
        "UPDATE compiled_pipeline_modules SET metadata = " <>
          "jsonb_set(metadata, '{semantics_version}', '0') || '{\"share_key\": \"old\"}'",
        version
      )

      assert {:ok, 1} = EnvironmentCompiles.recover(ctx.tenant.id)
      assert %{compile_state: :compiled, compiled_version: rebuilt} = newest(ctx, ctx.qa)
      assert rebuilt != version

      {tracked, _applied} = run(ctx, ctx.qa)
      assert tracked.compiled_pipelines_version == rebuilt
    end
  end

  test "the pruner keeps the versions environments run", ctx do
    first = ready!(ctx)
    activate!(ctx, first, ctx.qa)
    assert {:ok, qa_version} = EnvironmentCompiles.compile(ctx.tenant.id, ctx.qa.id)

    # Prod first runs a set it leaves, then one it keeps: the newest.
    update!(ctx, ctx.pipeline, %{priority: 50})
    left = ready!(ctx)
    activate!(ctx, left, ctx.prod)
    assert {:ok, left_version} = EnvironmentCompiles.compile(ctx.tenant.id, ctx.prod.id)

    update!(ctx, ctx.pipeline, %{priority: 40})
    kept = ready!(ctx)
    activate!(ctx, kept, ctx.prod)
    assert {:ok, prod_version} = EnvironmentCompiles.compile(ctx.tenant.id, ctx.prod.id)

    assert {:ok, 1} = CompiledVersionPruner.prune_pipelines(ctx.tenant.id, 1)

    assert module_versions(ctx) == Enum.sort([qa_version, prod_version])
    refute left_version in module_versions(ctx)
  end

  test "environments' builds do not use up the tenant's own versions in the prune", ctx do
    first = ready!(ctx)
    activate!(ctx, first, ctx.qa)
    assert {:ok, qa_version} = EnvironmentCompiles.compile(ctx.tenant.id, ctx.qa.id)

    # One of the tenant's own, older than the environments' next builds.
    {:ok, active} = EnvironmentReleases.active(ctx.tenant.id, ctx.qa.id)
    {:ok, pipelines} = EnvironmentReleases.pipelines(ctx.tenant.id, active)
    assert {:ok, own_version} = CompilationSupervisor.compile_set(ctx.tenant.id, pipelines, [])

    update!(ctx, ctx.pipeline, %{priority: 50})
    left = ready!(ctx)
    activate!(ctx, left, ctx.prod)
    assert {:ok, left_version} = EnvironmentCompiles.compile(ctx.tenant.id, ctx.prod.id)

    update!(ctx, ctx.pipeline, %{priority: 40})
    activate!(ctx, ready!(ctx), ctx.prod)
    assert {:ok, prod_version} = EnvironmentCompiles.compile(ctx.tenant.id, ctx.prod.id)

    assert {:ok, 1} = CompiledVersionPruner.prune_pipelines(ctx.tenant.id, 1)
    assert module_versions(ctx) == Enum.sort([qa_version, own_version, prod_version])
    refute left_version in module_versions(ctx)
  end

  test "nothing compiles without the compiled pipelines licence", ctx do
    licence(%{environments: true, compiled_pipelines: false})
    refute EnvironmentCompiles.enabled?()

    release = ready!(ctx)
    activate!(ctx, release, ctx.qa)
    assert :ok = EnvironmentCompiles.after_activation(ctx.tenant.id, ctx.qa.id)
    assert %{compile_state: nil} = newest(ctx, ctx.qa)
  end

  test "an environment with no release of its own has nothing to compile", ctx do
    assert :none = EnvironmentCompiles.compile(ctx.tenant.id, ctx.qa.id)
  end
end
