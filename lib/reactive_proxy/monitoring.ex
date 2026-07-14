defmodule ReactiveProxy.Monitoring do
  @moduledoc """
  The Monitoring domain handles cleanup statistics and monitoring data.
  """

  use Ash.Domain

  resources do
    resource ReactiveProxy.Monitoring.CleanupStats
    resource ReactiveProxy.Monitoring.InstanceRegistry
  end
end
