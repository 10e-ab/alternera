defmodule AlterneraProxy.PluginHosts.Kind do
  @moduledoc """
  A kind of plugin host: the plugin whose steps call hosts of that kind,
  which also configures them, builds their commands and claims their names.
  `Plugins.Camel` and `Plugins.Command` are the two. Every function of
  `AlterneraProxy.PluginHosts` takes the kind first, and each kind has its
  own hosts, registries (`PluginHosts.registry/1`), supervisor
  (`PluginHosts.Supervisor`) and host suffix, so two kinds may each have a
  host of the same name.

  The kind's module also implements `Plugin.Provisional.Upstream`, whose
  `upstream_suffix/0` names its hosts' HTTP channel
  (`PluginHosts.Endpoint`).
  """

  @doc "The application whose environment holds the kind's `hosts` (`config <app>, hosts: […]`)."
  @callback hosts_app() :: atom()

  @doc "The kind's name in log lines and messages: `\"Camel\"`."
  @callback host_label() :: String.t()

  @doc """
  The `t:AlterneraProxy.PluginHosts.Host.spec/0` of a configured entry, without
  the channel (`:protocol`, `:tls_host`), which `PluginHosts` adds.
  """
  @callback host_spec(entry :: map()) :: map()

  @doc """
  Whether the kind's hosts read their operations again in place on a
  `reload` frame (`Host.reload/1`). A kind without it reloads by a rolling
  restart (`PluginHosts.reload/2`).
  """
  @callback reloads_in_place?() :: boolean()

  @doc """
  Whether the kind's hosts take documents a step writes
  (`PluginHosts.Definition`, the `define` frame): Camel's routes "written
  here". A host of such a kind takes them only when its entry has
  `written_routes` (`PluginHosts.written_routes?/2`).
  """
  @callback definitions?() :: boolean()

  @optional_callbacks reloads_in_place?: 0, definitions?: 0
end
