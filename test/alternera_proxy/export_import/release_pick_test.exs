defmodule AlterneraProxy.ExportImport.ReleasePickTest do
  @moduledoc """
  Choosing what of a release file to import: the file compared with what
  is live (`Importer.pick_sides/3`), and an import that leaves pipelines
  out and keeps single changes as they are live (`:leave_out`, `:picks`).
  """

  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.ExportImport.Exporter
  alias AlterneraProxy.ExportImport.Importer
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Releases
  alias AlterneraProxy.SettingsCache

  defp rewrite(id, value) do
    %{
      "id" => id,
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-#{id}" => value}}]}
    }
  end

  defp pipeline!(tenant, user, name, attrs) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: name,
          host_pattern: "#{String.downcase(name)}.example.com",
          priority: 10,
          implementation: [%{"id" => "upstream", "plugin" => "upstream"}]
        },
        attrs
      ),
      tenant: tenant.id,
      actor: user
    )
    |> Ash.create!(tenant: tenant.id)
  end

  setup do
    {:ok, _pid} = SettingsCache.start_test_instance(self())

    dev = create_tenant()
    prod = create_tenant()
    dev_user = create_user(%{current_tenant_id: dev.id})
    prod_user = create_user(%{current_tenant_id: prod.id})
    SettingsCache.update_tenant_settings_sync(dev.id, dev)
    SettingsCache.update_tenant_settings_sync(prod.id, prod)
    {:ok, dev} = Releases.turn_on(dev, dev_user)
    {:ok, prod} = Releases.turn_on(prod, prod_user)

    # Live in prod: Moved with one step.
    live = pipeline!(prod, prod_user, "Moved", %{before: [rewrite("keep", "1")]})
    {:ok, first} = Releases.create(prod.id, prod_user)
    {:ok, _active} = Releases.activate(prod, first.id, prod_user)

    # The release from dev: Moved changed and with a step more, and Other.
    pipeline!(dev, dev_user, "Moved", %{
      priority: 5,
      before: [rewrite("keep", "2"), rewrite("extra", "1")]
    })

    other = pipeline!(dev, dev_user, "Other", %{})
    {:ok, release} = Releases.create(dev.id, dev_user, name: "From dev")
    {:ok, map} = Exporter.export_release(release, :unmasked)

    %{
      prod: prod,
      user: prod_user,
      live: live,
      other_key: to_string(other.id),
      yaml: Exporter.to_yaml(map)
    }
  end

  defp step_ids(pipeline), do: Enum.map(pipeline.before, & &1["id"])

  test "the file is laid over what is live, each pipeline under its key", ctx do
    assert {:ok, sides} = Importer.pick_sides(ctx.yaml, ctx.prod.id, actor: ctx.user)

    moved_key = to_string(ctx.live.id)
    assert Enum.sort(sides.keys) == Enum.sort([moved_key, ctx.other_key])
    assert sides.names == %{moved_key => "Moved", ctx.other_key => "Other"}
    assert sides.drafts == %{}

    assert [%{id: ^moved_key}] = sides.base
    file = Map.new(sides.file, &{&1.id, &1})
    assert step_ids(file[moved_key]) == ["keep", "extra"]
    assert file[moved_key].priority == 5
    assert Map.has_key?(file, ctx.other_key)
  end

  test "a save that is not live is noted only when the file differs from it", ctx do
    moved_key = to_string(ctx.live.id)

    # Saved in prod since it went live, and not what the file holds.
    ctx.live
    |> Ash.Changeset.for_update(:update, %{priority: 7}, actor: ctx.user, tenant: ctx.prod.id)
    |> Ash.update!(tenant: ctx.prod.id)

    assert {:ok, %{drafts: drafts}} = Importer.pick_sides(ctx.yaml, ctx.prod.id, actor: ctx.user)
    assert Map.keys(drafts) == [moved_key]

    # The file imported: what is saved is now the file, still not live.
    assert {:ok, %{release: _number}} =
             Importer.apply_import(ctx.yaml, ctx.prod.id, :create_only, actor: ctx.user)

    assert {:ok, %{drafts: drafts}} = Importer.pick_sides(ctx.yaml, ctx.prod.id, actor: ctx.user)
    assert drafts == %{}
  end

  test "a pipeline left out is not written, a picked change stays as it is live", ctx do
    moved_key = to_string(ctx.live.id)

    assert {:ok, %{release: number, pipelines: %{created: 0, updated: 1}}} =
             Importer.apply_import(ctx.yaml, ctx.prod.id, :create_only,
               actor: ctx.user,
               leave_out: [ctx.other_key],
               picks: %{moved_key => ["step:extra", "setting:priority"]}
             )

    assert [moved] = Ash.read!(Pipeline, tenant: ctx.prod.id, authorize?: false)
    assert step_ids(moved) == ["keep"]
    assert [%{"settings" => %{"rewrites" => [%{"set" => %{"X-keep" => "2"}}]}}] = moved.before
    assert moved.priority == 10

    {:ok, [landed | _older]} = Releases.list(ctx.prod.id, ctx.user)
    assert landed.number == number
    assert landed.selection == %{moved_key => moved.revision}
  end

  test "the preview checks what is ticked: a refused change kept as live clears", ctx do
    yaml = String.replace(ctx.yaml, "priority: 5\n", "priority: 4242\n")
    moved_key = to_string(ctx.live.id)

    assert {:ok, %{valid: false, errors: [error]}} =
             Importer.validate(yaml, ctx.prod.id, actor: ctx.user)

    assert error =~ "priority"

    assert {:ok, %{valid: true}} =
             Importer.validate(yaml, ctx.prod.id,
               actor: ctx.user,
               picks: %{moved_key => ["setting:priority"]}
             )

    assert {:ok, %{valid: false, errors: ["Nothing to import" <> _ | _file_errors]}} =
             Importer.validate(yaml, ctx.prod.id,
               actor: ctx.user,
               leave_out: [moved_key, ctx.other_key]
             )
  end

  test "nothing is written when everything is left out or a pick cannot go back", ctx do
    moved_key = to_string(ctx.live.id)

    assert {:error, ["Nothing to import" <> _]} =
             Importer.apply_import(ctx.yaml, ctx.prod.id, :create_only,
               actor: ctx.user,
               leave_out: [moved_key, ctx.other_key]
             )

    # Other is not live here: it has nothing of its own to keep.
    assert {:error, [message]} =
             Importer.apply_import(ctx.yaml, ctx.prod.id, :create_only,
               actor: ctx.user,
               picks: %{ctx.other_key => ["setting:priority"]}
             )

    assert message =~ "Other"

    assert [%{name: "Moved", revision: revision}] =
             Ash.read!(Pipeline, tenant: ctx.prod.id, authorize?: false)

    assert revision == ctx.live.revision
  end
end
