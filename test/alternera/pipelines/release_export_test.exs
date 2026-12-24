defmodule Alternera.Pipelines.ReleaseExportTest do
  @moduledoc """
  A release moved between tenants: exported at its pinned revisions, imported
  as a ready release, live only once activated.
  """

  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.ExportImport.Exporter
  alias Alternera.ExportImport.Importer
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.ReleaseApi
  alias Alternera.Pipelines.Releases
  alias Alternera.Plugin.Provisional.Files
  alias Alternera.SettingsCache
  alias Alternera.Testing.PipelineTest

  setup do
    {:ok, _pid} = SettingsCache.start_test_instance(self())

    dev = create_tenant()
    prod = create_tenant()
    dev_user = create_user(%{current_tenant_id: dev.id})
    prod_user = create_user(%{current_tenant_id: prod.id})

    SettingsCache.update_tenant_settings_sync(dev.id, dev)
    SettingsCache.update_tenant_settings_sync(prod.id, prod)

    {:ok, dev} = Releases.turn_on(dev, dev_user)

    %{dev: dev, prod: prod, dev_user: dev_user, prod_user: prod_user}
  end

  defp pipeline!(tenant, user, name, priority) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: name,
        host_pattern: "moved.example.com",
        priority: priority,
        implementation: [%{"id" => "upstream", "type" => "upstream"}]
      },
      tenant: tenant.id,
      actor: user
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp exported!(ctx, opts \\ []) do
    {:ok, release} = Releases.create(ctx.dev.id, ctx.dev_user, [name: "Moved"] ++ opts)
    {:ok, map} = Exporter.export_release(release, :unmasked)
    {release, Exporter.to_yaml(map)}
  end

  test "the file holds the pinned revision, not what was saved since", ctx do
    pipeline = pipeline!(ctx.dev, ctx.dev_user, "Moved", 10)
    {_release, yaml} = exported!(ctx)

    pipeline
    |> Ash.Changeset.for_update(:update, %{priority: 99}, tenant: ctx.dev.id, actor: ctx.dev_user)
    |> Ash.update!(tenant: ctx.dev.id)

    {:ok, prod} = Releases.turn_on(ctx.prod, ctx.prod_user)

    assert {:ok, %{release: number, release_version: version}} =
             import!(yaml, prod, ctx.prod_user)

    [row] = Ash.read!(Pipeline, tenant: prod.id, authorize?: false)
    assert row.priority == 10
    assert number == 2
    # The file's version, which prod has not taken.
    assert version == "1.0.0"
  end

  describe "a pipeline's tests" do
    defp test!(pipeline, ctx, secret) do
      PipelineTest
      |> Ash.Changeset.for_create(:create, %{
        pipeline_id: pipeline.id,
        name: "Answers",
        input: %{
          "method" => "GET",
          "url" => "http://moved.example.com/a",
          "headers" => %{"authorization" => secret},
          "body" => secret
        },
        expectations: %{"combinator" => "and", "assertions" => []}
      })
      |> Ash.Changeset.force_change_attribute(:tenant_id, ctx.dev.id)
      |> Ash.create!(tenant: ctx.dev.id, authorize?: false)
    end

    defp edit!(test, ctx, body) do
      test
      |> Ash.Changeset.for_update(:update, %{input: Map.put(test.input, "body", body)},
        tenant: ctx.dev.id,
        authorize?: false
      )
      |> Ash.update!()
    end

    defp tests_in(yaml) do
      {:ok, %{"pipelines" => [%{"tests" => tests}]}} = YamlElixir.read_from_string(yaml)
      tests
    end

    test "the file holds them as they were when the release was made", ctx do
      pipeline = pipeline!(ctx.dev, ctx.dev_user, "Moved", 10)
      test = test!(pipeline, ctx, "first")
      {release, yaml} = exported!(ctx)

      edit!(test, ctx, "second")

      assert [%{"name" => "Answers", "input" => %{"body" => "first"}}] = tests_in(yaml)
      {:ok, map} = Exporter.export_release(release, :unmasked)
      assert [%{"pipelines" => pinned}] = [map]
      assert [%{"tests" => [%{"input" => %{"body" => "first"}}]}] = pinned
    end

    test "activating keeps them, and a rollback brings back its release's", ctx do
      pipeline = pipeline!(ctx.dev, ctx.dev_user, "Moved", 10)
      test = test!(pipeline, ctx, "first")
      {:ok, ready} = Releases.create(ctx.dev.id, ctx.dev_user)
      test = edit!(test, ctx, "second")

      {:ok, active} = Releases.activate(ctx.dev, ready.id, ctx.dev_user)
      {:ok, map} = Exporter.export_release(active, :unmasked)
      assert [%{"tests" => [%{"input" => %{"body" => "first"}}]}] = map["pipelines"]

      edit!(test, ctx, "third")
      {:ok, newer} = Releases.create(ctx.dev.id, ctx.dev_user)
      {:ok, _active} = Releases.activate(ctx.dev, newer.id, ctx.dev_user)

      {:ok, back} = Releases.roll_back(ctx.dev.id, active.id, ctx.dev_user)
      assert back.pinned_tests == active.pinned_tests
    end

    test "a release made before tests were frozen freezes them when it is activated", ctx do
      pipeline = pipeline!(ctx.dev, ctx.dev_user, "Moved", 10)
      test = test!(pipeline, ctx, "first")
      {:ok, ready} = Releases.create(ctx.dev.id, ctx.dev_user)

      Alternera.Repo.query!(
        "UPDATE pipeline_releases SET pinned_tests = NULL WHERE id = $1",
        [Ecto.UUID.dump!(ready.id)]
      )

      edit!(test, ctx, "second")
      {:ok, active} = Releases.activate(ctx.dev, ready.id, ctx.dev_user)

      assert [%{"input" => %{"body" => "second"}}] = active.pinned_tests[to_string(pipeline.id)]
    end

    test "they cross an import, and the release there holds them too", ctx do
      pipeline = pipeline!(ctx.dev, ctx.dev_user, "Moved", 10)
      test = test!(pipeline, ctx, "first")
      {_release, yaml} = exported!(ctx)
      edit!(test, ctx, "second")

      {:ok, prod} = Releases.turn_on(ctx.prod, ctx.prod_user)
      assert {:ok, %{release: _number}} = import!(yaml, prod, ctx.prod_user)

      assert [%{input: %{"body" => "first"}}] =
               Ash.read!(PipelineTest, tenant: prod.id, authorize?: false)

      {:ok, [landed | _older]} = Releases.list(prod.id, ctx.prod_user)
      assert {:ok, map} = Exporter.export_release(landed, :unmasked)
      assert [%{"tests" => [%{"input" => %{"body" => "first"}}]}] = map["pipelines"]
    end

    test "a release that froze none of a pipeline's leaves the ones the target saved", ctx do
      pipeline = pipeline!(ctx.dev, ctx.dev_user, "Moved", 10)
      {release, yaml} = exported!(ctx)

      # No frozen test: the key is absent, not an empty list.
      {:ok, %{"pipelines" => [doc]}} = YamlElixir.read_from_string(yaml)
      refute Map.has_key?(doc, "tests")

      {:ok, prod} = Releases.turn_on(ctx.prod, ctx.prod_user)
      assert {:ok, _results} = import!(yaml, prod, ctx.prod_user)
      [landed] = Ash.read!(Pipeline, tenant: prod.id, authorize?: false)
      saved = test!(landed, %{dev: prod}, "saved in prod")

      # The release again, and a file that states the empty list all the
      # same (one written while the export did): neither removes it.
      pipeline
      |> Ash.Changeset.for_update(:update, %{priority: 20},
        tenant: ctx.dev.id,
        actor: ctx.dev_user
      )
      |> Ash.update!(tenant: ctx.dev.id)

      {:ok, map} = Exporter.export_release(release, :unmasked)

      stated =
        map
        |> Map.update!("pipelines", fn docs -> Enum.map(docs, &Map.put(&1, "tests", [])) end)
        |> Exporter.to_yaml()

      for file <- [yaml, stated] do
        assert {:ok, _results} = import!(file, prod, ctx.prod_user)

        assert [%{id: id}] = Ash.read!(PipelineTest, tenant: prod.id, authorize?: false)
        assert id == saved.id
      end
    end

    test "a masked export masks the frozen values and leaves the file saying so", ctx do
      {:ok, _tenant} =
        ctx.dev
        |> Ash.Changeset.for_update(:update, %{mask_headers: ["authorization"]},
          authorize?: false
        )
        |> Ash.update()

      SettingsCache.update_tenant_settings_sync(
        ctx.dev.id,
        Ash.get!(Alternera.Accounts.Tenant, ctx.dev.id, authorize?: false)
      )

      pipeline = pipeline!(ctx.dev, ctx.dev_user, "Moved", 10)
      test!(pipeline, ctx, "Bearer s3cret")
      {:ok, release} = Releases.create(ctx.dev.id, ctx.dev_user)

      {:ok, map} = Exporter.export_release(release, ctx.dev.id)

      assert [%{"tests" => [frozen]}] = map["pipelines"]
      assert frozen["masked"] == true
      refute frozen["input"]["headers"]["authorization"] =~ "s3cret"
    end
  end

  test "it lands ready, serves its pipelines once activated", ctx do
    pipeline!(ctx.dev, ctx.dev_user, "Moved", 10)
    {_release, yaml} = exported!(ctx)

    {:ok, prod} = Releases.turn_on(ctx.prod, ctx.prod_user)

    assert {:ok, %{valid: true, release: %{"name" => "Moved"}}} =
             Importer.validate(yaml, prod.id, actor: ctx.prod_user)

    assert {:ok, %{release: _number}} = import!(yaml, prod, ctx.prod_user)
    assert {:ok, []} = Releases.live_pipelines(prod.id)

    {:ok, [ready | _older]} = Releases.list(prod.id, ctx.prod_user)
    assert ready.activated_at == nil
    assert ready.imported_from["name"] == "Moved"

    assert {:ok, [%{name: "Moved"}], []} = Releases.served(prod.id, ready)

    {:ok, _active} = Releases.activate(prod, ready.id, ctx.prod_user)
    assert {:ok, [%{name: "Moved"}]} = Releases.live_pipelines(prod.id)
  end

  test "a pipeline the tenant has is written over and pinned where it landed", ctx do
    pipeline!(ctx.dev, ctx.dev_user, "Moved", 10)
    {_release, yaml} = exported!(ctx)

    existing = pipeline!(ctx.prod, ctx.prod_user, "Moved", 50)
    {:ok, prod} = Releases.turn_on(ctx.prod, ctx.prod_user)

    assert {:ok, %{release: _number}} = import!(yaml, prod, ctx.prod_user)

    {:ok, [ready | _older]} = Releases.list(prod.id, ctx.prod_user)
    [row] = Ash.read!(Pipeline, tenant: prod.id, authorize?: false)

    assert row.id == existing.id
    assert row.priority == 10
    assert ready.selection == %{to_string(row.id) => row.revision}
  end

  test "a pipeline the file does not hold is left alone when it is activated", ctx do
    pipeline!(ctx.dev, ctx.dev_user, "Moved", 10)
    {_release, yaml} = exported!(ctx)

    own = pipeline!(ctx.prod, ctx.prod_user, "Own", 20)
    {:ok, prod} = Releases.turn_on(ctx.prod, ctx.prod_user)
    assert {:ok, %{release: _number}} = import!(yaml, prod, ctx.prod_user)

    {:ok, [ready | _older]} = Releases.list(prod.id, ctx.prod_user)
    {:ok, _active} = Releases.activate(prod, ready.id, ctx.prod_user)

    {:ok, live} = Releases.live_pipelines(prod.id)
    assert Enum.map(live, & &1.name) |> Enum.sort() == ["Moved", "Own"]
    assert Enum.find(live, &(&1.name == "Own")).revision == own.revision
  end

  test "a tenant without release control refuses the file", ctx do
    pipeline!(ctx.dev, ctx.dev_user, "Moved", 10)
    {_release, yaml} = exported!(ctx)

    assert {:ok, %{valid: false, errors: [message | _rest]}} =
             Importer.validate(yaml, ctx.prod.id, actor: ctx.prod_user)

    assert message =~ "release control"

    assert {:error, [_refused]} =
             Importer.apply_import(yaml, ctx.prod.id, :create_only, actor: ctx.prod_user)

    assert [] = Ash.read!(Pipeline, tenant: ctx.prod.id, authorize?: false)
  end

  defp import!(yaml, tenant, user, opts \\ []),
    do: Importer.apply_import(yaml, tenant.id, :create_only, [actor: user] ++ opts)

  describe "keeping this environment's access" do
    defp access!(pipeline, tenant, groups, scopes) do
      pipeline
      |> Ash.Changeset.for_update(:update, %{access_groups: groups, access_scopes: scopes},
        tenant: tenant.id,
        authorize?: false
      )
      |> Ash.update!(tenant: tenant.id)
    end

    defp access_by_name(tenant) do
      Pipeline
      |> Ash.read!(tenant: tenant.id, authorize?: false)
      |> Map.new(&{&1.name, {&1.access_groups, &1.access_scopes}})
    end

    setup ctx do
      ctx.dev |> pipeline!(ctx.dev_user, "Moved", 10) |> access!(ctx.dev, ["dev-team"], ["dev"])
      ctx.dev |> pipeline!(ctx.dev_user, "New", 20) |> access!(ctx.dev, ["dev-team"], [])
      {_release, yaml} = exported!(ctx)

      {:ok, prod} = Releases.turn_on(ctx.prod, ctx.prod_user)
      prod |> pipeline!(ctx.prod_user, "Moved", 10) |> access!(prod, ["prod-team"], ["prod"])

      %{yaml: yaml, prod: prod}
    end

    test "on request, a pipeline here keeps its access and a new one takes the file's", ctx do
      assert {:ok, %{release: _number}} =
               import!(ctx.yaml, ctx.prod, ctx.prod_user, keep_access: true)

      assert access_by_name(ctx.prod) == %{
               "Moved" => {["prod-team"], ["prod"]},
               "New" => {["dev-team"], []}
             }
    end

    test "a kept client grant stays, though the file names a user of the same name", ctx do
      dev_svc = create_client(ctx.dev, %{display_name: "svc"})
      prod_svc = create_client(ctx.prod, %{display_name: "svc"})
      other = create_client(ctx.prod, %{display_name: "other"})

      grant = fn tenant, name, user ->
        Pipeline
        |> Ash.read!(tenant: tenant.id, authorize?: false)
        |> Enum.find(&(&1.name == name))
        |> Ash.Changeset.for_update(:update, %{access_clients: [to_string(user.id)]},
          tenant: tenant.id,
          authorize?: false
        )
        |> Ash.update!(tenant: tenant.id)
      end

      grant.(ctx.dev, "Moved", dev_svc)
      {_release, yaml} = exported!(ctx)
      grant.(ctx.prod, "Moved", other)

      assert {:ok, %{release: _number}} =
               import!(yaml, ctx.prod, ctx.prod_user, keep_access: true)

      moved =
        Pipeline
        |> Ash.read!(tenant: ctx.prod.id, authorize?: false)
        |> Enum.find(&(&1.name == "Moved"))

      assert moved.access_clients == [to_string(other.id)]
      refute to_string(prod_svc.id) in moved.access_clients
    end

    test "by default the file's access is written", ctx do
      assert {:ok, %{release: _number}} = import!(ctx.yaml, ctx.prod, ctx.prod_user)

      assert access_by_name(ctx.prod) == %{
               "Moved" => {["dev-team"], ["dev"]},
               "New" => {["dev-team"], []}
             }
    end
  end

  defp calling!(tenant, user, name, called) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: name,
        host_pattern: "moved.example.com",
        priority: 50,
        before: [
          %{
            "id" => "call",
            "plugin" => "call",
            "settings" => %{"pipeline_id" => to_string(called.id)}
          }
        ],
        implementation: [%{"id" => "upstream", "type" => "upstream"}]
      },
      tenant: tenant.id,
      actor: user
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp warnings(yaml, tenant, user) do
    {:ok, preview} = Importer.validate(yaml, tenant.id, actor: user)
    preview.warnings
  end

  test "a release file reads in the order a pipeline's does", ctx do
    pipeline!(ctx.dev, ctx.dev_user, "Ordered", 10)
    {_release, yaml} = exported!(ctx)

    keys = Regex.scan(~r/^(?:- )?([a-z_]+):/m, yaml, capture: :all_but_first) |> List.flatten()

    assert Enum.take(keys, 8) ==
             ~w(format_version resource_type name note number version exported_at pipelines)

    assert Enum.find_index(keys, &(&1 == "pipelines")) <
             Enum.find_index(keys, &(&1 == "host_pattern"))

    pipeline_lines = yaml |> String.split("\n") |> Enum.map(&String.trim_leading(&1, " "))

    position = fn key ->
      Enum.find_index(pipeline_lines, &String.starts_with?(&1, key <> ":"))
    end

    assert position.("host_pattern") < position.("priority")
    assert position.("priority") < position.("implementation")
  end

  test "a pipeline's tests come last in its YAML" do
    yaml =
      Exporter.to_yaml(%{
        "resource_type" => "pipeline",
        "after" => [],
        "tests" => [%{"name" => "t"}],
        "on_error" => [],
        "over_limit" => "refuse"
      })

    assert [_before, after_tests] = String.split(yaml, "tests:")
    refute after_tests =~ "on_error"
    refute after_tests =~ "over_limit"
  end

  test "a Call outside the release keeps its name and lands on the same name", ctx do
    called = pipeline!(ctx.dev, ctx.dev_user, "Called", 10)
    caller = calling!(ctx.dev, ctx.dev_user, "Caller", called)
    {_release, yaml} = exported!(ctx, pipeline_ids: [to_string(caller.id)])

    assert yaml =~ "pipeline_name: Called"

    assert [warning] = warnings(yaml, ctx.prod, ctx.prod_user)
    assert warning =~ ~s("Caller" calls "Called")

    pipeline!(ctx.prod, ctx.prod_user, "Called", 10)
    assert warnings(yaml, ctx.prod, ctx.prod_user) == []
  end

  test "a client the target does not have is named in the preview", ctx do
    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: ctx.dev.id,
          name: "Acts as",
          host_pattern: "moved.example.com",
          priority: 60,
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        tenant: ctx.dev.id,
        actor: ctx.dev_user
      )
      |> Ash.create!(tenant: ctx.dev.id)

    {_release, yaml} = exported!(ctx, pipeline_ids: [to_string(pipeline.id)])

    stray = Ecto.UUID.generate()

    with_step =
      String.replace(
        yaml,
        "- id: upstream\n",
        "- id: request\n" <>
          "        plugin: request\n" <>
          "        configuration:\n" <>
          "          as_client_id: #{stray}\n" <>
          "          url: http://moved.example.com/\n" <>
          "      - id: upstream\n"
      )

    assert with_step =~ stray
    assert Enum.any?(warnings(with_step, ctx.prod, ctx.prod_user), &(&1 =~ stray))
  end

  describe "an uploaded module a step pins" do
    @wasm Path.join(
            Mix.Project.deps_paths()[:alternera_plugin_wasm_module],
            "priv/examples/json_fields.wasm"
          )

    test "travels with the release and is stored by its import", ctx do
      bytes = File.read!(@wasm)
      digest = :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)

      {:ok, _} =
        Files.put(ctx.dev.id, "wasm_module", bytes, %{}, uploaded_by: ctx.dev_user.id)

      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: ctx.dev.id,
          name: "Fields",
          host_pattern: "moved.example.com",
          implementation: [
            %{
              "id" => "fields",
              "plugin" => "wasm_module",
              "settings" => %{
                "module" => %{"digest" => "sha256:" <> digest, "name" => "json_fields.wasm"},
                "source" => ~s({"out": "in"})
              }
            }
          ]
        },
        tenant: ctx.dev.id,
        actor: ctx.dev_user
      )
      |> Ash.create!(tenant: ctx.dev.id)

      {:ok, release} = Releases.create(ctx.dev.id, ctx.dev_user, name: "Moved")
      {:ok, map} = Exporter.export_release(release, :unmasked)
      assert [%{"plugin" => "wasm_module", "digest" => "sha256:" <> ^digest}] = map["files"]

      {:ok, prod} = Releases.turn_on(ctx.prod, ctx.prod_user)
      assert {:ok, results} = import!(Exporter.to_yaml(map), prod, ctx.prod_user)
      assert results.files.stored == 1

      assert {:ok, %{meta: %{"name" => "json_fields.wasm"}}} =
               Files.info(prod.id, "wasm_module", digest)

      # Without the bytes (the MCP tool's default): named by digest.
      context = %{actor: ctx.dev_user, tenant: ctx.dev.id}

      assert {:ok, %{yaml: text, files_left_out: ["sha256:" <> ^digest]}} =
               ReleaseApi.export(%{id: release.id, include_files: false}, context)

      refute text =~ "files:"

      assert {:ok, %{yaml: whole, files_left_out: []}} =
               ReleaseApi.export(%{id: release.id}, context)

      assert whole =~ "\nfiles:\n"
    end
  end
end
