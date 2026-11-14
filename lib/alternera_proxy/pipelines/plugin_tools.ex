defmodule AlterneraProxy.Pipelines.PluginTools do
  @moduledoc """
  The MCP tools plugins add (`AlterneraProxy.Plugin.Provisional.Tools`), read
  once at compile time from every plugin the build knows
  (`PluginRegistry.known/0`). `AlterneraProxy.Mcp.PluginTools` makes an
  action of each, the MCP domain and the router list them, and
  `Assistant.ToolScope` places them by their `access`. `installed_names/1`
  is what a request may use: the tools of the plugins installed now
  (`PluginRegistry.all/0`, which the caller passes), since an experimental
  plugin is installed or not at run time.

  The module refers to no other module at run time, on purpose: the MCP
  domain, the router and ToolScope read it at compile time, and a run-time
  reference (to `PluginRegistry`, say) would make every plugin, and the
  core they reach, part of what recompiles those three. It recompiles
  itself through its compile-time call to `PluginToolSpecs`, and when a
  plugin's package changes through `__mix_recompile__?/0`.

  A tool's name must start with its plugin's id and an underscore and hold
  only lower case letters, digits and underscores, an argument's name the
  same characters, and no two tools may share a name; the build fails
  otherwise, so a plugin can never shadow one of the proxy's tools.
  """

  alias AlterneraProxy.Pipelines.PluginToolSpecs

  @tools PluginToolSpecs.collect()
  @known PluginToolSpecs.known()
  @hash PluginToolSpecs.hash(@known)

  # A plugin lives in a package, another Mix app, whose change does not
  # recompile this module by itself. The plugins are called through a
  # variable, and the hash is `PluginToolSpecs.hash/1`'s, written out here
  # rather than called, so that it adds no run-time reference.
  @doc false
  def __mix_recompile__? do
    raw =
      for plugin <- @known,
          Code.ensure_loaded?(plugin),
          function_exported?(plugin, :tools, 0),
          tool <- plugin.tools(),
          do: {plugin, tool}

    :erlang.phash2(raw) != @hash
  end

  @doc """
  Every plugin tool the build knows: `%{name (atom), plugin (module),
  description, arguments, access}`, each argument `%{name (atom), type,
  description, required?}`.
  """
  @spec all() :: [map()]
  def all, do: @tools

  @doc "Every plugin tool's name."
  @spec names() :: [atom()]
  def names, do: Enum.map(@tools, & &1.name)

  @doc "The names of the plugin tools with this `access`."
  @spec names(:config | :data | :editing | :card) :: [atom()]
  def names(access), do: for(%{access: ^access, name: name} <- @tools, do: name)

  @doc "The names of the tools whose plugin is in `installed` (`PluginRegistry.all/0`)."
  @spec installed_names([module()]) :: [atom()]
  def installed_names(installed),
    do: for(%{plugin: plugin, name: name} <- @tools, plugin in installed, do: name)

  @doc "The tool named `name`, or nil."
  @spec fetch(atom()) :: map() | nil
  def fetch(name), do: Enum.find(@tools, &(&1.name == name))
end
