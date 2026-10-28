defmodule AlterneraProxy.Monitoring do
  @moduledoc """
  The Monitoring domain handles cleanup statistics and monitoring data.
  """

  use Ash.Domain

  resources do
    resource AlterneraProxy.Monitoring.CleanupStats
    resource AlterneraProxy.Monitoring.InstanceRegistry
  end
end
