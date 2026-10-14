defmodule ReactiveProxy.Telemetry do
  @moduledoc """
  The Telemetry domain handles performance metrics and telemetry data.
  """

  use Ash.Domain

  resources do
    resource ReactiveProxy.Telemetry.PerformanceMetricSnapshot
    resource ReactiveProxy.Telemetry.SystemMetricSnapshot
    resource ReactiveProxy.Telemetry.PipelineMetricSnapshot
  end
end
