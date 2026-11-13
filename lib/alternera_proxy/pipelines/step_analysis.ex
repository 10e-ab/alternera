defmodule AlterneraProxy.Pipelines.StepAnalysis do
  @moduledoc """
  What a step's plugin says about its stored settings
  (`Plugin.Provisional.Analysis`), for a step map with string or atom keys. A
  plugin that is not installed, or does not export the callback, says nothing.
  """

  require Logger

  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.PluginRegistry

  alias AlterneraProxy.Pipelines.StepKinds
  alias AlterneraProxy.Plugin.Provisional.Analysis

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
  The names `step` shares its state under with steps of its plugin
  (`c:AlterneraProxy.Plugin.Provisional.Analysis.shared_names/1`), `[]`
  for a plugin that shares nothing by name.
  """
  @spec shared_names(map()) :: [String.t()]
  def shared_names(step) do
    case ask(step, :shared_names, []) do
      names when is_list(names) ->
        Enum.filter(names, &(is_binary(&1) and &1 != ""))

      other ->
        Logger.warning("A plugin's shared_names/1 gave #{inspect(other)}, not a list; ignored")
        []
    end
  end

  @doc "Whether the plugin `plugin` (an id) shares state by name (`shared_names/1`)."
  @spec shares_names?(String.t() | nil) :: boolean()
  def shares_names?(plugin) do
    case StepKinds.fetch(to_string(plugin)) do
      {:ok, module} ->
        Code.ensure_loaded?(module) and function_exported?(module, :shared_names, 1)

      _none ->
        false
    end
  end

  @doc """
  `step`'s settings with its plugin's own text pointing at `new` wherever it
  names `old` of `kind` (`c:AlterneraProxy.Plugin.Provisional.Analysis.rename/4`):
  `{:ok, settings}`, or `:unknown` when the plugin cannot say, does not
  rewrite its text, or is not installed.
  """
  @spec rename(map(), atom() | tuple(), String.t(), String.t()) :: {:ok, map()} | :unknown
  def rename(step, kind, old, new) do
    case ask(step, :rename, [kind, old, new], :unknown) do
      {:ok, settings} when is_map(settings) -> {:ok, settings}
      _unknown -> :unknown
    end
  end

  @doc "Whether `step`'s plugin rewrites its own text on a rename (`rename/4`)."
  @spec renames?(map()) :: boolean()
  def renames?(step) do
    case StepKinds.fetch(to_string(field(step, "plugin"))) do
      {:ok, module} -> Code.ensure_loaded?(module) and function_exported?(module, :rename, 4)
      _none -> false
    end
  end

  @doc """
  The keys a change of `step`'s settings to `later` renames
  (`c:AlterneraProxy.Plugin.Provisional.Analysis.output_renames/2`), as
  `{output, old, new}`; `[]` when its plugin says none or cannot say.
  """
  @spec output_renames(map(), map()) :: [{String.t(), String.t(), String.t()}]
  def output_renames(step, later) when is_map(later) do
    case ask(step, :output_renames, [later], []) do
      list when is_list(list) ->
        for {output, old, new} = rename <- list,
            is_binary(output) and is_binary(old) and is_binary(new),
            do: rename

      other ->
        Logger.warning(
          "A step's plugin answered output_renames/2 with #{inspect(other)}, not a list"
        )

        []
    end
  end

  @doc """
  What `step`'s plugin finds questionable in its settings
  (`c:AlterneraProxy.Plugin.Provisional.Analysis.warnings/1`), `[]` when it
  says nothing; an answer that is not a list of texts is logged and dropped.
  """
  @spec warnings(map()) :: [String.t()]
  def warnings(step) do
    case ask(step, :warnings, []) do
      list when is_list(list) ->
        Enum.filter(list, &is_binary/1)

      other ->
        Logger.warning("A step's plugin answered warnings/1 with #{inspect(other)}, not a list")
        []
    end
  end

  @doc """
  See `c:AlterneraProxy.Plugin.Provisional.Analysis.secret_references?/1`;
  `default` when the plugin does not say.
  """
  @spec secret_references?(String.t(), map(), boolean()) :: boolean()
  def secret_references?(plugin, settings, default \\ false) do
    ask(%{"plugin" => plugin, "settings" => settings}, :secret_references?, default)
  end

  @doc """
  Whether `step` may read tenant variables by a name no template of its
  shows (`c:AlterneraProxy.Plugin.Provisional.Analysis.tenant_vars_unseen?/1`);
  false when its plugin does not say.
  """
  @spec tenant_vars_unseen?(map()) :: boolean()
  def tenant_vars_unseen?(step) do
    step = %{"plugin" => field(step, "plugin"), "settings" => Node.settings(step)}
    ask(step, :tenant_vars_unseen?, false) == true
  end

  @doc """
  Whether `step` makes the response in an Implementation of own steps
  (`c:AlterneraProxy.Plugin.Provisional.Analysis.produces_response?/1`); false
  when its plugin does not say.
  """
  @spec produces_response?(map()) :: boolean()
  def produces_response?(step) do
    # A step stored without settings (a Respond with its defaults) still asks.
    step = %{"plugin" => field(step, "plugin"), "settings" => Node.settings(step)}
    ask(step, :produces_response?, false) == true
  end

  @doc """
  The parts of the exchange `step` can write in `direction`
  (`c:AlterneraProxy.Plugin.Provisional.Analysis.writes/2`), nil when its
  plugin does not say. An answer naming anything but a part is logged and
  read as nil, which counts every part.
  """
  @spec writes(map(), String.t() | nil) :: [Analysis.part()] | nil
  def writes(step, direction) do
    case ask(step, :writes, [direction], nil) do
      nil ->
        nil

      parts when is_list(parts) ->
        if Enum.all?(parts, &(&1 in Analysis.parts())),
          do: Enum.uniq(parts),
          else: bad_writes(step, parts)

      other ->
        bad_writes(step, other)
    end
  end

  defp bad_writes(step, answer) do
    Logger.warning(
      "The #{field(step, "plugin")} plugin answered writes/2 with #{inspect(answer)}, " <>
        "not a list of #{inspect(Analysis.parts())}: every part is counted"
    )

    nil
  end

  @doc """
  What `plugin` (an id, string or atom, or a module) says about its step
  opening the rest of the exchange
  (`c:AlterneraProxy.Plugin.Provisional.Analysis.exchange_opener/0`), nil
  for a plugin that opens nothing or is not installed. An answer that is
  not an opener map is logged and read as nil.
  """
  @spec exchange_opener(module() | String.t() | nil) :: Analysis.opener() | nil
  def exchange_opener(nil), do: nil

  def exchange_opener(plugin) when is_binary(plugin) do
    case StepKinds.fetch(plugin) do
      {:ok, module} -> exchange_opener(module)
      :error -> nil
    end
  end

  def exchange_opener(plugin) when is_atom(plugin) do
    cond do
      Code.ensure_loaded?(plugin) and function_exported?(plugin, :exchange_opener, 0) ->
        plugin.exchange_opener() |> checked_opener(plugin)

      function_exported?(plugin, :__plugin__, 0) ->
        nil

      true ->
        exchange_opener(Atom.to_string(plugin))
    end
  end

  def exchange_opener(_plugin), do: nil

  @doc """
  Whether a step of `plugin` (an id, string or atom, or a module) is a
  response cache step: its plugin exports `cache_settings/1`
  (`c:AlterneraProxy.Plugin.Provisional.ResponseCache.cache_settings/1`), and
  the proxy's response cache looks it up and fills it.
  """
  @spec response_cache?(module() | String.t() | nil) :: boolean()
  def response_cache?(plugin), do: response_cache_module(plugin) != nil

  @doc """
  The cache of a stored or prepared step (`node`, string or atom keys) whose
  plugin is a response cache step (`response_cache?/1`), as a cache
  container's settings with string keys; nil for any other node.
  """
  @spec response_cache_settings(term()) :: map() | nil
  def response_cache_settings(%{} = node) do
    plugin = Node.step_kind(node)

    case is_binary(plugin) and response_cache_module(plugin) do
      module when is_atom(module) and module not in [nil, false] ->
        settings = Node.settings(node)
        module.cache_settings(Map.new(settings, fn {key, value} -> {to_string(key), value} end))

      _other ->
        nil
    end
  end

  def response_cache_settings(_node), do: nil

  defp response_cache_module(plugin) when is_binary(plugin) do
    case StepKinds.fetch(plugin) do
      {:ok, module} -> response_cache_module(module)
      :error -> nil
    end
  end

  defp response_cache_module(plugin) when is_atom(plugin) and not is_nil(plugin) do
    cond do
      Code.ensure_loaded?(plugin) and function_exported?(plugin, :cache_settings, 1) -> plugin
      function_exported?(plugin, :__plugin__, 0) -> nil
      true -> response_cache_module(Atom.to_string(plugin))
    end
  end

  defp response_cache_module(_plugin), do: nil

  @doc "Whether `plugin` (as `exchange_opener/1` takes it) opens the rest of the exchange."
  @spec opener?(module() | String.t() | nil) :: boolean()
  def opener?(plugin), do: exchange_opener(plugin) != nil

  @doc """
  The installed plugins whose step opens the rest of the exchange, in the
  registry's display order, as `{id, module, opener}`.
  """
  @spec openers() :: [{String.t(), module(), Analysis.opener()}]
  def openers do
    for module <- PluginRegistry.all(),
        opener = exchange_opener(module),
        opener != nil,
        do: {StepKinds.meta(module).id, module, opener}
  end

  defp checked_opener(nil, _plugin), do: nil

  defp checked_opener(%{close_does: does, holds: holds} = opener, plugin)
       when is_binary(does) and is_binary(holds) do
    status? = match?(%{refusal_status: status} when is_binary(status) or is_nil(status), opener)
    lands? = not Map.has_key?(opener, :lands) or is_binary(opener.lands)
    rank? = not Map.has_key?(opener, :rank) or (is_integer(opener.rank) and opener.rank >= 0)

    if status? and lands? and rank?, do: opener, else: bad_opener(plugin, opener)
  end

  defp checked_opener(other, plugin), do: bad_opener(plugin, other)

  defp bad_opener(plugin, answer) do
    Logger.warning(
      "#{inspect(plugin)} answered exchange_opener/0 with #{inspect(answer)}, not an opener " <>
        "map: its step is not paired with a Close"
    )

    nil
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
         {:ok, module} <- StepKinds.fetch(to_string(field(step, "plugin"))),
         true <-
           Code.ensure_loaded?(module) and
             function_exported?(module, callback, length(args) + 1) do
      apply(module, callback, [settings | args])
    else
      _none -> default
    end
  end

  # A step's kind is its plugin, or its type for a step of the language's
  # own; a container has none, though an around names a plugin.
  defp field(step, "plugin"), do: Node.step_kind(step)

  defp field(step, key) do
    case step do
      %{^key => value} -> value
      _other -> Map.get(step, String.to_existing_atom(key))
    end
  end
end
