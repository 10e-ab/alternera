defmodule Alternera.Pipelines.TriggersTransferTest do
  @moduledoc """
  Triggers moved between tenants (`Pipelines.Triggers.Transfer`): in a
  pipeline's export and import, and frozen in a release that writes them
  when it is activated. A new one always arrives disabled; one that exists
  keeps whether it is on.
  """

  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Accounts.Client
  alias Alternera.ExportImport.Archive
  alias Alternera.ExportImport.Exporter
  alias Alternera.ExportImport.Importer
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Releases
  alias Alternera.Pipelines.Trigger
  alias Alternera.SettingsCache

  setup do
    {:ok, _pid} = SettingsCache.start_test_instance(self())

    dev = create_tenant()
    prod = create_tenant()
    dev_user = create_user(%{current_tenant_id: dev.id})
    prod_user = create_user(%{current_tenant_id: prod.id})

    SettingsCache.update_tenant_settings_sync(dev.id, dev)
    SettingsCache.update_tenant_settings_sync(prod.id, prod)

    # The same consumer user in both, under different ids.
    dev_runner =
      create_client(dev, %{display_name: "queue-runner", pipelines_may_act_as: true})

    create_client(prod, %{display_name: "queue-runner", pipelines_may_act_as: true})

    %{dev: dev, prod: prod, dev_user: dev_user, prod_user: prod_user, dev_runner: dev_runner}
  end

  defp pipeline!(tenant, user, name \\ "Consumer") do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: name,
        host_pattern: "queue.invalid",
        private: true,
        implementation: [
          %{"id" => "return", "plugin" => "return", "settings" => %{"value" => ""}}
        ]
      },
      tenant: tenant.id,
      actor: user
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp trigger!(ctx, pipeline, attrs \\ %{}) do
    Trigger
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: ctx.dev.id,
          name: "orders-consumer",
          pipeline_id: pipeline.id,
          as_client_id: ctx.dev_runner.id,
          enabled: true,
          mode: :continuous,
          max_parallel: 3,
          record_runs: false
        },
        attrs
      ),
      authorize?: false
    )
    |> Ash.create!(authorize?: false)
  end

  @source %{
    mode: :source,
    interval_ms: nil,
    source: "memory_queue",
    source_settings: %{"queue" => "orders"}
  }

  # A schedule in prod with the name of dev's trigger, on a pipeline of its
  # own.
  defp prod_schedule!(ctx) do
    pipeline = pipeline!(ctx.prod, ctx.prod_user, "Prod schedule")
    [runner] = Client.granted_clients(ctx.prod.id)

    trigger!(ctx, pipeline, %{tenant_id: ctx.prod.id, as_client_id: runner.id})
  end

  defp triggers(tenant),
    do: Trigger.list_for_tenant!(tenant.id, authorize?: false, tenant: tenant.id)

  defp pipeline_yaml(pipeline) do
    pipeline
    |> Exporter.export_pipeline(nil, nil, triggers: :read)
    |> Exporter.to_yaml()
  end

  defp import!(yaml, tenant, user, mode \\ :create_only),
    do: Importer.apply_import(yaml, tenant.id, mode, actor: user)

  describe "a pipeline's export" do
    test "carries its triggers with the client by name; a version has none", ctx do
      pipeline = pipeline!(ctx.dev, ctx.dev_user)
      trigger!(ctx, pipeline)

      assert %{"triggers" => [doc]} =
               Exporter.export_pipeline(pipeline, nil, nil, triggers: :read)

      assert %{
               "name" => "orders-consumer",
               "mode" => "continuous",
               "max_parallel" => 3,
               "enabled" => true,
               "as_client_name" => "queue-runner"
             } = doc

      refute Map.has_key?(Exporter.export_pipeline(pipeline, %{}, %{}), "triggers")
    end
  end

  describe "an import" do
    test "creates a trigger disabled, under the user of the same name", ctx do
      pipeline = pipeline!(ctx.dev, ctx.dev_user)
      trigger!(ctx, pipeline)

      assert {:ok, %{triggers: %{created: 1, failed: 0}}} =
               import!(pipeline_yaml(pipeline), ctx.prod, ctx.prod_user)

      [landed] = triggers(ctx.prod)
      [prod_pipeline] = Ash.read!(Pipeline, tenant: ctx.prod.id, authorize?: false)
      [prod_runner] = Client.granted_clients(ctx.prod.id)

      assert %{enabled: false, mode: :continuous, max_parallel: 3, record_runs: false} = landed
      assert landed.pipeline_id == prod_pipeline.id
      assert landed.as_client_id == prod_runner.id
    end

    test "reads a file exported while triggers were called schedules", ctx do
      pipeline = pipeline!(ctx.dev, ctx.dev_user)
      trigger!(ctx, pipeline)

      {docs, exported} =
        pipeline |> Exporter.export_pipeline(nil, nil, triggers: :read) |> Map.pop!("triggers")

      yaml = exported |> Map.put("schedules", docs) |> Exporter.to_yaml()

      assert {:ok, %{triggers: %{created: 1, failed: 0}}} = import!(yaml, ctx.prod, ctx.prod_user)
      assert [%{name: "orders-consumer", mode: :continuous, enabled: false}] = triggers(ctx.prod)
    end

    test "updates one that exists and keeps whether it is on", ctx do
      pipeline = pipeline!(ctx.dev, ctx.dev_user)
      dev_trigger = trigger!(ctx, pipeline)
      {:ok, _} = import!(pipeline_yaml(pipeline), ctx.prod, ctx.prod_user)

      [landed] = triggers(ctx.prod)

      landed
      |> Ash.Changeset.for_update(:update, %{enabled: true}, authorize?: false)
      |> Ash.update!(authorize?: false)

      dev_trigger
      |> Ash.Changeset.for_update(:update, %{max_parallel: 5}, authorize?: false)
      |> Ash.update!(authorize?: false)

      assert {:ok, %{triggers: %{updated: 1}}} =
               import!(pipeline_yaml(pipeline), ctx.prod, ctx.prod_user, :overwrite_all)

      assert [%{enabled: true, max_parallel: 5}] = triggers(ctx.prod)

      assert {:ok, %{triggers: %{unchanged: 1}}} =
               import!(pipeline_yaml(pipeline), ctx.prod, ctx.prod_user, :overwrite_all)
    end

    test "says which trigger failed when its client is missing", ctx do
      pipeline = pipeline!(ctx.dev, ctx.dev_user)
      trigger!(ctx, pipeline)
      third = create_tenant()
      user = create_user(%{current_tenant_id: third.id})
      SettingsCache.update_tenant_settings_sync(third.id, third)

      assert {:ok, %{triggers: %{failed: 1, errors: [error]}}} =
               import!(pipeline_yaml(pipeline), third, user)

      assert error =~ "orders-consumer"
      assert error =~ "queue-runner"
      assert triggers(third) == []
    end
  end

  describe "a trigger the file does not list" do
    # Dev's pipeline with two triggers, landed in prod; then dev loses one.
    defp two_then_one(ctx) do
      pipeline = pipeline!(ctx.dev, ctx.dev_user)
      trigger!(ctx, pipeline)
      nightly = trigger!(ctx, pipeline, %{name: "nightly"})

      assert {:ok, %{triggers: %{created: 2}}} =
               import!(pipeline_yaml(pipeline), ctx.prod, ctx.prod_user)

      Ash.destroy!(nightly, authorize?: false)
      pipeline
    end

    defp names(tenant), do: tenant |> triggers() |> Enum.map(& &1.name) |> Enum.sort()

    test "an export always writes the key, empty for a pipeline without triggers", ctx do
      pipeline = pipeline!(ctx.dev, ctx.dev_user)

      assert %{"triggers" => []} = Exporter.export_pipeline(pipeline, nil, nil, triggers: :read)
      assert pipeline_yaml(pipeline) =~ "triggers: []"
    end

    test "is removed under Overwrite all, and the preview says so first", ctx do
      pipeline = two_then_one(ctx)
      yaml = pipeline_yaml(pipeline)

      {:ok, preview} =
        Importer.validate(yaml, ctx.prod.id, mode: :overwrite_all, actor: ctx.prod_user)

      assert [warning] = Enum.filter(preview.warnings, &(&1 =~ "Overwrite all removes"))
      assert warning =~ "nightly"
      assert warning =~ "Consumer"

      assert {:ok, %{triggers: %{removed: 1, unchanged: 1, failed: 0}}} =
               import!(yaml, ctx.prod, ctx.prod_user, :overwrite_all)

      assert names(ctx.prod) == ["orders-consumer"]
    end

    test "an empty list removes them all under Overwrite all", ctx do
      pipeline = two_then_one(ctx)
      [last] = triggers(ctx.dev)
      Ash.destroy!(last, authorize?: false)

      assert {:ok, %{triggers: %{removed: 2}}} =
               import!(pipeline_yaml(pipeline), ctx.prod, ctx.prod_user, :overwrite_all)

      assert triggers(ctx.prod) == []
    end

    test "is kept under Update existing, and the preview is silent", ctx do
      pipeline = two_then_one(ctx)
      yaml = pipeline_yaml(pipeline)

      {:ok, preview} =
        Importer.validate(yaml, ctx.prod.id, mode: :update_existing, actor: ctx.prod_user)

      refute Enum.any?(preview.warnings, &(&1 =~ "removes"))

      assert {:ok, %{triggers: %{unchanged: 1} = counts}} =
               import!(yaml, ctx.prod, ctx.prod_user, :update_existing)

      assert counts.removed == 0
      assert names(ctx.prod) == ["nightly", "orders-consumer"]
    end

    test "is kept under Overwrite all when the file has no triggers key", ctx do
      pipeline = two_then_one(ctx)

      yaml =
        pipeline
        |> Exporter.export_pipeline(nil, nil, triggers: :read)
        |> Map.delete("triggers")
        |> Exporter.to_yaml()

      {:ok, preview} =
        Importer.validate(yaml, ctx.prod.id, mode: :overwrite_all, actor: ctx.prod_user)

      refute Enum.any?(preview.warnings, &(&1 =~ "removes its trigger"))

      assert {:ok, results} = import!(yaml, ctx.prod, ctx.prod_user, :overwrite_all)
      refute Map.has_key?(results, :triggers)
      assert names(ctx.prod) == ["nightly", "orders-consumer"]
    end

    test "one the file lists under another of its pipelines moves, and no warning says removed",
         ctx do
      first = pipeline!(ctx.dev, ctx.dev_user, "First")
      second = pipeline!(ctx.dev, ctx.dev_user, "Second")
      trigger!(ctx, first)
      nightly = trigger!(ctx, second, %{name: "nightly"})

      archive = fn ->
        pipelines = Ash.read!(Pipeline, tenant: ctx.dev.id, authorize?: false)

        {:ok, zip} =
          Archive.create_archive([], pipelines, ctx.dev, include_settings: false)

        zip
      end

      assert {:ok, %{triggers: %{created: 2}}} = import!(archive.(), ctx.prod, ctx.prod_user)
      landed = Enum.find(triggers(ctx.prod), &(&1.name == "nightly"))

      # Dev moves "nightly" from Second to First.
      Ash.destroy!(nightly, authorize?: false)
      trigger!(ctx, first, %{name: "nightly"})
      zip = archive.()

      {:ok, preview} =
        Importer.validate(zip, ctx.prod.id, mode: :overwrite_all, actor: ctx.prod_user)

      refute Enum.any?(preview.warnings, &(&1 =~ "removes its trigger")),
             inspect(preview.warnings)

      assert {:ok, %{triggers: %{removed: 0, failed: 0}}} =
               import!(zip, ctx.prod, ctx.prod_user, :overwrite_all)

      # The same trigger, on the other pipeline: moved, not deleted and
      # made again.
      assert names(ctx.prod) == ["nightly", "orders-consumer"]
      moved = Enum.find(triggers(ctx.prod), &(&1.name == "nightly"))
      assert moved.id == landed.id

      [prod_first] =
        Pipeline
        |> Ash.read!(tenant: ctx.prod.id, authorize?: false)
        |> Enum.filter(&(&1.name == "First"))

      assert moved.pipeline_id == prod_first.id
    end

    test "another pipeline's trigger is never removed", ctx do
      pipeline = two_then_one(ctx)
      other = pipeline!(ctx.prod, ctx.prod_user, "Prod only")
      [runner] = Client.granted_clients(ctx.prod.id)

      trigger!(ctx, other, %{tenant_id: ctx.prod.id, as_client_id: runner.id, name: "prod-own"})

      assert {:ok, %{triggers: %{removed: 1}}} =
               import!(pipeline_yaml(pipeline), ctx.prod, ctx.prod_user, :overwrite_all)

      assert names(ctx.prod) == ["orders-consumer", "prod-own"]
    end
  end

  describe "a trigger of the other kind under the same name" do
    test "is left as it is by an import, which says why", ctx do
      pipeline = pipeline!(ctx.dev, ctx.dev_user)
      trigger!(ctx, pipeline, @source)
      prod_schedule!(ctx)

      assert {:ok, %{triggers: %{failed: 1, errors: [error]}}} =
               import!(pipeline_yaml(pipeline), ctx.prod, ctx.prod_user, :overwrite_all)

      assert error =~ "the trigger orders-consumer here is a schedule"
      assert error =~ "the file's is a source trigger"
      assert [%{mode: :continuous}] = triggers(ctx.prod)
    end

    test "refuses a release's activation, naming the trigger", ctx do
      {:ok, dev} = Releases.turn_on(ctx.dev, ctx.dev_user)
      pipeline = pipeline!(dev, ctx.dev_user)
      trigger!(ctx, pipeline, @source)
      {:ok, release} = Releases.create(dev.id, ctx.dev_user, name: "Consumer")
      {:ok, map} = Exporter.export_release(release, :unmasked)

      {:ok, prod} = Releases.turn_on(ctx.prod, ctx.prod_user)
      prod_schedule!(%{ctx | prod: prod})
      assert {:ok, %{release: number}} = import!(Exporter.to_yaml(map), prod, ctx.prod_user)

      [ready] =
        Enum.filter(elem(Releases.list(prod.id, ctx.prod_user), 1), &(&1.number == number))

      assert {:error, {:trigger_kinds, [clash]}} =
               Releases.activate(prod, ready.id, ctx.prod_user)

      assert clash == %{name: "orders-consumer", existing: :schedule, file: :source}
      assert [%{mode: :continuous}] = triggers(prod)
    end
  end

  describe "a release" do
    test "writes the triggers it froze when it is activated, a new one disabled", ctx do
      {:ok, dev} = Releases.turn_on(ctx.dev, ctx.dev_user)
      pipeline = pipeline!(dev, ctx.dev_user)
      dev_trigger = trigger!(ctx, pipeline)

      {:ok, release} = Releases.create(dev.id, ctx.dev_user, name: "Consumer")

      # Changed after the release was made: the file holds what it froze.
      dev_trigger
      |> Ash.Changeset.for_update(:update, %{max_parallel: 9}, authorize?: false)
      |> Ash.update!(authorize?: false)

      {:ok, map} = Exporter.export_release(release, :unmasked)
      assert %{"pipelines" => [%{"triggers" => [%{"max_parallel" => 3}]}]} = map

      {:ok, prod} = Releases.turn_on(ctx.prod, ctx.prod_user)

      assert {:ok, %{release: number}} =
               import!(Exporter.to_yaml(map), prod, ctx.prod_user)

      # Ready, not live: nothing is written yet.
      assert triggers(prod) == []

      [ready] =
        Enum.filter(elem(Releases.list(prod.id, ctx.prod_user), 1), &(&1.number == number))

      {:ok, _activated} = Releases.activate(prod, ready.id, ctx.prod_user)

      assert [%{name: "orders-consumer", enabled: false, max_parallel: 3}] = triggers(prod)
    end
  end
end
