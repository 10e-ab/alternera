defmodule ReactiveProxy.Testing.BodyPaths do
  @moduledoc """
  JSON key-path presence analysis for the body-drift finding (feature 032).

  The drift finding never compares values — it compares which key-paths exist,
  and how often, across a window of live responses. Paths use the ignore-rule
  syntax (`$.a.b`, array indexes collapsed to `[]`), and `IgnoreRuleMatcher`
  strips array subscripts on both sides when matching, so
  `ignored_field_patterns` apply to drift paths without translation — including
  rules written from the regular diff modal, whose paths carry no array
  segment at all (`data.languages.language`).

  All thresholds live here as module attributes by design (no tenant knobs,
  contract §7):

    * **added**: present in ≥ #{3} samples AND ≥ 20 % of the sampled window;
    * **removed**: present in the mock, absent from ALL samples, ≥ 5 samples —
      absent-from-some is optionality, never reported;
    * **map guard** (per Akita): an object with > 100 keys, > 50 keys optional
      across samples, or > 9 digit-leading keys is reported as a single
      guarded path and excluded from per-key analysis.
  """

  @max_object_keys 100
  @max_optional_keys 50
  @max_digit_leading_keys 9
  @min_added_samples 3
  @min_added_share 0.2
  @min_removed_samples 5

  @doc """
  All key-paths present in a decoded JSON term, as a set. Array indexes are
  collapsed to `[]`; scalar array elements contribute no path of their own.
  """
  @spec extract_paths(term()) :: MapSet.t(String.t())
  def extract_paths(json) do
    json |> collect_paths("$") |> MapSet.new()
  end

  @doc """
  Merges samples into a `%{path => count}` presence-frequency map. A path
  counts once per sample, however often it repeats inside one document.
  """
  @spec merge_samples([term()]) :: %{String.t() => pos_integer()}
  def merge_samples(samples) do
    samples
    |> Enum.map(&extract_paths/1)
    |> merge_path_sets()
  end

  @doc """
  The drift verdict for a mock's recorded body against sampled live bodies.

  Returns `%{added: %{path => count}, removed: %{path => count},
  map_guarded: [path], recorded_paths: n}` with the thresholds documented on
  the module applied — `recorded_paths` is the mock's own path count after the
  map guard. Paths under a guarded object are excluded from per-key analysis
  entirely.
  """
  @spec drifted_paths(term(), [term()]) :: %{
          added: %{String.t() => pos_integer()},
          removed: %{String.t() => pos_integer()},
          map_guarded: [String.t()],
          recorded_paths: non_neg_integer()
        }
  def drifted_paths(mock_json, samples) do
    guarded = guarded_object_paths(mock_json, samples)
    mock_paths = mock_json |> extract_paths() |> reject_guarded(guarded)

    frequencies =
      samples
      |> Enum.map(fn sample -> sample |> extract_paths() |> reject_guarded(guarded) end)
      |> merge_path_sets()

    sampled = length(samples)

    added =
      for {path, count} <- frequencies,
          not MapSet.member?(mock_paths, path),
          count >= @min_added_samples,
          count / sampled >= @min_added_share,
          into: %{},
          do: {path, count}

    removed =
      if sampled >= @min_removed_samples do
        for path <- mock_paths,
            not Map.has_key?(frequencies, path),
            into: %{},
            do: {path, sampled}
      else
        %{}
      end

    %{
      added: added,
      removed: removed,
      map_guarded: Enum.sort(guarded),
      recorded_paths: MapSet.size(mock_paths)
    }
  end

  @doc """
  Value-paths whose values differ among at least 2 of the given samples.

  With fewer than 2 samples no volatility judgment is made (returns `[]`), and
  a path present in fewer than 2 samples is never judged. Values at a
  collapsed array path compare as the ordered list of that sample's values.
  """
  @spec volatile_paths([term()]) :: [String.t()]
  def volatile_paths(samples) when length(samples) < 2, do: []

  def volatile_paths(samples) do
    per_sample = Enum.map(samples, &leaf_values(&1, "$", %{}))

    per_sample
    |> Enum.flat_map(&Map.keys/1)
    |> Enum.uniq()
    |> Enum.filter(fn path ->
      observed =
        for values_by_path <- per_sample, {:ok, v} <- [Map.fetch(values_by_path, path)], do: v

      length(observed) >= 2 and length(Enum.uniq(observed)) > 1
    end)
    |> Enum.sort()
  end

  # -- Path collection --------------------------------------------------------

  defp collect_paths(map, prefix) when is_map(map) do
    Enum.flat_map(map, fn {key, value} ->
      path = prefix <> "." <> to_string(key)
      [path | collect_paths(value, path)]
    end)
  end

  defp collect_paths(list, prefix) when is_list(list) do
    Enum.flat_map(list, &collect_paths(&1, prefix <> "[]"))
  end

  defp collect_paths(_scalar, _prefix), do: []

  defp merge_path_sets(path_sets) do
    Enum.reduce(path_sets, %{}, fn paths, acc ->
      Enum.reduce(paths, acc, fn path, acc ->
        Map.update(acc, path, 1, &(&1 + 1))
      end)
    end)
  end

  # -- Map guard ---------------------------------------------------------------

  defp guarded_object_paths(mock_json, samples) do
    mock_objects = collect_objects(mock_json, "$", %{})
    sample_objects = Enum.map(samples, &collect_objects(&1, "$", %{}))
    all_objects = [mock_objects | sample_objects]

    all_objects
    |> Enum.flat_map(&Map.keys/1)
    |> Enum.uniq()
    |> Enum.filter(fn path ->
      key_union =
        all_objects
        |> Enum.flat_map(fn objects ->
          case Map.fetch(objects, path) do
            {:ok, keys} -> [keys]
            :error -> []
          end
        end)
        |> Enum.reduce(MapSet.new(), &MapSet.union(&2, &1))

      MapSet.size(key_union) > @max_object_keys or
        digit_leading_count(key_union) > @max_digit_leading_keys or
        optional_key_count(sample_objects, path) > @max_optional_keys
    end)
  end

  # One key-set per object path per document; several objects at the same
  # collapsed array path union their keys.
  defp collect_objects(map, path, acc) when is_map(map) do
    keys = MapSet.new(Map.keys(map), &to_string/1)
    acc = Map.update(acc, path, keys, &MapSet.union(&1, keys))

    Enum.reduce(map, acc, fn {key, value}, acc ->
      collect_objects(value, path <> "." <> to_string(key), acc)
    end)
  end

  defp collect_objects(list, path, acc) when is_list(list) do
    Enum.reduce(list, acc, &collect_objects(&1, path <> "[]", &2))
  end

  defp collect_objects(_scalar, _path, acc), do: acc

  defp digit_leading_count(keys) do
    Enum.count(keys, &String.match?(&1, ~r/^\d/))
  end

  # Keys present in some — but not all — of the samples that contain the
  # object at all. Needs at least 2 such samples to mean anything.
  defp optional_key_count(sample_objects, path) do
    key_sets =
      Enum.flat_map(sample_objects, fn objects ->
        case Map.fetch(objects, path) do
          {:ok, keys} -> [keys]
          :error -> []
        end
      end)

    case key_sets do
      sets when length(sets) < 2 ->
        0

      sets ->
        union = Enum.reduce(sets, MapSet.new(), &MapSet.union(&2, &1))
        intersection = Enum.reduce(sets, &MapSet.intersection(&2, &1))
        MapSet.size(union) - MapSet.size(intersection)
    end
  end

  defp reject_guarded(paths, []), do: paths

  defp reject_guarded(paths, guarded) do
    paths
    |> Enum.reject(fn path ->
      Enum.any?(guarded, fn guard ->
        String.starts_with?(path, guard <> ".") or String.starts_with?(path, guard <> "[]")
      end)
    end)
    |> MapSet.new()
  end

  # -- Volatility ---------------------------------------------------------------

  defp leaf_values(map, path, acc) when is_map(map) do
    Enum.reduce(map, acc, fn {key, value}, acc ->
      leaf_values(value, path <> "." <> to_string(key), acc)
    end)
  end

  defp leaf_values(list, path, acc) when is_list(list) do
    Enum.reduce(list, acc, &leaf_values(&1, path <> "[]", &2))
  end

  defp leaf_values(scalar, path, acc) do
    Map.update(acc, path, [scalar], &(&1 ++ [scalar]))
  end
end
