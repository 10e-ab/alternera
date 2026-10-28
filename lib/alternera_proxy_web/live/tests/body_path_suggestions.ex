defmodule AlterneraProxyWeb.Tests.BodyPathSuggestions do
  @moduledoc """
  JSON key-paths offered as completions for the review modal's "Ignore Path"
  input under Body Changed, offered by the `SuggestInput` hook.

  The paths are written in the syntax `IgnoreRuleMatcher` matches, so picking
  one and submitting it yields a rule that actually covers that field:

    * `$.`-rooted and dotted, like `Testing.BodyPaths.extract_paths/1`;
    * arrays as `[*]` rather than BodyPaths' `[]`, and nested arrays collapsed
      to one `[*]`. The matcher strips every subscript before comparing, so
      the two mean the same — but a quoted key followed by `[]` (`'a.b'[]`)
      does not parse back to the key `a.b`, while `'a.b'[*]` does
      (`IgnoreFields.flatten_path/1` only resolves the `[*]` suffix);
    * a key that carries path syntax (`.`, `[`, `]`, surrounding whitespace)
      is single-quoted — `$.'@odata.etag'`, the placeholder's own form — so
      its dot is read as part of the name; a key containing `'` is
      double-quoted. BodyPaths joins keys raw, which would offer
      `$.@odata.etag`.

  A key the path grammar cannot express faithfully (empty, or containing a
  double quote, which the diff's field extraction cannot read either) is left
  out together with everything below it.

  Order: paths whose presence or value differs between the mock and the live
  body first — those are what a reviewer ignores — then the rest, each group
  sorted. Paths an `ignored_field_patterns` entry (test or tenant, already
  merged into `rules`) covers are left out. Capped at `@max_suggestions`.

  `paths/1` gives the key-paths of one body for the tests editor's body
  assertions: as above for **Ignore fields** (`IgnoreFields` reads the same
  grammar; a key holding a comma is left out, since the list is split on
  commas), and as Warpath reads them for **JSON path**, where a key outside
  `[A-Za-z_][A-Za-z0-9_-]*` is bracketed (`$["@odata.etag"]`; Warpath
  refuses `$.'@odata.etag'` and `$.@id`) and every array level keeps its own
  `[*]` (Warpath does not flatten `[*].y` over nested arrays).
  """

  alias AlterneraProxy.Testing.IgnoreRuleMatcher
  alias AlterneraProxy.Testing.ResponseDiffer

  require Logger

  @max_suggestions 300

  @doc false
  def max_suggestions, do: @max_suggestions

  @doc """
  The key-paths of a JSON body, written for an `ignore_fields` list
  (`:ignore`) and for a `json_path_equals` path (`:jsonpath`), each sorted
  and capped at `@max_suggestions`. A body that is not a JSON object or
  array gives none.
  """
  @spec paths(String.t() | nil) :: %{ignore: [String.t()], jsonpath: [String.t()]}
  def paths(body) when is_binary(body) do
    case json_tree(body) do
      nil ->
        %{ignore: [], jsonpath: []}

      json ->
        %{
          ignore: tree_paths(json, &ignore_list_segment/2, true),
          jsonpath: tree_paths(json, &jsonpath_segment/2, false)
        }
    end
  end

  def paths(_body), do: %{ignore: [], jsonpath: []}

  # Only a body that looks like an object or an array is decoded: text, XML
  # and empty bodies are common and simply have no paths.
  defp json_tree(body) do
    with <<first, _::binary>> when first in [?{, ?[] <- String.trim_leading(body),
         {:ok, json} when is_map(json) or is_list(json) <- Jason.decode(body) do
      json
    else
      _ -> nil
    end
  end

  defp tree_paths(json, segment, collapse_arrays?) do
    json
    |> walk("$", %{paths: MapSet.new(), values: %{}}, segment, collapse_arrays?)
    |> Map.fetch!(:paths)
    |> Enum.sort()
    |> Enum.take(@max_suggestions)
  end

  @doc """
  Suggestions for a mock (`test`) against the live response it is compared
  with. `live` may be nil when the exchange is gone; the mock's paths are then
  offered without a "changed" group.
  """
  @spec suggest(map(), map() | nil, map() | nil) :: [String.t()]
  def suggest(test, live, rules) do
    mock = decode(test)
    live_tree = if live, do: decode(live), else: nil

    changed =
      case {mock, live_tree} do
        {%{} = m, %{} = l} -> changed_paths(m, l)
        _ -> MapSet.new()
      end

    all =
      [mock, live_tree]
      |> Enum.reject(&is_nil/1)
      |> Enum.reduce(MapSet.new(), &MapSet.union(&2, &1.paths))

    ignore_rules = %{
      "body" => %{
        "ignored_field_patterns" => get_in(rules || %{}, ["body", "ignored_field_patterns"]) || []
      }
    }

    {first, rest} =
      all
      |> Enum.reject(&IgnoreRuleMatcher.body_path_ignored?(&1, ignore_rules))
      |> Enum.split_with(&MapSet.member?(changed, &1))

    (Enum.sort(first) ++ Enum.sort(rest)) |> Enum.take(@max_suggestions)
  end

  # `%{paths: MapSet, values: %{path => [scalar]}}`, or nil for a body that is
  # absent or not JSON (XML and text bodies get no suggestions).
  defp decode(record) do
    content_type = Map.get(record, :response_content_type) || ""

    with true <- String.contains?(String.downcase(content_type), "json"),
         body when is_binary(body) <- ResponseDiffer.response_body(record) do
      case Jason.decode(body) do
        {:ok, json} when is_map(json) or is_list(json) ->
          walk(json, "$", %{paths: MapSet.new(), values: %{}}, &ignore_segment/2, true)

        {:ok, _scalar} ->
          nil

        {:error, error} ->
          Logger.warning(
            "[BodyPathSuggestions] JSON body of #{inspect(Map.get(record, :id))} " <>
              "does not decode, no path suggestions from it: #{inspect(error)}"
          )

          nil
      end
    else
      _ -> nil
    end
  end

  # `segment` writes a key under its parent's path (nil: the key cannot be
  # written, and nothing under it is offered); `collapse?` folds nested arrays
  # into one `[*]`.
  defp walk(map, prefix, acc, segment, collapse?) when is_map(map) do
    Enum.reduce(map, acc, fn {key, value}, acc ->
      case segment.(prefix, to_string(key)) do
        nil ->
          acc

        path ->
          walk(value, path, %{acc | paths: MapSet.put(acc.paths, path)}, segment, collapse?)
      end
    end)
  end

  defp walk(list, prefix, acc, segment, collapse?) when is_list(list) do
    array =
      if collapse? and String.ends_with?(prefix, "[*]"), do: prefix, else: prefix <> "[*]"

    Enum.reduce(list, acc, &walk(&1, array, &2, segment, collapse?))
  end

  defp walk(scalar, path, acc, _segment, _collapse?) do
    %{acc | values: Map.update(acc.values, path, [scalar], &[scalar | &1])}
  end

  # A path differs when only one side has it, or when the scalars found at it
  # (directly, or as the elements of a scalar array under it) differ.
  defp changed_paths(mock, live) do
    one_sided =
      MapSet.symmetric_difference(mock.paths, live.paths)

    value_changed =
      for path <- MapSet.intersection(mock.paths, live.paths),
          leaf(mock, path) != leaf(live, path),
          into: MapSet.new(),
          do: path

    MapSet.union(one_sided, value_changed)
  end

  defp leaf(tree, path) do
    {Map.get(tree.values, path), Map.get(tree.values, path <> "[*]")}
  end

  defp ignore_segment(prefix, key) do
    case render_key(key) do
      nil -> nil
      rendered -> prefix <> "." <> rendered
    end
  end

  # An Ignore fields list is split on commas, so a key holding one cannot be
  # written in it.
  defp ignore_list_segment(prefix, key) do
    if String.contains?(key, ","), do: nil, else: ignore_segment(prefix, key)
  end

  defp jsonpath_segment(prefix, key) do
    cond do
      key =~ ~r/^[A-Za-z_][A-Za-z0-9_-]*$/ -> prefix <> "." <> key
      key == "" or (String.contains?(key, "\"") and String.contains?(key, "'")) -> nil
      String.contains?(key, "\"") -> prefix <> "['" <> key <> "']"
      true -> prefix <> ~s([") <> key <> ~s("])
    end
  end

  defp render_key(""), do: nil

  defp render_key(key) do
    cond do
      String.contains?(key, "\"") -> nil
      String.contains?(key, "'") -> ~s(") <> key <> ~s(")
      needs_quotes?(key) -> "'" <> key <> "'"
      true -> key
    end
  end

  defp needs_quotes?(key) do
    String.contains?(key, [".", "[", "]"]) or String.trim(key) != key
  end
end
