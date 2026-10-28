defmodule AlterneraProxy.Telemetry do
  @moduledoc """
  The Telemetry domain handles performance metrics and telemetry data.
  """

  use Ash.Domain

  resources do
    resource AlterneraProxy.Telemetry.PerformanceMetricSnapshot
    resource AlterneraProxy.Telemetry.SystemMetricSnapshot
    resource AlterneraProxy.Telemetry.PipelineMetricSnapshot
  end
end
