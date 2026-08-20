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

  Note this is NOT `Testing.BodyPaths` syntax (which collapses arrays to `[]`
  for the staleness drift finding). The two vocabularies serve different
  removers, so `suggest/2` emits `[*]` deliberately.

  ## What gets suggested

  `suggest/2` walks the expected and actual bodies together and returns the
  paths on which they disagree — both value differences and keys present on
  only one side, since either fails an `equals` comparison and deleting the
  path from both sides fixes either.

  A path is only suggested if the assertion's remover can actually apply it.
  `remove_path/2` reaches an array through its map key (`items[*]`), so an
  array that is not addressable that way — a root-level array, or an array
  nested directly inside another array — cannot be expressed and its contents
  are skipped rather than suggested as a path that would silently do nothing.
  """

  @doc """
  Splits a stored `ignore_fields` string into its individual paths.

  Blank entries are dropped, so a trailing comma is harmless.
  """
  @spec parse(binary() | nil | term()) :: [binary()]
  def parse(nil), do: []

  def parse(value) when is_binary(value) do
    value
    |> String.split(",")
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

  # Parse a JSONPath like "$.user.email" or "$.items[*].id" into segments.
  defp parse_path(path) do
    path
    |> String.trim_leading("$.")
    |> String.trim_leading("$")
    |> String.split(".")
    |> Enum.map(fn segment ->
      case Regex.run(~r/^(.+)\[\*\]$/, segment) do
        [_, array_name] -> {:array_wildcard, array_name}
        nil -> segment
      end
    end)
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
      child = path <> "." <> to_string(key)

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
