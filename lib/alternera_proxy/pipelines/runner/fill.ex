defmodule AlterneraProxy.Pipelines.Runner.Fill do
  @moduledoc """
  A step's settings filled from the Configuration steps that ran before it
  in the exchange (`plugin_settings`, `Plugins.Configuration`), the
  innermost winning (`Runner.merge_directives/1`).

  `Runner.Prepare` keeps, for a step whose plugin has configurable fields
  (`AlterneraProxy.Plugin.configurable_fields/1`) empty in the step, those
  keys and the stored settings (`prepare/2`, the step's `fill`). When the
  step runs, `opts/3` takes the directive's values for those keys: with
  none, the prepared opts run as they are; with some, the plugin's
  `init/1` runs on the stored settings with them merged in
  (`Plugin.CallAdapter.init_filled/2`), once per distinct value set
  (`PluginCache`, keyed by the plugin, the stored settings and the values,
  which hold references, never a secret's value).

  A required field still empty after the fill fails the step
  `not_configured`, before `init/1`, so no plugin writes that message. A
  fill that would change what the pipeline was prepared on (the signature's
  reads and writes) fails it `invalid_config`: the contract kit keeps a
  plugin from declaring such a field configurable, and this keeps a plugin
  without the kit's tests from running on a wrong signature.
  """

  require Logger

  alias AlterneraProxy.Pipelines.PluginCache
  alias AlterneraProxy.Plugin
  alias AlterneraProxy.Plugin.CallAdapter

  @cache "pipelines_filled_settings"
  @cache_entries 2_000

  @typedoc "What a prepared step keeps to be filled; nil when nothing can be."
  @type t :: %{settings: map(), keys: [String.t()], required: [String.t()]} | nil

  @doc """
  The step's `fill` for a plugin `module` step with stored `settings`: the
  configurable keys the step leaves empty, the required ones among them,
  and the settings to merge into. Nil for a construct, a plugin without
  configurable fields, or a step that sets them all.
  """
  @spec prepare(module(), map()) :: t()
  def prepare(module, settings) when is_map(settings) do
    if plugin?(module) do
      empty =
        module
        |> Plugin.configurable_fields()
        |> Enum.filter(&Plugin.empty_setting?(Map.get(settings, &1.key)))

      case empty do
        [] ->
          nil

        fields ->
          %{
            settings: settings,
            keys: Enum.map(fields, & &1.key),
            required: for(%{required: true, key: key} <- fields, do: key)
          }
      end
    end
  end

  def prepare(_module, _settings), do: nil

  defp plugin?(module),
    do: Code.ensure_loaded?(module) and function_exported?(module, :__plugin__, 0)

  @doc """
  The opts and adapter data (`Plugin.CallAdapter.extras/2`) the step runs
  with: its prepared ones when nothing fills it, or those of its settings
  filled from `directives`. The filled adapter differs from the prepared
  one only in the templates a filled field holds, which the step resolves;
  what it reads and writes is checked to be the same. `{:error, type,
  message}` when a required field stays empty or the fill is refused.
  """
  @spec opts(map(), term(), map()) ::
          {:ok, term(), map() | nil} | {:error, String.t(), String.t()}
  def opts(%{fill: %{} = fill, module: module} = step, opts, directives) do
    values = values(fill, module, directives)

    case Enum.filter(fill.required, &(not Map.has_key?(values, &1))) do
      [] when values == %{} -> {:ok, opts, Map.get(step, :adapter)}
      [] -> filled_opts(step, fill, values)
      missing -> not_configured(module, missing)
    end
  end

  def opts(step, opts, _directives), do: {:ok, opts, Map.get(step, :adapter)}

  @doc """
  The statuses the step's plugin declares for its error types
  (`Plugin.CallAdapter.declared_statuses/2`) on the settings it runs with:
  the prepared ones (`declared_statuses`) when nothing fills it, else
  those of its settings filled from `directives`, so a filled field a
  declaration depends on (a Response cache's `on_miss`) counts.
  """
  @spec declared_statuses(map(), map()) :: %{String.t() => 100..599}
  def declared_statuses(%{fill: %{} = fill, module: module} = step, directives) do
    case values(fill, module, directives) do
      values when values == %{} ->
        Map.get(step, :declared_statuses) || %{}

      values ->
        filled_declared_statuses(module, Map.merge(fill.settings, values))
    end
  end

  def declared_statuses(step, _directives), do: Map.get(step, :declared_statuses) || %{}

  # A plugin whose `raises/1` fails on the filled settings declares none,
  # so the error answers 502 rather than the error path crashing.
  defp filled_declared_statuses(module, filled) do
    CallAdapter.declared_statuses(module, filled)
  rescue
    exception ->
      Logger.error(
        "#{inspect(module)}: could not read the statuses it declares on the settings a " <>
          "Configuration step filled in: " <> Exception.message(exception)
      )

      %{}
  end

  # The directive's values for the keys the step leaves empty.
  defp values(fill, module, directives) do
    directives
    |> Map.get(:plugin_settings, %{})
    |> Map.get(module.__plugin__().id, %{})
    |> Map.take(fill.keys)
    |> Map.reject(fn {_key, value} -> Plugin.empty_setting?(value) end)
  end

  defp filled_opts(step, fill, values) do
    # The stored settings themselves, not a hash of them: a collision would
    # hand one step another's prepared settings.
    key = {step.module, fill.settings, values}

    case PluginCache.get(@cache, key) do
      {:ok, result} ->
        result

      :miss ->
        result = init_filled(step, Map.merge(fill.settings, values))
        PluginCache.put(@cache, key, result, @cache_entries)
        result
    end
  end

  defp init_filled(%{module: module} = step, filled) do
    adapter = CallAdapter.extras(module, filled)

    with {:ok, opts} <- init(module, filled),
         :ok <- same_signature(step, adapter.signature) do
      {:ok, opts, adapter}
    end
  end

  defp init(module, filled) do
    case CallAdapter.init_filled(module, filled) do
      {:ok, opts} ->
        {:ok, opts}

      {:error, messages} ->
        {:error, "invalid_config",
         "#{name(module)}: the settings a Configuration step filled in are refused: " <>
           Enum.join(List.wrap(messages), "; ")}
    end
  end

  # What the pipeline was prepared on must hold for the filled step.
  defp same_signature(%{module: module} = step, filled_signature) do
    prepared = Map.get(step, :adapter) || CallAdapter.extras(module, step.fill.settings)

    if facts(prepared.signature) == facts(filled_signature),
      do: :ok,
      else:
        {:error, "invalid_config",
         "#{name(module)}: a setting a Configuration step filled in changes what the step " <>
           "reads or writes, which only the step itself may set"}
  end

  defp facts(signature) do
    {signature.direction, Enum.map(signature.reads, &Map.delete(&1, :at)),
     Enum.map(signature.writes, &Map.delete(&1, :at)), signature.reads_any}
  end

  defp not_configured(module, missing) do
    {:error, "not_configured",
     "#{name(module)} needs #{Enum.join(missing, ", ")}: set it on the step or in a " <>
       "Configuration step for these requests"}
  end

  defp name(module), do: module.__plugin__().name
end
