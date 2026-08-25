defmodule ReactiveProxy.Testing.Assertions.IgnoreFields do
  @moduledoc """
  The `ignore_fields` setting shared by the body assertions, and the suggestion
  engine behind the review modal's "Ignore field" chips.

  `ignore_fields` is a comma-separated list of JSONPaths that are deleted from
  BOTH sides before an `equals` comparison, so a field that drifts every run —
  a timestamp, a correlation id, a generated uuid — stops failing the assertion
  without weakening what is left.

  ## Path syntax

  The syntax is the one `RequestBodyAssertion` and `ResponseBodyAssertion`
  already remove with: dotted keys under an optional `$.` root, and `[*]` for
  "every element of this array":

      $.created_date
      $.metadata.updated_at
      $.items[*].id

  A key that itself contains a dot — `@odata.etag`, common in OData payloads —
  is written QUOTED, otherwise the dot reads as nesting and the path silently
  removes nothing:

      $.["@odata.etag"]
      $.'@odata.etag'
      $.value[*].["@odata.etag"]

  Single or double quotes, with or without the surrounding brackets, all parse
  the same. `suggest/2` emits the bracket form for such keys.

  Note this is NOT `Testing.BodyPaths` syntax (which collapses arrays to `[]`
  for the staleness drift finding). The two vocabularies serve different
  removers, so `suggest/2` emits `[*]` deliberately.

  ## What gets suggested

  `suggest/2` walks the expected and actual bodies together and returns the
  paths on which they disagree — both value differences and keys present on
  only one side, since either fails an `equals` comparison and deleting the
  path from both sides fixes either.

  A path is only suggested if the assertion's remover can actually apply it —
  `removable?/1` is the gate, and it mirrors `parse_path/1` + `remove_path/2`
  so the two cannot drift. `remove_path/2` reaches an array through its map
  key (`items[*]`), which rules out two shapes:

    * the ROOT (`$`) — it parses to a single empty segment that matches no
      remover clause, so it is dropped. There is deliberately no way to ignore
      the whole body: that would make an `equals` assertion pass
      unconditionally, which is deleting the assertion, not ignoring a field.
    * a TERMINAL `[*]` (`$.rows[*]`) — the remover maps each element through
      `remove_path(element, [])`, which is identity. These collapse to the
      nearest ancestor that IS removable (`$.rows`).

  Both used to be emitted verbatim, so the review modal offered an "Ignore"
  chip that wrote a path into `ignore_fields`, stripped nothing from either
  side, and left the assertion failing exactly as before.
  """

  @doc """
  Splits a stored `ignore_fields` string into its individual paths.

  Blank entries are dropped, so a trailing comma is harmless.
  """
  @spec parse(binary() | nil | term()) :: [binary()]
  def parse(nil), do: []

  def parse(value) when is_binary(value) do
    value
    |> split_outside_quotes(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  def parse(_), do: []

  @doc """
  Adds paths to an existing `ignore_fields` string.

  Existing entries keep their order and position — this is a value a human may
  have typed and curated in the editor, so it is appended to, never rewritten.
  Duplicates are dropped.
  """
  @spec merge(binary() | nil, [binary()]) :: binary()
  def merge(existing, new_paths) when is_list(new_paths) do
    (parse(existing) ++ Enum.map(new_paths, &String.trim/1))
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
    |> Enum.join(", ")
  end

  @body_assertion_types ~w(request_body response_body)

  @doc """
  Normalises the tenant-level pattern list into plain paths.

  The stored shape mirrors the staleness rules (`%{"path" => …, "reason" => …}`),
  but plain strings are accepted too so callers can pass either.
  """
  @spec paths([map() | binary()] | nil) :: [binary()]
  def paths(nil), do: []

  def paths(patterns) when is_list(patterns) do
    patterns
    |> Enum.map(fn
      %{"path" => path} when is_binary(path) -> String.trim(path)
      %{path: path} when is_binary(path) -> String.trim(path)
      path when is_binary(path) -> String.trim(path)
      _ -> ""
    end)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  def paths(_), do: []

  @doc """
  Folds tenant-global ignore paths into every body assertion of an assertions
  structure, including ones nested in groups.

  Applied to the structure ONCE before evaluation rather than threaded through
  the recursion, so the evaluator and every assertion module stay unaware that
  tenant-level rules exist. The result is transient — nothing is written back
  to the test, so removing the tenant rule restores the strict comparison.

  An assertion's own `ignore_fields` is preserved and extended, never replaced.
  """
  @spec apply_global(term(), [map() | binary()]) :: term()
  def apply_global(structure, patterns) do
    case paths(patterns) do
      [] -> structure
      global -> merge_into(structure, global)
    end
  end

  defp merge_into(%{"type" => type} = assertion, global) when type in @body_assertion_types do
    Map.put(assertion, "ignore_fields", merge(Map.get(assertion, "ignore_fields"), global))
  end

  defp merge_into(node, global) when is_map(node) do
    Map.new(node, fn {key, value} -> {key, merge_into(value, global)} end)
  end

  defp merge_into(list, global) when is_list(list),
    do: Enum.map(list, &merge_into(&1, global))

  defp merge_into(other, _global), do: other

  @doc """
  A path as a flat dotted string, with quoted segments resolved to bare keys.

  For consumers that compare paths as STRINGS rather than walking segments —
  `Testing.IgnoreRuleMatcher`, where a key's own dots are indistinguishable
  from nesting anyway. Sharing this parse is what keeps the staleness ignore
  box and the assertion ignore box accepting the same syntax.

      flatten_path(~s($.["@odata.etag"]))  #=> "@odata.etag"
      flatten_path("$.items[*].id")        #=> "items[*].id"
  """
  @spec flatten_path(binary()) :: binary()
  def flatten_path(path) when is_binary(path) do
    path
    |> parse_path()
    |> Enum.map_join(".", fn
      {:array_wildcard, name} -> name <> "[*]"
      key -> key
    end)
  end

  def flatten_path(path), do: path

  @doc """
  Deletes every ignored path from a decoded JSON term.

  This is THE remover both body assertions strip with, so the syntax
  `suggest/2` emits and the syntax that actually gets removed cannot drift
  apart. A path that matches nothing is a no-op.
  """
  @spec strip(term(), binary() | nil) :: term()
  def strip(json, ignore_fields) do
    ignore_fields
    |> parse()
    |> Enum.map(&parse_path/1)
    |> Enum.reduce(json, &remove_path(&2, &1))
  end

  @doc """
  Whether `strip/2` can actually delete this path.

  The suggestion engine gates on this so a chip never offers a path that would
  silently do nothing; it is also the check to reach for when validating a
  hand-typed `ignore_fields` value.

  Removable means every segment is non-empty AND the last one is a plain key.
  A trailing `[*]` is not: `remove_path/2` rewrites each element of the array
  with `remove_path(element, [])`, which returns it unchanged.
  """
  @spec removable?(term()) :: boolean()
  def removable?(path) when is_binary(path) do
    case parse_path(path) do
      [] -> false
      segments -> Enum.all?(segments, &segment_present?/1) and plain_key?(List.last(segments))
    end
  end

  def removable?(_), do: false

  # The path itself when it is removable, the closest removable ancestor when
  # it is not, or nil when there is none (the root). A terminal `[*]` has an
  # ancestor — the map key the array hangs off — so `$.rows[*]` becomes
  # `$.rows`, which deletes the array wholesale. The root has nothing above it.
  defp nearest_removable(path) do
    segments = parse_path(path)

    cond do
      segments == [] -> nil
      not Enum.all?(segments, &segment_present?/1) -> nil
      plain_key?(List.last(segments)) -> path
      true -> segments |> List.replace_at(-1, wildcard_name(List.last(segments))) |> render_path()
    end
  end

  defp segment_present?({:array_wildcard, name}), do: name != ""
  defp segment_present?(key) when is_binary(key), do: key != ""

  # A key carrying BOTH quote styles cannot be written back as a path, so it is
  # not offered as a suggestion — `render_key/1` would emit something that does
  # not parse back to this key.
  defp plain_key?(key) when is_binary(key),
    do: key != "" and not (String.contains?(key, "\"") and String.contains?(key, "'"))

  defp plain_key?(_), do: false

  defp wildcard_name({:array_wildcard, name}), do: name

  defp render_path(segments) do
    "$." <>
      Enum.map_join(segments, ".", fn
        {:array_wildcard, name} -> render_key(name) <> "[*]"
        key -> render_key(key)
      end)
  end

  @doc false
  # A key is emitted quoted when it carries a character the path grammar would
  # otherwise read as syntax — a dot above all. Without this, `suggest/2`
  # offered `$.@odata.etag`, which the remover read as `@odata` -> `etag` and
  # silently deleted nothing.
  def render_key(key) when is_binary(key) do
    cond do
      not String.contains?(key, [".", "[", "]", "'", "\""]) -> key
      not String.contains?(key, "\"") -> ~s([") <> key <> ~s("])
      not String.contains?(key, "'") -> "['" <> key <> "']"
      # Both quote styles inside one key: not expressible, and `removable?/1`
      # says so rather than emitting a path that would not round-trip.
      true -> key
    end
  end

  # Parse a JSONPath like "$.user.email", "$.items[*].id" or
  # `$.["@odata.etag"]` into segments.
  defp parse_path(path) do
    path
    |> String.trim_leading("$.")
    |> String.trim_leading("$")
    |> split_outside_quotes(".")
    |> Enum.map(&parse_segment/1)
  end

  # A segment is an optional `[*]` suffix on a key, and the key may be quoted
  # (bracketed or not) so that a dot inside it is part of the NAME rather than
  # a level of nesting.
  defp parse_segment(raw) do
    case Regex.run(~r/^(.*)\[\*\]$/, raw) do
      [_, base] -> {:array_wildcard, unquote_key(base)}
      nil -> unquote_key(raw)
    end
  end

  defp unquote_key(raw) do
    raw
    |> String.trim()
    |> strip_brackets()
    |> strip_quotes()
  end

  defp strip_brackets(<<"[", rest::binary>> = raw) do
    if String.ends_with?(raw, "]") do
      rest |> binary_part(0, byte_size(rest) - 1) |> String.trim()
    else
      raw
    end
  end

  defp strip_brackets(raw), do: raw

  defp strip_quotes(<<quote::utf8, rest::binary>> = raw) when quote in [?", ?'] do
    if byte_size(rest) >= 1 and String.ends_with?(rest, <<quote::utf8>>) do
      binary_part(rest, 0, byte_size(rest) - 1)
    else
      raw
    end
  end

  defp strip_quotes(raw), do: raw

  # Split on `delimiter`, but not inside quotes or brackets — the whole point
  # of the quoted form is that the delimiter can appear in a key.
  defp split_outside_quotes(value, delimiter) do
    {parts, current, _quote, _depth} =
      value
      |> String.graphemes()
      |> Enum.reduce({[], "", nil, 0}, fn char, {parts, current, quote, depth} ->
        cond do
          quote && char == quote -> {parts, current <> char, nil, depth}
          quote -> {parts, current <> char, quote, depth}
          char in ["\"", "'"] -> {parts, current <> char, char, depth}
          char == "[" -> {parts, current <> char, quote, depth + 1}
          char == "]" -> {parts, current <> char, quote, max(depth - 1, 0)}
          char == delimiter and depth == 0 -> {[current | parts], "", quote, depth}
          true -> {parts, current <> char, quote, depth}
        end
      end)

    Enum.reverse([current | parts])
  end

  defp remove_path(json, []) when is_map(json), do: json
  defp remove_path(json, []) when is_list(json), do: json

  defp remove_path(json, [segment | rest]) when is_map(json) do
    case segment do
      {:array_wildcard, array_name} ->
        case Map.get(json, array_name) do
          list when is_list(list) ->
            Map.put(json, array_name, Enum.map(list, &remove_path(&1, rest)))

          _ ->
            json
        end

      key when is_binary(key) ->
        if rest == [] do
          Map.delete(json, key)
        else
          case Map.get(json, key) do
            nil -> json
            nested -> Map.put(json, key, remove_path(nested, rest))
          end
        end
    end
  end

  defp remove_path(json, _path), do: json

  @doc """
  The paths on which two bodies disagree, as ignore-field paths.

  Accepts raw JSON strings or already-decoded terms. Returns `[]` when either
  side is not decodable JSON — there is nothing to suggest for a body the
  remover could not parse anyway.
  """
  @spec suggest(term(), term()) :: [binary()]
  def suggest(expected, actual) do
    with {:ok, expected_json} <- decode(expected),
         {:ok, actual_json} <- decode(actual) do
      expected_json
      |> diff_paths(actual_json, "$")
      |> Enum.map(&nearest_removable/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Enum.sort()
    else
      :error -> []
    end
  end

  defp decode(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, json} -> {:ok, json}
      {:error, _} -> :error
    end
  end

  defp decode(body) when is_map(body) or is_list(body), do: {:ok, body}
  defp decode(_), do: :error

  # -- Walk -------------------------------------------------------------------

  defp diff_paths(expected, actual, path) when is_map(expected) and is_map(actual) do
    expected
    |> Map.keys()
    |> Enum.concat(Map.keys(actual))
    |> Enum.uniq()
    |> Enum.flat_map(fn key ->
      child = path <> "." <> render_key(to_string(key))

      case {Map.fetch(expected, key), Map.fetch(actual, key)} do
        {{:ok, expected_value}, {:ok, actual_value}} ->
          diff_paths(expected_value, actual_value, child)

        # Present on one side only: still fails `equals`, and deleting the key
        # from both sides is a no-op where it is already absent.
        _ ->
          [child]
      end
    end)
  end

  defp diff_paths(expected, actual, path) when is_list(expected) and is_list(actual) do
    cond do
      expected == actual ->
        []

      # A length change is not a per-field drift — the array itself is what
      # differs, and `$.items` is a path the remover can delete wholesale.
      length(expected) != length(actual) ->
        [path]

      # `[*]` only resolves when the array hangs off a map key. Anywhere else
      # there is no expressible path, so report the nearest one that IS
      # expressible instead of emitting a no-op.
      not array_addressable?(path) ->
        [path]

      true ->
        [expected, actual]
        |> Enum.zip_with(& &1)
        |> Enum.flat_map(fn [expected_item, actual_item] ->
          diff_paths(expected_item, actual_item, path <> "[*]")
        end)
    end
  end

  defp diff_paths(same, same, _path), do: []
  defp diff_paths(_expected, _actual, path), do: [path]

  # The root itself, and an element position inside another array, cannot carry
  # a `name[*]` segment — see the moduledoc.
  defp array_addressable?("$"), do: false
  defp array_addressable?(path), do: not String.ends_with?(path, "[*]")
end
