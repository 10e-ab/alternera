defmodule ReactiveProxy.ExportImport.UnknownPluginImportTest do
  @moduledoc """
  An exported pipeline whose step names a plugin this installation does not
  have is imported with that step kept: the step is stored as it came, is
  shown unavailable and never runs, and the preview warns about it.
  """
  use ReactiveProxy.DataCase, async: true

  import ExUnit.CaptureLog

  alias ReactiveProxy.ExportImport.{Exporter, Importer}
  alias ReactiveProxy.PipelineFactory
  alias ReactiveProxy.Pipelines.Flow
  alias ReactiveProxy.Pipelines.FlowCheck
  alias ReactiveProxy.Pipelines.Pipeline
  alias ReactiveProxy.Pipelines.Step
  alias ReactiveProxy.TestHelpers

  @request_rewrite %{
    "plugin" => "rewrite",
    "settings" => %{"rewrites" => [%{"type" => "headers", "add" => %{"X-Via" => "proxy"}}]}
  }
  @unknown %{"plugin" => "future_plugin", "settings" => %{"level" => 3}}

  setup do
    # config/test.exs silences the logger; the import's log line is part of the contract.
    Logger.put_module_level(FlowCheck, :warning)
    on_exit(fn -> Logger.delete_module_level(FlowCheck) end)
    %{source: TestHelpers.create_tenant(), target: TestHelpers.create_tenant()}
  end

  # The export of a pipeline made on an installation that had `future_plugin`.
  defp document(tenant) do
    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        PipelineFactory.to_flow(%{
          tenant_id: tenant.id,
          name: "From elsewhere",
          host_pattern: "^api\\.example\\.com$",
          on_receive: [@request_rewrite]
        })
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    pipeline
    |> Map.update!(:before, &[@unknown | &1])
    |> Exporter.export_pipeline()
    |> Exporter.to_yaml()
  end

  defp read_all(tenant), do: Ash.read!(Pipeline, authorize?: false, tenant: tenant.id)

  test "the preview warns that the step will be kept but not run", %{source: s, target: t} do
    assert {:ok, preview} = Importer.validate(document(s), t.id)
    assert preview.valid

    assert Enum.any?(
             preview.warnings,
             &(&1 =~ "From elsewhere" and &1 =~ "future_plugin" and &1 =~ "not installed")
           ),
           inspect(preview.warnings)
  end

  test "the pipeline is imported with the step kept", %{source: s, target: t} do
    document = document(s)

    log =
      capture_log(fn ->
        assert {:ok, %{pipelines: %{created: 1}}} =
                 Importer.apply_import(document, t.id, :create_only)
      end)

    assert [imported] = read_all(t)
    assert request_side(imported) == with_ids([@unknown, @request_rewrite])
    assert log =~ "future_plugin"
  end

  test "an update by import keeps the step too", %{source: s, target: t} do
    document = document(s)
    capture_log(fn -> Importer.apply_import(document, t.id, :create_only) end)

    capture_log(fn ->
      assert {:ok, %{pipelines: %{updated: 1}}} =
               Importer.apply_import(document, t.id, :overwrite_all)
    end)

    assert [imported] = read_all(t)
    assert request_side(imported) == with_ids([@unknown, @request_rewrite])
  end

  defp request_side(pipeline), do: Flow.split(pipeline).request

  # The request-side steps as stored: every step written without a step id
  # gets its default.
  defp with_ids(steps), do: Step.assign_ids(steps)
end
