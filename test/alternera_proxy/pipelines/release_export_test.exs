defmodule AlterneraProxy.Pipelines.ReleaseExportTest do
  @moduledoc """
  A release moved between tenants: exported at its pinned revisions, imported
  as a ready release, live only once activated.
  """

  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.ExportImport.Exporter
  alias AlterneraProxy.ExportImport.Importer
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Releases
  alias AlterneraProxy.SettingsCache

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
        implementation: [%{"id" => "upstream", "plugin" => "upstream"}]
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
    assert {:ok, %{release: number}} = import!(yaml, prod, ctx.prod_user)

    [row] = Ash.read!(Pipeline, tenant: prod.id, authorize?: false)
    assert row.priority == 10
    assert number == 2
  end

  test "it lands ready, is previewable, and is live once activated", ctx do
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

    {:ok, prod} = Releases.set_preview_release(prod, ready.id, ctx.prod_user)
    assert {:ok, [%{name: "Moved"}]} = Releases.preview_pipelines(prod.id)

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

  defp import!(yaml, tenant, user),
    do: Importer.apply_import(yaml, tenant.id, :create_only, actor: user)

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
        implementation: [%{"id" => "upstream", "plugin" => "upstream"}]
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

    assert Enum.take(keys, 7) ==
             ~w(format_version resource_type name note number exported_at pipelines)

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

  test "a proxy user the target does not have is named in the preview", ctx do
    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: ctx.dev.id,
          name: "Acts as",
          host_pattern: "moved.example.com",
          priority: 60,
          implementation: [%{"id" => "upstream", "plugin" => "upstream"}]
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
          "          proxy_user_id: #{stray}\n" <>
          "          url: http://moved.example.com/\n" <>
          "      - id: upstream\n"
      )

    assert with_step =~ stray
    assert Enum.any?(warnings(with_step, ctx.prod, ctx.prod_user), &(&1 =~ stray))
  end
end
