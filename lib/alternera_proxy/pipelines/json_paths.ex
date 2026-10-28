defmodule AlterneraProxy.Pipelines.JsonPaths do
  @moduledoc """
  The paths of a JSON body, in the `$.a.b.0.c` form the Transform plugin's
  JSON actions take (`Transform.Body`): what the pipeline editor offers as
  completions for a JSON field, from the exchange the pipeline was made
  from. Every object key and array index is a path, parents before their
  children, in document order; at most `limit` of them, so a large body
  does not flood the editor.
  """

  @default_limit 300

  @doc "The paths of `body`, or `[]` when it is not a JSON object or array."
  @spec paths(binary() | nil, pos_integer()) :: [String.t()]
  def paths(body, limit \\ @default_limit)

  def paths(body, limit) when is_binary(body) do
    case Jason.decode(body, objects: :ordered_objects) do
      {:ok, json} when is_map(json) or is_list(json) or is_struct(json, Jason.OrderedObject) ->
        json |> walk("$", []) |> Enum.reverse() |> Enum.take(limit)

      _ ->
        []
    end
  end

  def paths(_body, _limit), do: []

  defp walk(%Jason.OrderedObject{values: pairs}, prefix, acc),
    do:
      Enum.reduce(pairs, acc, fn {key, value}, acc -> child(prefix <> "." <> key, value, acc) end)

  defp walk(list, prefix, acc) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.reduce(acc, fn {value, index}, acc -> child("#{prefix}.#{index}", value, acc) end)
  end

  defp walk(_scalar, _prefix, acc), do: acc

  defp child(path, value, acc), do: walk(value, path, [path | acc])
end
