defmodule AlterneraProxy.Pipelines.SchedulesTransferTest do
  @moduledoc """
  Schedules moved between tenants (`Pipelines.Schedules.Transfer`): in a
  pipeline's export and import, and frozen in a release that writes them
  when it is activated. A new one always arrives disabled; one that exists
  keeps whether it is on.
  """

  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.ProxyUser
  alias AlterneraProxy.ExportImport.Exporter
  alias AlterneraProxy.ExportImport.Importer
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Releases
  alias AlterneraProxy.Pipelines.Schedule
  alias AlterneraProxy.SettingsCache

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
      create_proxy_user(dev, %{display_name: "queue-runner", pipelines_may_act_as: true})

    create_proxy_user(prod, %{display_name: "queue-runner", pipelines_may_act_as: true})

    %{dev: dev, prod: prod, dev_user: dev_user, prod_user: prod_user, dev_runner: dev_runner}
  end

  defp pipeline!(tenant, user) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "Consumer",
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

  defp schedule!(ctx, pipeline, attrs \\ %{}) do
    Schedule
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: ctx.dev.id,
          name: "orders-consumer",
          pipeline_id: pipeline.id,
          proxy_user_id: ctx.dev_runner.id,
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

  defp schedules(tenant),
    do: Schedule.list_for_tenant!(tenant.id, authorize?: false, tenant: tenant.id)

  defp pipeline_yaml(pipeline) do
    pipeline
    |> Exporter.export_pipeline(nil, nil, schedules: :read)
    |> Exporter.to_yaml()
  end

  defp import!(yaml, tenant, user, mode \\ :create_only),
    do: Importer.apply_import(yaml, tenant.id, mode, actor: user)

  describe "a pipeline's export" do
    test "carries its schedules with the proxy user by name; a version has none", ctx do
      pipeline = pipeline!(ctx.dev, ctx.dev_user)
      schedule!(ctx, pipeline)

      assert %{"schedules" => [doc]} =
               Exporter.export_pipeline(pipeline, nil, nil, schedules: :read)

      assert %{
               "name" => "orders-consumer",
               "mode" => "continuous",
               "max_parallel" => 3,
               "enabled" => true,
               "proxy_user_name" => "queue-runner"
             } = doc

      refute Map.has_key?(Exporter.export_pipeline(pipeline, %{}, %{}), "schedules")
    end
  end

  describe "an import" do
    test "creates a schedule disabled, under the user of the same name", ctx do
      pipeline = pipeline!(ctx.dev, ctx.dev_user)
      schedule!(ctx, pipeline)

      assert {:ok, %{schedules: %{created: 1, failed: 0}}} =
               import!(pipeline_yaml(pipeline), ctx.prod, ctx.prod_user)

      [landed] = schedules(ctx.prod)
      [prod_pipeline] = Ash.read!(Pipeline, tenant: ctx.prod.id, authorize?: false)
      [prod_runner] = ProxyUser.granted_proxy_users(ctx.prod.id)

      assert %{enabled: false, mode: :continuous, max_parallel: 3, record_runs: false} = landed
      assert landed.pipeline_id == prod_pipeline.id
      assert landed.proxy_user_id == prod_runner.id
    end

    test "updates one that exists and keeps whether it is on", ctx do
      pipeline = pipeline!(ctx.dev, ctx.dev_user)
      dev_schedule = schedule!(ctx, pipeline)
      {:ok, _} = import!(pipeline_yaml(pipeline), ctx.prod, ctx.prod_user)

      [landed] = schedules(ctx.prod)

      landed
      |> Ash.Changeset.for_update(:update, %{enabled: true}, authorize?: false)
      |> Ash.update!(authorize?: false)

      dev_schedule
      |> Ash.Changeset.for_update(:update, %{max_parallel: 5}, authorize?: false)
      |> Ash.update!(authorize?: false)

      assert {:ok, %{schedules: %{updated: 1}}} =
               import!(pipeline_yaml(pipeline), ctx.prod, ctx.prod_user, :overwrite_all)

      assert [%{enabled: true, max_parallel: 5}] = schedules(ctx.prod)

      assert {:ok, %{schedules: %{unchanged: 1}}} =
               import!(pipeline_yaml(pipeline), ctx.prod, ctx.prod_user, :overwrite_all)
    end

    test "says which schedule failed when its proxy user is missing", ctx do
      pipeline = pipeline!(ctx.dev, ctx.dev_user)
      schedule!(ctx, pipeline)
      third = create_tenant()
      user = create_user(%{current_tenant_id: third.id})
      SettingsCache.update_tenant_settings_sync(third.id, third)

      assert {:ok, %{schedules: %{failed: 1, errors: [error]}}} =
               import!(pipeline_yaml(pipeline), third, user)

      assert error =~ "orders-consumer"
      assert error =~ "queue-runner"
      assert schedules(third) == []
    end
  end

  describe "a release" do
    test "writes the schedules it froze when it is activated, a new one disabled", ctx do
      {:ok, dev} = Releases.turn_on(ctx.dev, ctx.dev_user)
      pipeline = pipeline!(dev, ctx.dev_user)
      dev_schedule = schedule!(ctx, pipeline)

      {:ok, release} = Releases.create(dev.id, ctx.dev_user, name: "Consumer")

      # Changed after the release was made: the file holds what it froze.
      dev_schedule
      |> Ash.Changeset.for_update(:update, %{max_parallel: 9}, authorize?: false)
      |> Ash.update!(authorize?: false)

      {:ok, map} = Exporter.export_release(release, :unmasked)
      assert %{"pipelines" => [%{"schedules" => [%{"max_parallel" => 3}]}]} = map

      {:ok, prod} = Releases.turn_on(ctx.prod, ctx.prod_user)

      assert {:ok, %{release: number}} =
               import!(Exporter.to_yaml(map), prod, ctx.prod_user)

      # Ready, not live: nothing is written yet.
      assert schedules(prod) == []

      [ready] =
        Enum.filter(elem(Releases.list(prod.id, ctx.prod_user), 1), &(&1.number == number))

      {:ok, _activated} = Releases.activate(prod, ready.id, ctx.prod_user)

      assert [%{name: "orders-consumer", enabled: false, max_parallel: 3}] = schedules(prod)
    end
  end
end
