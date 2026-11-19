defmodule AlterneraProxy.Testing.BodyPaths do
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
    * **evidence denominator**: a sample only testifies about a path when it
      *witnessed the path's parent* — `$.a` for `$.a.b`, `$.value[]` for
      `$.value[].x`. Only `null` and an empty array are absence of evidence;
      any other value (an object, a non-empty array, or a scalar where the
      mock had a container — a type change) is a witness, so both rules
      count against the witnessing samples only;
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
    json |> collect_paths("$") |> MapSet.new(fn {path, _parent} -> path end)
  end

  @doc """
  The drift verdict for a mock's recorded body against sampled live bodies.

  Returns `%{added: %{path => count}, removed: %{path => count},
  observed: %{path => count}, map_guarded: [path], recorded_paths: n}` with
  the thresholds documented on the module applied — `recorded_paths` is the
  mock's own path count after the map guard, and `observed` is, for every
  added/removed/mock path, how many samples observed its parent container
  (the denominator both rules were judged against; a removed path's count
  equals it). Paths under a guarded object are excluded from per-key analysis
  entirely.
  """
  @spec drifted_paths(term(), [term()]) :: %{
          added: %{String.t() => pos_integer()},
          removed: %{String.t() => pos_integer()},
          observed: %{String.t() => non_neg_integer()},
          map_guarded: [String.t()],
          recorded_paths: non_neg_integer()
        }
  def drifted_paths(mock_json, samples) do
    guarded = guarded_object_paths(mock_json, samples)
    mock_presence = presence(mock_json)
    mock_paths = mock_presence.paths |> reject_guarded(guarded)

    sample_presence = Enum.map(samples, &presence/1)

    frequencies =
      sample_presence
      |> Enum.map(fn %{paths: paths} -> reject_guarded(paths, guarded) end)
      |> merge_path_sets()

    container_counts =
      sample_presence
      |> Enum.map(fn %{containers: containers} -> containers end)
      |> merge_path_sets()

    # A path's parent is normally unambiguous, but a dotted key (`"a.b"`) and
    # a nested key (`a: {b:}`) collide on the same path string with different
    # parents. Pick deterministically — the mock's parent, else the parent
    # most samples used (ties by name) — so the verdict never depends on
    # sample order.
    parents = Map.merge(majority_parents(sample_presence), mock_presence.parents)

    observed_for = fn path ->
      Map.get(container_counts, Map.fetch!(parents, path), 0)
    end

    added =
      for {path, count} <- frequencies,
          not MapSet.member?(mock_paths, path),
          count >= @min_added_samples,
          count / observed_for.(path) >= @min_added_share,
          into: %{},
          do: {path, count}

    removed =
      for path <- mock_paths,
          not Map.has_key?(frequencies, path),
          observed = observed_for.(path),
          observed >= @min_removed_samples,
          into: %{},
          do: {path, observed}

    observed =
      mock_paths
      |> MapSet.union(MapSet.new(Map.keys(added)))
      |> Map.new(fn path -> {path, observed_for.(path)} end)

    %{
      added: added,
      removed: removed,
      observed: observed,
      map_guarded: Enum.sort(guarded),
      recorded_paths: MapSet.size(mock_paths)
    }
  end

  @doc """
  The key-paths one decoded JSON body has and the other lacks, for a
  structure-only comparison of one recorded answer with one newer one
  (`Testing.StubDiff`): `%{added: [path], removed: [path]}`, sorted, array
  indexes collapsed. The evidence rule of `drifted_paths/2` holds: a path
  is added only when `old` witnessed its parent (an empty array or a
  `null` where `new` has rows is no change of shape), removed only when
  `new` witnessed it. Paths under an object the map guard catches (more
  than #{@max_object_keys} keys, or more than #{@max_digit_leading_keys}
  digit-leading keys: ids used as keys) are left out.
  """
  @spec structure_change(term(), term()) :: %{added: [String.t()], removed: [String.t()]}
  def structure_change(old, new) do
    guarded = guarded_object_paths(old, [new])
    old_presence = presence(old)
    new_presence = presence(new)
    old_paths = reject_guarded(old_presence.paths, guarded)
    new_paths = reject_guarded(new_presence.paths, guarded)

    added =
      for path <- MapSet.difference(new_paths, old_paths),
          MapSet.member?(old_presence.containers, Map.fetch!(new_presence.parents, path)),
          do: path

    removed =
      for path <- MapSet.difference(old_paths, new_paths),
          MapSet.member?(new_presence.containers, Map.fetch!(old_presence.parents, path)),
          do: path

    %{added: Enum.sort(added), removed: Enum.sort(removed)}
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

  # Every path is emitted with the container it was found in, so the parent
  # relation never has to be recovered from the path string (keys may contain
  # dots). A container is an object at `P` or the elements of a non-empty
  # array at `P[]`; an empty array observes nothing below itself.
  defp collect_paths(map, prefix) when is_map(map) do
    Enum.flat_map(map, fn {key, value} ->
      path = prefix <> "." <> to_string(key)
      [{path, prefix} | collect_paths(value, path)]
    end)
  end

  defp collect_paths(list, prefix) when is_list(list) do
    Enum.flat_map(list, &collect_paths(&1, prefix <> "[]"))
  end

  defp collect_paths(_scalar, _prefix), do: []

  # The parents a value WITNESSES. Only `nil` and `[]` witness nothing — they
  # are absence of evidence. Everything else witnesses both `P` (object
  # children) and `P[]` (array-element children): an object at `P` proves
  # `$.value[].x` gone if the mock had an array there, and a scalar proves an
  # object's keys gone — a type change is a shape change, not optionality.
  defp collect_containers(nil, _prefix), do: []
  defp collect_containers([], _prefix), do: []

  defp collect_containers(map, prefix) when is_map(map) do
    [
      prefix,
      prefix <> "[]"
      | Enum.flat_map(map, fn {key, value} ->
          collect_containers(value, prefix <> "." <> to_string(key))
        end)
    ]
  end

  defp collect_containers(list, prefix) when is_list(list) do
    [prefix, prefix <> "[]" | Enum.flat_map(list, &collect_containers(&1, prefix <> "[]"))]
  end

  defp collect_containers(_scalar, prefix), do: [prefix, prefix <> "[]"]

  defp presence(json) do
    entries = collect_paths(json, "$")

    %{
      paths: MapSet.new(entries, fn {path, _parent} -> path end),
      parents: Map.new(entries),
      containers: MapSet.new(collect_containers(json, "$"))
    }
  end

  defp majority_parents(sample_presence) do
    sample_presence
    |> Enum.reduce(%{}, fn %{parents: parents}, votes ->
      Enum.reduce(parents, votes, fn {path, parent}, votes ->
        Map.update(votes, path, %{parent => 1}, &Map.update(&1, parent, 1, fn n -> n + 1 end))
      end)
    end)
    |> Map.new(fn {path, by_parent} ->
      {parent, _count} = Enum.min_by(by_parent, fn {parent, count} -> {-count, parent} end)
      {path, parent}
    end)
  end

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

  @doc """
  Every scalar in a decoded JSON term by key-path, as `%{path => [value]}` in
  document order. Array indexes are collapsed to `[]`, so a path under an
  array maps to all of its elements' values — the same view
  `volatile_paths/1` compares.
  """
  @spec leaf_values(term()) :: %{String.t() => [term()]}
  def leaf_values(json), do: leaf_values(json, "$", %{})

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
