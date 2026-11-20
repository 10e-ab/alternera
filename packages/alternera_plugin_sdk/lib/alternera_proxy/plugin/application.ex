defmodule AlterneraProxy.Plugin.Application do
  @moduledoc """
  The SDK's own processes, started with the `:alternera_plugin_sdk`
  application, so the proxy and a package's tests get them alike: the
  collector of the steps' memory peaks
  (`Plugin.Provisional.HeapPeak.Collector`).
  """
  use Application

  @impl true
  def start(_type, _args) do
    Supervisor.start_link([AlterneraProxy.Plugin.Provisional.HeapPeak.Collector],
      strategy: :one_for_one,
      name: AlterneraProxy.Plugin.Supervisor
    )
  end
end
