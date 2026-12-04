defmodule Alternera.Plugin.Application do
  @moduledoc """
  The SDK's own processes, started with the `:alternera_plugin_sdk`
  application, so the proxy and a package's tests get them alike: the
  collector of the steps' memory peaks
  (`Plugin.Provisional.HeapPeak.Collector`).
  """
  use Application

  @impl true
  def start(_type, _args) do
    Supervisor.start_link([Alternera.Plugin.Provisional.HeapPeak.Collector],
      strategy: :one_for_one,
      name: Alternera.Plugin.Supervisor
    )
  end
end
