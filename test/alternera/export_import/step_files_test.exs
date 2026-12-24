defmodule Alternera.ExportImport.StepFilesTest do
  @moduledoc """
  The files a pipeline's steps pin (a WebAssembly module step's module)
  travel with an export, named by digest, and an import checks and
  stores them as an upload would (`ExportImport.StepFiles`); files
  nothing refers to are removed a day after they were stored
  (`Alternera.PluginFileCleanup`).
  """
  use Alternera.DataCase, async: true

  alias Alternera.ExportImport.{Archive, Exporter, Importer, StepFiles}
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Plugin.Provisional.Files
  alias Alternera.PluginFileCleanup
  alias Alternera.Repo
  alias Alternera.TestHelpers

  @plugin "wasm_module"
  @json_fields Path.join(
                 Mix.Project.deps_paths()[:alternera_plugin_wasm_module],
                 "priv/examples/json_fields.wasm"
               )

  setup do
    bytes = File.read!(@json_fields)
    digest = :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)

    {source, source_admin} = tenant_with_admin()
    {target, target_admin} = tenant_with_admin()

    {:ok, _} = Files.put(source.id, @plugin, bytes, %{}, uploaded_by: source_admin.id)
    pipeline = create_pipeline(source.id, digest)

    {:ok,
     bytes: bytes,
     digest: digest,
     source: source,
     target: target,
     target_admin: target_admin,
     pipeline: pipeline}
  end

  describe "a single pipeline's file" do
    test "carries the module by digest, outside the pipeline's document", ctx do
      doc = export_one(ctx.pipeline, ctx.source.id)

      assert [%{"plugin" => @plugin, "digest" => "sha256:" <> hex, "bytes" => encoded}] =
               doc["files"]

      assert hex == ctx.digest
      assert Base.decode64!(encoded) == ctx.bytes
      refute Exporter.to_yaml(Exporter.export_pipeline(ctx.pipeline)) =~ encoded
    end

    test "an import stores the module as an upload would, then lands the pipeline", ctx do
      yaml = ctx.pipeline |> export_one(ctx.source.id) |> Exporter.to_yaml()

      assert {:ok, preview} = Importer.validate(yaml, ctx.target.id, actor: ctx.target_admin)
      assert preview.valid, inspect(preview.errors)
      assert [%{digest: digest, new?: true, name: "json_fields.wasm"}] = preview.files
      assert digest == ctx.digest
      assert :not_found = Files.info(ctx.target.id, @plugin, ctx.digest)

      assert {:ok, results} =
               Importer.apply_import(yaml, ctx.target.id, :create_only, actor: ctx.target_admin)

      assert results.files == %{stored: 1, unchanged: 0, failed: 0, errors: []}
      assert results.pipelines.created == 1
      assert {:ok, info} = Files.info(ctx.target.id, @plugin, ctx.digest)
      assert info.meta["name"] == "json_fields.wasm"

      # Again: the module is stored, so nothing is handed over.
      assert {:ok, again} =
               Importer.apply_import(yaml, ctx.target.id, :overwrite_all, actor: ctx.target_admin)

      assert again.files.unchanged == 1
    end

    test "a module the upload checks refuse at Apply leaves its pipeline unwritten", ctx do
      yaml = ctx.pipeline |> export_one(ctx.source.id) |> Exporter.to_yaml()

      # The tenant has compiled its minute's share of new modules.
      now = System.monotonic_time(:millisecond)

      :ets.insert(
        Alternera.PluginWasmFramework.Upload.Rate,
        {ctx.target.id, List.duplicate(now, 10)}
      )

      assert {:ok, results} =
               Importer.apply_import(yaml, ctx.target.id, :create_only, actor: ctx.target_admin)

      assert %{stored: 0, failed: 1, errors: [error]} = results.files
      assert error =~ "in the last minute"
      assert results.pipelines.created == 0
      assert Enum.any?(results.pipelines.errors, &(&1 =~ ctx.digest))
      assert :not_found = Files.info(ctx.target.id, @plugin, ctx.digest)
      assert [] = Ash.read!(Pipeline, tenant: ctx.target.id, authorize?: false)
    end

    # Storing a module compiles it and counts against the tenant's quota,
    # before the pipeline's own write is authorized.
    test "an actor who may not write pipelines stores none of its modules", ctx do
      yaml = ctx.pipeline |> export_one(ctx.source.id) |> Exporter.to_yaml()

      viewer = TestHelpers.create_user(%{})
      TestHelpers.create_membership(viewer, ctx.target, "log_viewer")

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, results} =
                 Importer.apply_import(yaml, ctx.target.id, :create_only, actor: viewer)

        assert results.files == StepFiles.empty_results()
        assert results.pipelines.created == 0
      end)

      assert :not_found = Files.info(ctx.target.id, @plugin, ctx.digest)
    end

    test "a pipeline the import skips stores none of its modules", ctx do
      yaml = ctx.pipeline |> export_one(ctx.source.id) |> Exporter.to_yaml()
      create_pipeline(ctx.target.id, nil)

      assert {:ok, results} =
               Importer.apply_import(yaml, ctx.target.id, :create_only, actor: ctx.target_admin)

      assert results.pipelines.skipped == 1
      assert results.files == StepFiles.empty_results()
      assert :not_found = Files.info(ctx.target.id, @plugin, ctx.digest)
    end

    test "a file whose bytes are not its digest is refused", ctx do
      doc = export_one(ctx.pipeline, ctx.source.id)
      [file] = doc["files"]

      yaml =
        doc
        |> Map.put("files", [%{file | "bytes" => Base.encode64("not it")}])
        |> Exporter.to_yaml()

      assert {:ok, preview} = Importer.validate(yaml, ctx.target.id, actor: ctx.target_admin)
      refute preview.valid
      assert Enum.any?(preview.errors, &(&1 =~ "does not match its bytes"))
    end

    test "a module neither stored nor carried is an error naming the step and digest", ctx do
      yaml =
        ctx.pipeline |> export_one(ctx.source.id) |> Map.delete("files") |> Exporter.to_yaml()

      assert {:ok, preview} = Importer.validate(yaml, ctx.target.id, actor: ctx.target_admin)
      refute preview.valid

      assert Enum.any?(
               preview.errors,
               &(&1 =~ "Modules, step" and &1 =~ "sha256:#{ctx.digest}" and
                   &1 =~ "the file does not carry it")
             )
    end

    test "a carried file the module check refuses is refused in the preview", ctx do
      bad = "\0asm" <> <<1, 0, 0, 0>>
      bad_digest = :sha256 |> :crypto.hash(bad) |> Base.encode16(case: :lower)
      doc = export_one(ctx.pipeline, ctx.source.id)

      doc =
        doc
        |> put_in(
          ["implementation", Access.at(0), "configuration", "module", "digest"],
          "sha256:" <> bad_digest
        )
        |> Map.put("files", [
          %{
            "plugin" => @plugin,
            "digest" => "sha256:" <> bad_digest,
            "bytes" => Base.encode64(bad)
          }
        ])

      assert {:ok, preview} =
               Importer.validate(Exporter.to_yaml(doc), ctx.target.id, actor: ctx.target_admin)

      refute preview.valid
      assert Enum.any?(preview.errors, &(&1 =~ "sha256:#{bad_digest}" and &1 =~ "export"))
    end
  end

  describe "the files section of a single file" do
    test "is read apart from the YAML, so a large module passes its size limit", ctx do
      # json_fields.wasm with a custom section padding it to near the
      # 8 MiB module limit: past 10 MiB as base64.
      padding = :binary.copy("x", 8 * 1_048_576 - byte_size(ctx.bytes) - 64)
      name = "pad"
      payload = <<byte_size(name)>> <> name <> padding
      big = ctx.bytes <> <<0>> <> leb128(byte_size(payload)) <> payload
      big_digest = :sha256 |> :crypto.hash(big) |> Base.encode16(case: :lower)
      {:ok, admin} = admin_of(ctx.source)
      {:ok, _} = Files.put(ctx.source.id, @plugin, big, %{}, uploaded_by: admin)

      ctx.pipeline
      |> Ash.Changeset.for_update(:update, %{
        implementation: [
          %{
            "id" => "fields",
            "plugin" => @plugin,
            "settings" => %{
              "module" => %{"digest" => "sha256:" <> big_digest, "name" => "big.wasm"},
              "source" => ~s({"out": "in"})
            }
          }
        ]
      })
      |> Ash.update!(authorize?: false, tenant: ctx.source.id)

      pipeline = Ash.get!(Pipeline, ctx.pipeline.id, authorize?: false, tenant: ctx.source.id)
      yaml = pipeline |> export_one(ctx.source.id) |> Exporter.to_yaml()
      assert byte_size(yaml) > 10 * 1_048_576

      assert {:ok, results} =
               Importer.apply_import(yaml, ctx.target.id, :create_only, actor: ctx.target_admin)

      assert results.files.stored == 1, inspect(results.files)
      assert results.pipelines.created == 1
    end

    test "ends the file in a shape any YAML reader takes too", ctx do
      yaml = ctx.pipeline |> export_one(ctx.source.id) |> Exporter.to_yaml()

      assert {head, [%{"plugin" => @plugin, "digest" => "sha256:" <> _, "bytes" => _}]} =
               StepFiles.split_yaml(yaml)

      refute head =~ "files:"
      assert {:ok, %{"files" => [%{"plugin" => @plugin}]}} = YamlElixir.read_from_string(yaml)
    end

    test "a section edited out of shape is parsed as YAML, whole", ctx do
      yaml =
        ctx.pipeline
        |> export_one(ctx.source.id)
        |> Exporter.to_yaml()
        |> String.replace("    bytes: ", "    bytes:  ")

      assert {^yaml, nil} = StepFiles.split_yaml(yaml)

      assert {:ok, results} =
               Importer.apply_import(yaml, ctx.target.id, :create_only, actor: ctx.target_admin)

      assert results.files.stored == 1
    end
  end

  test "an archive carries the module under files/ and imports it", ctx do
    {:ok, zip} = Archive.create_archive([], [ctx.pipeline], ctx.source, include_settings: false)
    {:ok, entries} = :zip.extract(zip, [:memory])
    names = Enum.map(entries, fn {name, _} -> to_string(name) end)
    assert "files/#{@plugin}/#{ctx.digest}.wasm" in names

    assert {:ok, results} =
             Importer.apply_import(zip, ctx.target.id, :create_only, actor: ctx.target_admin)

    assert results.files.stored == 1
    assert results.pipelines.created == 1
  end

  test "pinned/1 reads a record and a file's document alike", ctx do
    assert [%{digest: digest, name: "json_fields.wasm"}] = StepFiles.pinned([ctx.pipeline])
    assert digest == ctx.digest
    assert StepFiles.digests([ctx.pipeline]) == ["sha256:" <> ctx.digest]
  end

  describe "removal" do
    test "keeps what a pipeline or one of its versions pins, removes the rest after a day",
         ctx do
      tenant = ctx.source.id
      {:ok, admin} = admin_of(ctx.source)
      {:ok, %{digest: loose}} = Files.put(tenant, @plugin, "loose", %{}, uploaded_by: admin)

      later = DateTime.add(DateTime.utc_now(), 2, :day)

      # A day has not passed: nothing goes.
      assert {:ok, %{removed: 0}} = PluginFileCleanup.run(tenant)

      assert {:ok, %{removed: 1, bytes: 5}} = PluginFileCleanup.run(tenant, now: later)
      assert :not_found = Files.info(tenant, @plugin, loose)
      assert {:ok, _} = Files.info(tenant, @plugin, ctx.digest)

      # The step goes from the pipeline; a version still holds it.
      ctx.pipeline
      |> Ash.Changeset.for_update(:update, %{implementation: []})
      |> Ash.update!(authorize?: false, tenant: tenant)

      assert {:ok, %{removed: 0}} = PluginFileCleanup.run(tenant, now: later)
      assert {:ok, _} = Files.info(tenant, @plugin, ctx.digest)

      # With the versions gone too, the module goes.
      Repo.query!("DELETE FROM pipelines_versions WHERE tenant_id = $1", [
        Ecto.UUID.dump!(tenant)
      ])

      assert {:ok, %{removed: 1}} = PluginFileCleanup.run(tenant, now: later)
      assert :not_found = Files.info(tenant, @plugin, ctx.digest)
    end

    test "reclaim/1 removes at once what a day has passed over", ctx do
      {:ok, admin} = admin_of(ctx.source)

      {:ok, %{digest: loose}} =
        Files.put(ctx.source.id, @plugin, "loose", %{}, uploaded_by: admin)

      assert {:ok, %{removed: 0}} = Files.reclaim(ctx.source.id)

      Repo.query!(
        "UPDATE plugin_files SET inserted_at = inserted_at - interval '2 days' WHERE digest = $1",
        [loose]
      )

      assert {:ok, %{removed: 1, bytes: 5}} = Files.reclaim(ctx.source.id)
      assert {:ok, [%{used_in: ["Modules"]}]} = Files.list(ctx.source.id, @plugin)
    end

    test "touches no other tenant's files", ctx do
      {:ok, admin} = admin_of(ctx.target)
      {:ok, _} = Files.put(ctx.target.id, @plugin, "theirs", %{}, uploaded_by: admin)
      later = DateTime.add(DateTime.utc_now(), 2, :day)

      assert {:ok, %{removed: 0}} = PluginFileCleanup.run(ctx.source.id, now: later)
      assert {:ok, [_]} = Files.list(ctx.target.id, @plugin)
    end
  end

  ## Helpers

  defp leb128(n) when n < 128, do: <<n>>
  defp leb128(n), do: <<Bitwise.bor(Bitwise.band(n, 0x7F), 0x80)>> <> leb128(Bitwise.bsr(n, 7))

  defp tenant_with_admin do
    tenant = TestHelpers.create_tenant()
    admin = TestHelpers.create_user()
    TestHelpers.create_membership(admin, tenant, "tenant_admin")
    {tenant, admin}
  end

  defp admin_of(tenant) do
    user = TestHelpers.create_user()
    TestHelpers.create_membership(user, tenant, "tenant_admin")
    {:ok, user.id}
  end

  defp create_pipeline(tenant_id, nil) do
    Pipeline
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant_id,
      name: "Modules",
      host_pattern: "api.example.com",
      implementation: []
    })
    |> Ash.create!(authorize?: false, tenant: tenant_id)
  end

  defp create_pipeline(tenant_id, digest) do
    step = %{
      "id" => "fields",
      "plugin" => @plugin,
      "settings" => %{
        "module" => %{"digest" => "sha256:" <> digest, "name" => "json_fields.wasm"},
        "source" => ~s({"out": "in"})
      }
    }

    Pipeline
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant_id,
      name: "Modules",
      host_pattern: "api.example.com",
      implementation: [step]
    })
    |> Ash.create!(authorize?: false, tenant: tenant_id)
  end

  defp export_one(pipeline, tenant_id) do
    pipeline
    |> Exporter.export_pipeline(nil, nil, triggers: :read)
    |> StepFiles.put_files([pipeline], tenant_id)
  end
end
