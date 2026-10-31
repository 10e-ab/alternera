defmodule AlterneraProxy.Telemetry do
  @moduledoc """
  The Telemetry domain handles performance metrics and telemetry data.
  """

  use AlterneraProxy.DomainBoundary,
    top_level?: true,
    deps: [AlterneraProxy, AlterneraProxy.Proxy],
    exports: :all

  use Ash.Domain

  resources do
    resource AlterneraProxy.Telemetry.PerformanceMetricSnapshot
    resource AlterneraProxy.Telemetry.SystemMetricSnapshot
    resource AlterneraProxy.Telemetry.PipelineMetricSnapshot
  end
end
