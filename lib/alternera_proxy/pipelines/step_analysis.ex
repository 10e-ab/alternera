defmodule AlterneraProxy.Pipelines.StepAnalysis do
  @moduledoc """
  What a step's plugin says about its stored settings
  (`Plugin.Provisional.Analysis`), for a step map with string or atom keys. A
  plugin that is not installed, or does not export the callback, says nothing.
  """

  alias AlterneraProxy.Pipelines.PluginRegistry

  @doc "See `c:AlterneraProxy.Plugin.Provisional.Analysis.step_reads/1`; nil when there is nothing."
  @spec reads(map()) :: map() | nil
  def reads(step), do: ask(step, :step_reads, nil)

  @doc """
  See `c:AlterneraProxy.Plugin.Provisional.Analysis.pipelines_called/1`; nil for a
  plugin that does not call pipelines this way.
  """
  @spec pipelines_called(map()) :: [String.t()] | nil
  def pipelines_called(step), do: ask(step, :pipelines_called, nil)

  @doc "The named stores `step` reads and writes, as sets."
  @spec stores(map()) :: {MapSet.t(String.t()), MapSet.t(String.t())}
  def stores(step) do
    {reads, writes} = ask(step, :stores, {[], []})
    {MapSet.new(reads), MapSet.new(writes)}
  end

  @doc """
  `step`'s settings with its plugin's own text pointing at `new` wherever it
  names `old` of `kind` (`c:AlterneraProxy.Plugin.Provisional.Analysis.rename/4`):
  `{:ok, settings}`, or `:unknown` when the plugin cannot say, does not
  rewrite its text, or is not installed.
  """
  @spec rename(map(), atom(), String.t(), String.t()) :: {:ok, map()} | :unknown
  def rename(step, kind, old, new) do
    case ask(step, :rename, [kind, old, new], :unknown) do
      {:ok, settings} when is_map(settings) -> {:ok, settings}
      _unknown -> :unknown
    end
  end

  @doc "See `c:AlterneraProxy.Plugin.Provisional.Analysis.secret_references?/1`."
  @spec secret_references?(String.t(), map()) :: boolean()
  def secret_references?(plugin, settings) do
    ask(%{"plugin" => plugin, "settings" => settings}, :secret_references?, false)
  end

  @doc "Whether `module` limits its own heap."
  @spec own_heap?(module()) :: boolean()
  def own_heap?(module) do
    Code.ensure_loaded?(module) and function_exported?(module, :own_heap?, 0) and
      module.own_heap?()
  end

  defp ask(step, callback, default), do: ask(step, callback, [], default)

  defp ask(step, callback, args, default) do
    with %{} = settings <- field(step, "settings"),
         {:ok, module} <- PluginRegistry.fetch(to_string(field(step, "plugin"))),
         true <-
           Code.ensure_loaded?(module) and
             function_exported?(module, callback, length(args) + 1) do
      apply(module, callback, [settings | args])
    else
      _none -> default
    end
  end

  defp field(step, key) do
    case step do
      %{^key => value} -> value
      _other -> Map.get(step, String.to_existing_atom(key))
    end
  end
end
