defmodule ReactiveProxy.Plugins do
  @moduledoc """
  The installed plugins. The Add Step picker, step validation, the
  interpreter, the compiler and the generated reference pages all read this
  list, so adding a built-in plugin is one module and one line here.
  """

  alias ReactiveProxy.Licensing

  @plugins [
    ReactiveProxy.Plugins.Rewrite,
    ReactiveProxy.Plugins.Transform,
    ReactiveProxy.Plugins.Map,
    ReactiveProxy.Plugins.Script,
    ReactiveProxy.Plugins.Configuration
  ]

  @doc "Every installed plugin, in display order."
  @spec all() :: [module()]
  def all, do: @plugins

  @doc "The plugin with this id, or `:error` when none is installed."
  @spec fetch(String.t()) :: {:ok, module()} | :error
  def fetch(id) when is_binary(id) do
    case Enum.find(@plugins, &(&1.__plugin__().id == id)) do
      nil -> :error
      plugin -> {:ok, plugin}
    end
  end

  def fetch(_id), do: :error

  @doc "The installed plugins this installation may use (the Add Step picker)."
  @spec available() :: [module()]
  def available, do: Enum.filter(@plugins, &licensed?/1)

  @doc "Whether this installation may use `plugin` (a plugin without a feature always may)."
  @spec licensed?(module()) :: boolean()
  def licensed?(plugin) do
    case plugin.__plugin__().feature do
      nil -> true
      feature -> Licensing.feature_enabled?(feature)
    end
  end
end
