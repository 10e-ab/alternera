defmodule Alternera.Monitoring do
  @moduledoc """
  The Monitoring domain handles cleanup statistics and monitoring data.
  """

  use Ash.Domain

  resources do
    resource Alternera.Monitoring.CleanupStats
    resource Alternera.Monitoring.InstanceRegistry
  end
end
