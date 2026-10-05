defmodule ReactiveProxy.Pipelines.Step do
  @moduledoc """
  One step of a pipeline, as stored in the pipeline's `steps` list:

      %{"plugin" => "rewrite", "settings" => %{"direction" => "request", "rewrites" => [...]}}

  `plugin` is a `ReactiveProxy.Plugins` id; `settings` belongs to that
  plugin and is checked by its `init/1` on every write
  (`Pipelines.Changes.ValidateSteps`). Steps run in list order.
  """

  @type t :: %{required(String.t()) => term()}

  @doc """
  The stored form of a step: string keys, `settings` defaulting to `%{}`.
  Returns `:error` for anything that is not an object naming a plugin.
  """
  @spec normalize(term()) :: {:ok, t()} | :error
  def normalize(%{} = step) do
    plugin = Map.get(step, "plugin", Map.get(step, :plugin))
    settings = Map.get(step, "settings", Map.get(step, :settings)) || %{}

    if is_binary(plugin) and plugin != "" and is_map(settings) do
      {:ok, %{"plugin" => plugin, "settings" => stringify(settings)}}
    else
      :error
    end
  end

  def normalize(_step), do: :error

  defp stringify(%{} = map) when not is_struct(map),
    do: Map.new(map, fn {key, value} -> {to_string(key), stringify(value)} end)

  defp stringify(list) when is_list(list), do: Enum.map(list, &stringify/1)
  defp stringify(other), do: other
end
