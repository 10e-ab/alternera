defmodule AlterneraProxy.ExportImport.ImportPickTest do
  @moduledoc """
  Choosing what of a plain file to import: its pipelines compared with
  what is saved here under the mode (`Importer.pick_sides/3`), pipelines
  left out and single changes kept as saved (`:leave_out`, `:picks`),
  tests left out (`:leave_out_tests`) and settings sections and fields
  kept as they are here (`:leave_out_settings`).
  """

  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.ExportImport.Exporter
  alias AlterneraProxy.ExportImport.Importer
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxy.Testing.Test, as: TestResource

  defp rewrite(id, value) do
    %{
      "id" => id,
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-#{id}" => value}}]}
    }
  end

  setup do
    {:ok, _pid} = SettingsCache.start_test_instance(self())

    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id, is_super_admin: true})
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    saved =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Moved",
          host_pattern: "moved.example.com",
          priority: 10,
          before: [rewrite("keep", "1")],
          implementation: [%{"id" => "upstream", "plugin" => "upstream"}]
        },
        tenant: tenant.id,
        actor: user
      )
      |> Ash.create!(tenant: tenant.id)

    # The file: Moved with another priority, a step changed and one more.
    yaml =
      saved
      |> Exporter.export_pipeline()
      |> Map.merge(%{
        "priority" => 5,
        "before" => [rewrite("keep", "2"), rewrite("extra", "1")]
      })
      |> Exporter.to_yaml()

    %{tenant: tenant, user: user, saved: saved, key: to_string(saved.id), yaml: yaml}
  end

  defp step_ids(pipeline), do: Enum.map(pipeline.before, & &1["id"])

  defp reload(ctx), do: Ash.get!(Pipeline, ctx.saved.id, tenant: ctx.tenant.id, authorize?: false)

  describe "pipelines" do
    test "the file is laid over what is saved, under the mode", ctx do
      assert {:ok, sides} =
               Importer.pick_sides(ctx.yaml, ctx.tenant.id, actor: ctx.user, mode: :overwrite_all)

      assert sides.kind == :pipelines
      assert sides.keys == [ctx.key]
      assert sides.drafts == %{}
      assert [%{name: "Moved"}] = sides.base
      assert [moved] = sides.file
      assert step_ids(moved) == ["keep", "extra"]
      assert moved.priority == 5

      # Create only skips a pipeline the tenant has: nothing to pick.
      assert {:ok, %{keys: [], file: [same]}} =
               Importer.pick_sides(ctx.yaml, ctx.tenant.id, actor: ctx.user, mode: :create_only)

      assert same.id == ctx.saved.id
    end

    test "a picked change stays as it is saved", ctx do
      # The first import writes the change left in (X-keep); the second
      # finds it there and changes nothing.
      for {mode, counts} <- [
            update_existing: %{updated: 1, unchanged: 0},
            overwrite_all: %{updated: 0, unchanged: 1}
          ] do
        assert {:ok, %{pipelines: written}} =
                 Importer.apply_import(ctx.yaml, ctx.tenant.id, mode,
                   actor: ctx.user,
                   picks: %{ctx.key => ["step:extra", "setting:priority"]}
                 )

        assert Map.take(written, [:updated, :unchanged]) == counts

        moved = reload(ctx)
        assert step_ids(moved) == ["keep"]
        assert [%{"settings" => %{"rewrites" => [%{"set" => %{"X-keep" => "2"}}]}}] = moved.before
        assert moved.priority == 10
      end
    end

    test "a pipeline left out is neither previewed nor written", ctx do
      assert {:ok, preview} =
               Importer.validate(ctx.yaml, ctx.tenant.id,
                 actor: ctx.user,
                 mode: :overwrite_all,
                 leave_out: [ctx.key]
               )

      assert preview.valid
      assert preview.summary.pipelines == %{create: 0, update: 0, skip: 0}

      assert {:ok, %{pipelines: %{updated: 0}}} =
               Importer.apply_import(ctx.yaml, ctx.tenant.id, :overwrite_all,
                 actor: ctx.user,
                 leave_out: [ctx.key]
               )

      assert reload(ctx).revision == ctx.saved.revision
    end

    test "a change kept as a nil saved value stays nil, not the default", ctx do
      saved =
        ctx.saved
        |> Ash.Changeset.for_update(:update, %{conditions: nil}, actor: ctx.user)
        |> Ash.update!(tenant: ctx.tenant.id)

      assert saved.conditions == nil

      yaml =
        String.replace(
          ctx.yaml,
          "priority: 5\n",
          "priority: 5\nconditions:\n  - type: path\n    operator: equals\n    pattern: /x\n"
        )

      assert {:ok, %{pipelines: %{updated: 1}}} =
               Importer.apply_import(yaml, ctx.tenant.id, :overwrite_all,
                 actor: ctx.user,
                 picks: %{ctx.key => ["conditions"]}
               )

      # Overwrite all fills what the file leaves unsaid with a default
      # (`[]` here); a value kept as it is saved is said.
      assert reload(ctx).conditions == nil
    end

    test "a disabled pipeline the file writes has a card of its own", ctx do
      ctx.saved
      |> Ash.Changeset.for_update(:update, %{enabled: false}, actor: ctx.user)
      |> Ash.update!(tenant: ctx.tenant.id)

      yaml = String.replace(ctx.yaml, "enabled: true\n", "enabled: false\n")

      assert {:ok, sides} =
               Importer.pick_sides(yaml, ctx.tenant.id, actor: ctx.user, mode: :overwrite_all)

      # Not served on either side, so it runs on no host...
      assert sides.base == [] and sides.file == []
      # ...but it is written, and compared.
      assert sides.keys == [ctx.key]
      assert [%{id: id, enabled: false}] = sides.base_all
      assert to_string(id) == ctx.key
      assert [%{priority: 5, enabled: false}] = sides.file_all
    end

    test "under Create only a pick of a pipeline the tenant has is no change", ctx do
      assert {:ok, %{pipelines: %{skipped: 1}}} =
               Importer.apply_import(ctx.yaml, ctx.tenant.id, :create_only,
                 actor: ctx.user,
                 picks: %{ctx.key => ["step:extra"]}
               )

      assert reload(ctx).revision == ctx.saved.revision
    end
  end

  describe "tests" do
    setup ctx do
      existing =
        TestResource
        |> Ash.Changeset.for_create(
          :create,
          %{tenant_id: ctx.tenant.id, name: "Kept", type: :mock, status_code: 200},
          tenant: ctx.tenant.id,
          actor: ctx.user
        )
        |> Ash.create!(tenant: ctx.tenant.id)

      yaml =
        Exporter.to_yaml(%{
          "format_version" => 1,
          "resource_type" => "test",
          "id" => existing.id,
          "name" => "Kept",
          "type" => "mock",
          "response" => %{"status_code" => 201}
        })

      %{kept_test: existing, test_yaml: yaml}
    end

    test "a test left out is listed, marked, and not written", ctx do
      key = to_string(ctx.kept_test.id)

      assert {:ok, preview} =
               Importer.validate(ctx.test_yaml, ctx.tenant.id,
                 actor: ctx.user,
                 mode: :update_existing,
                 leave_out_tests: [key]
               )

      assert [%{key: ^key, left_out: true, action: :update}] = preview.changes
      assert preview.summary.tests == %{create: 0, update: 0, skip: 0}

      assert {:ok, %{tests: %{updated: 0}}} =
               Importer.apply_import(ctx.test_yaml, ctx.tenant.id, :update_existing,
                 actor: ctx.user,
                 leave_out_tests: [key]
               )

      assert Ash.get!(TestResource, ctx.kept_test.id, tenant: ctx.tenant.id, authorize?: false).status_code ==
               200

      assert {:ok, %{tests: %{updated: 1}}} =
               Importer.apply_import(ctx.test_yaml, ctx.tenant.id, :update_existing,
                 actor: ctx.user
               )
    end
  end

  describe "settings" do
    setup ctx do
      yaml =
        Exporter.to_yaml(%{
          "format_version" => 1,
          "resource_type" => "tenant_settings",
          "recording" => %{
            "recording_mode" => "record_selected",
            "recorded_hosts" => ctx.tenant.recorded_hosts || []
          },
          "masking" => %{"mask_headers" => ["x-import-secret"]}
        })

      %{settings_yaml: yaml}
    end

    test "the preview lists the fields that differ, by section", ctx do
      assert {:ok, preview} = Importer.validate(ctx.settings_yaml, ctx.tenant.id, actor: ctx.user)

      sections = Map.new(preview.settings_changes, &{&1.section, &1.fields})

      assert [%{field: "recording_mode", from: from, to: "record_selected"}] =
               sections["recording"]

      assert from == to_string(ctx.tenant.recording_mode)
      assert [%{field: "mask_headers", to: ["x-import-secret"]}] = sections["masking"]
    end

    test "a field left out stays as it is here, a section left out whole", ctx do
      # Recording keeps only what the tenant has: it is not written.
      assert {:ok, %{settings: %{updated: 1, unchanged: 1, failed: 0}}} =
               Importer.apply_import(ctx.settings_yaml, ctx.tenant.id, :update_existing,
                 actor: ctx.user,
                 leave_out_settings: ["recording.recording_mode"]
               )

      tenant = Ash.get!(Tenant, ctx.tenant.id, authorize?: false)
      assert tenant.recording_mode == ctx.tenant.recording_mode
      assert tenant.mask_headers == ["x-import-secret"]

      # Everything left out: nothing of the block is counted or written.
      assert {:ok, preview} =
               Importer.validate(ctx.settings_yaml, ctx.tenant.id,
                 actor: ctx.user,
                 leave_out_settings: ["recording", "masking"]
               )

      assert preview.summary.settings == %{update: 0}
      # Still listed, so that it can be ticked back in.
      assert Enum.any?(preview.settings_changes, &(&1.section == "recording"))
    end
  end
end
