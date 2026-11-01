defmodule AlterneraProxy.Pipelines.StepEditing do
  @moduledoc """
  What a step's plugin tells the pipeline editor
  (`Plugin.Provisional.Editing`). A plugin that is not installed, or does not
  export the callback, says nothing.
  """

  alias AlterneraProxy.Pipelines.PluginRegistry

  @doc "See `c:AlterneraProxy.Plugin.Provisional.Editing.initial_settings/1`; `%{}` for none."
  @spec initial_settings(String.t(), :request | :response) :: map()
  def initial_settings(plugin, side) do
    case exported(plugin, :initial_settings, 1) do
      {:ok, module} -> module.initial_settings(side)
      :error -> %{}
    end
  end

  @doc "Whether the plugin builds a starter from a step's input."
  @spec starter?(String.t()) :: boolean()
  def starter?(plugin), do: match?({:ok, _module}, exported(plugin, :starter, 3))

  @doc "See `c:AlterneraProxy.Plugin.Provisional.Editing.starter/3`."
  @spec starter(String.t(), binary() | nil, :request | :response, atom()) ::
          {:ok, AlterneraProxy.Plugin.Provisional.Editing.starter()} | :error
  def starter(plugin, body, side, mode) do
    case exported(plugin, :starter, 3) do
      {:ok, module} -> module.starter(body, side, mode)
      :error -> :error
    end
  end

  @doc "Whether `module`'s step editor draws a Configuration toggle."
  @spec configuration_toggle?(module()) :: boolean()
  def configuration_toggle?(module) do
    Code.ensure_loaded?(module) and function_exported?(module, :configuration_toggle?, 0) and
      module.configuration_toggle?()
  end

  @doc "See `c:AlterneraProxy.Plugin.Provisional.Editing.chooses_streaming?/0`."
  @spec chooses_streaming?(String.t()) :: boolean()
  def chooses_streaming?(plugin) do
    case exported(plugin, :chooses_streaming?, 0) do
      {:ok, module} -> module.chooses_streaming?()
      :error -> false
    end
  end

  defp exported(plugin, callback, arity) do
    with {:ok, module} <- PluginRegistry.fetch(plugin),
         true <- Code.ensure_loaded?(module) and function_exported?(module, callback, arity) do
      {:ok, module}
    else
      _none -> :error
    end
  end
end
