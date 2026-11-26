defmodule AlterneraProxy.Plugins.Camel.Application do
  @moduledoc """
  Starts the Camel plugin hosts' `PluginHosts.Supervisor`: their registries
  and one pool per configured host (`config :alternera_plugin_camel, hosts:
  […]`), and the supervisor of the pushing sources' inboxes
  (`Plugins.Camel.Inbox`). The package is a dependency of the proxy's application, so the
  pools are up before a pipeline calls one; without configuration only the
  registries start.
  """

  use Application

  @impl true
  def start(_type, _args) do
    Supervisor.start_link(
      [
        {AlterneraProxy.PluginHosts.Supervisor, kind: AlterneraProxy.Plugins.Camel},
        {DynamicSupervisor, name: AlterneraProxy.Plugins.Camel.Inboxes, strategy: :one_for_one}
      ],
      strategy: :one_for_one,
      name: __MODULE__
    )
  end
end
