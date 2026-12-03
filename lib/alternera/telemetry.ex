defmodule Alternera.Telemetry do
  @moduledoc """
  The Telemetry domain handles performance metrics and telemetry data.
  """

  use Boundary,
    top_level?: true,
    deps: [Alternera, Alternera.Proxy],
    exports: :all

  use Ash.Domain

  resources do
    resource Alternera.Telemetry.PerformanceMetricSnapshot
    resource Alternera.Telemetry.SystemMetricSnapshot
    resource Alternera.Telemetry.PipelineMetricSnapshot
  end
end
