defmodule ReactiveProxy.ExportImport.VersionCompare do
  @moduledoc """
  Computes diffs between PaperTrail version records.

  Works with `:changes_only` mode where each version stores only the
  attributes that changed. To compare two versions, we diff their
  changes maps directly.
  """

  @doc """
  Compare two version records and return a structured diff.

  Returns a map of changed fields with `{from, to}` values.
  For `:changes_only` mode, we compare the stored changes directly.
  """
  def compare(%{changes: changes_a}, %{changes: changes_b})
      when is_map(changes_a) and is_map(changes_b) do
    all_keys = MapSet.union(MapSet.new(Map.keys(changes_a)), MapSet.new(Map.keys(changes_b)))

    diff =
      Enum.reduce(all_keys, %{}, fn key, acc ->
        val_a = Map.get(changes_a, key)
        val_b = Map.get(changes_b, key)

        cond do
          val_a == val_b -> acc
          is_nil(val_a) -> Map.put(acc, key, %{from: nil, to: val_b})
          is_nil(val_b) -> Map.put(acc, key, %{from: val_a, to: nil})
          true -> Map.put(acc, key, %{from: val_a, to: val_b})
        end
      end)

    unchanged =
      MapSet.new(Map.keys(changes_a))
      |> MapSet.intersection(MapSet.new(Map.keys(changes_b)))
      |> Enum.filter(fn k -> Map.get(changes_a, k) == Map.get(changes_b, k) end)

    %{
      changed: diff,
      unchanged: unchanged,
      version_a: summarize_version(changes_a),
      version_b: summarize_version(changes_b)
    }
  end

  def compare(_, _), do: %{changed: %{}, unchanged: [], version_a: %{}, version_b: %{}}

  @doc """
  Reconstruct the resource state from a version's changes map.

  For `:changes_only` mode, the changes map contains the current values
  of attributes that were set during that action.
  """
  def restore_snapshot(%{changes: changes}) when is_map(changes), do: changes
  def restore_snapshot(_), do: %{}

  @doc """
  Format a version's changes for display, grouping by change type.
  """
  def format_changes(%{changes: changes, version_action_type: action_type})
      when is_map(changes) do
    Enum.map(changes, fn {key, value} ->
      %{
        field: key,
        value: value,
        action: action_type
      }
    end)
    |> Enum.sort_by(& &1.field)
  end

  def format_changes(_), do: []

  defp summarize_version(changes) when is_map(changes) do
    %{field_count: map_size(changes), fields: Map.keys(changes)}
  end
end
