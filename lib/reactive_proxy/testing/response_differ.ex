defmodule ReactiveProxy.Testing.ResponseDiffer do
  @moduledoc """
  Generates diffs between test responses and newer HTTP exchange responses.

  This module compares the response from a test (mock) with a newer exchange
  response to identify what has changed. It supports:

  - JSON structural diffs (fields added/removed/changed)
  - Text line-by-line diffs
  - Binary hash comparison
  - Header diffs (stable headers only)
  - Status code change detection

  The diff output is designed to be both machine-readable (for storage/analysis)
  and human-friendly (for UI display).
  """

  require Logger

  alias ReactiveProxy.BodyStorage
  alias ReactiveProxy.Testing.ResponseComparability, as: Comparability

  # Ceiling on the line-by-line diff. Above this the bodies are summarised
  # rather than diffed - see `too_large_to_diff?/2`.
  @max_diff_lines 5_000

  @doc "The most lines a body may have to be diffed line by line; above it, a summary."
  @spec max_diff_lines() :: pos_integer()
  def max_diff_lines, do: @max_diff_lines

  # Headers to exclude from diff (volatile/unstable values)
  @volatile_headers [
    "date",
    "set-cookie",
    "etag",
    "age",
    "expires",
    "last-modified",
    "content-length",
    "transfer-encoding",
    "x-request-id",
    "x-response-id",
    "x-runtime",
    "x-powered-by",
    "server",
    "via",
    "cf-ray",
    "x-amz-request-id",
    "x-amz-id-2",
    "x-cache",
    "x-served-by",
    "x-timer",
    "reactive-proxy-"
  ]

  @doc """
  Generates a complete diff between a test and an exchange.

  Returns a map containing:
  - `status_code_changed`: boolean
  - `status_code_old`: integer
  - `status_code_new`: integer
  - `response_diff`: text diff of response bodies
  - `headers_diff`: map of header changes
  - `diff_summary`: high-level summary of changes
  - `skipped_comparison`: `nil`, or why body/headers were not compared

  `rules` are the merged test + tenant ignore rules
  (`IgnoreRuleMatcher.merge_ignore_rules/2`). They decide whether two different
  status codes count as the same outcome; without them only an exact status
  match allows the body and headers to be compared. Every caller — the
  staleness checker, the candidate sweeper and the review modal — passes the
  same rules, so all three agree on what was compared.

  ## Example

      iex> test = %Test{status_code: 200, response_text_body: "{...}"}
      iex> exchange = %HttpExchange{status_code: 201, response_text_body: "{...}"}
      iex> ResponseDiffer.generate_diff(test, exchange)
      %{
        status_code_changed: true,
        status_code_old: 200,
        status_code_new: 201,
        response_diff: "...",
        headers_diff: %{...},
        diff_summary: %{fields_added: 1, fields_changed: 2, fields_removed: 0}
      }
  """
  def generate_diff(test, exchange, rules \\ %{}) do
    base = %{
      status_code_changed: test.status_code != exchange.status_code,
      status_code_old: test.status_code,
      status_code_new: exchange.status_code
    }

    cond do
      # The statuses are still an open question for the operator, so nothing
      # below them is compared yet — a 201 payload may be a different shape,
      # and offering it as an update to a 200 mock mixes two response shapes
      # into one mock. See `ResponseComparability`.
      not Comparability.statuses_comparable?(test.status_code, exchange.status_code, rules) ->
        Map.merge(base, %{
          response_diff: nil,
          headers_diff: %{},
          diff_summary: %{"comparison" => "status_only"},
          skipped_comparison: :status_mismatch
        })

      # JSON against an HTML block page says nothing. Headers still compare —
      # `content-type` is not volatile, so the change itself stays visible.
      not Comparability.bodies_comparable?(
        test.response_content_type,
        exchange.response_content_type
      ) ->
        Map.merge(base, %{
          response_diff: nil,
          headers_diff: diff_headers(test.response_headers, exchange.response_headers),
          # A constant summary on purpose: every exchange whose content type has
          # moved tells the same story, so `identical_diff_exists?` collapses
          # them into one candidate instead of one per sampled exchange.
          diff_summary: %{"comparison" => "body_not_compared"},
          skipped_comparison: :content_type_mismatch
        })

      true ->
        # Read once, use twice — a file-backed body would otherwise be fetched
        # from storage four times per candidate.
        test_body = get_response_body(test)
        exchange_body = get_response_body(exchange)

        Map.merge(base, %{
          response_diff: diff_responses(test, exchange, test_body, exchange_body),
          headers_diff: diff_headers(test.response_headers, exchange.response_headers),
          diff_summary: generate_summary(test, exchange, test_body, exchange_body),
          skipped_comparison: nil
        })
    end
  end

  @doc """
  Whether a diff result carries anything reviewable at all.

  A diff with no body, header or status change needs no decision from anyone,
  so callers use this before offering it as an update candidate (see
  `ReactiveProxy.Workers.TestStalenessChecker` and
  `ReactiveProxy.Testing.CandidateSweeper`).
  """
  @spec has_changes?(map()) :: boolean()
  def has_changes?(diff_result) do
    body = Map.get(diff_result, :response_diff)
    headers = Map.get(diff_result, :headers_diff)

    body_changed? =
      is_binary(body) and
        (String.contains?(body, ["\n+ ", "\n- "]) or String.starts_with?(body, ["+ ", "- "]))

    headers_changed? = headers not in [nil, %{}]

    body_changed? or headers_changed? or Map.get(diff_result, :status_code_changed) == true
  end

  # Bodies can be file-backed, so `generate_diff/3` reads each one once and
  # hands them to both the diff and the summary rather than letting each helper
  # fetch its own copy.
  defp diff_responses(test, exchange, test_body, exchange_body) do
    test_content_type = test.response_content_type || ""
    exchange_content_type = exchange.response_content_type || ""

    Logger.debug("""
    [ResponseDiffer] Diffing responses:
      Test content type: #{inspect(test_content_type)}
      Exchange content type: #{inspect(exchange_content_type)}
      Test body size: #{byte_size(test_body || "")} bytes
      Exchange body size: #{byte_size(exchange_body || "")} bytes
    """)

    cond do
      # Both are JSON
      json?(test_content_type) and json?(exchange_content_type) ->
        diff_json(test_body, exchange_body)

      # Both are text or at least one is text (try text diff)
      text?(test_content_type) or text?(exchange_content_type) ->
        diff_text(test_body, exchange_body)

      # Binary or mixed types
      true ->
        diff_binary(test_body, exchange_body)
    end
  end

  defp generate_summary(test, exchange, test_body, exchange_body) do
    size_delta = byte_size(exchange_body || "") - byte_size(test_body || "")

    test_ct = test.response_content_type || ""
    exchange_ct = exchange.response_content_type || ""

    summary_for_content_type(test_ct, exchange_ct, test_body, exchange_body, size_delta)
  end

  defp summary_for_content_type(test_ct, exchange_ct, test_body, exchange_body, size_delta) do
    cond do
      json?(test_ct) and json?(exchange_ct) ->
        json_summary(test_body, exchange_body, size_delta)

      xml?(test_ct) or xml?(exchange_ct) ->
        text_summary("xml", test_body, exchange_body, size_delta)

      text?(test_ct) or text?(exchange_ct) ->
        text_summary("text", test_body, exchange_body, size_delta)

      true ->
        binary_summary(size_delta)
    end
  end

  defp json_summary(test_body, exchange_body, size_delta) do
    counts = count_json_changes(test_body, exchange_body)

    %{
      content_type: "json",
      fields_added: counts.fields_added,
      fields_changed: counts.fields_changed,
      fields_removed: counts.fields_removed,
      array_items_added: counts.array_items_added,
      array_items_removed: counts.array_items_removed,
      total_changes:
        counts.fields_added + counts.fields_changed + counts.fields_removed +
          counts.array_items_added + counts.array_items_removed,
      size_change_bytes: size_delta
    }
  end

  defp text_summary(content_type, test_body, exchange_body, size_delta) do
    {added, changed, removed} = count_text_changes(test_body, exchange_body)

    %{
      content_type: content_type,
      fields_added: added,
      fields_changed: changed,
      fields_removed: removed,
      array_items_added: 0,
      array_items_removed: 0,
      total_changes: added + changed + removed,
      size_change_bytes: size_delta
    }
  end

  defp binary_summary(size_delta) do
    %{
      content_type: "binary",
      fields_added: 0,
      fields_changed: 0,
      fields_removed: 0,
      array_items_added: 0,
      array_items_removed: 0,
      total_changes: 0,
      size_change_bytes: size_delta
    }
  end

  @doc """
  The stored response body of a test or exchange record, whatever its storage
  (inline text, inline binary, or file-backed). Read failures are logged at
  warning and return `nil` — absence is never treated as an empty body.
  """
  @spec response_body(map()) :: binary() | nil
  def response_body(%{response_text_body: body}) when is_binary(body), do: body
  def response_body(%{response_binary_body: body}) when is_binary(body), do: body

  def response_body(%{response_body_file_path: path}) when is_binary(path) do
    read_body_file(path, "response")
  end

  def response_body(_), do: nil

  @doc """
  The stored request body of a test or exchange record — the request-side twin
  of `response_body/1`, with the same storage handling and nil-on-failure
  contract. Used by the staleness relevance gate's lazy body loaders.
  """
  @spec request_body(map()) :: binary() | nil
  def request_body(%{request_text_body: body}) when is_binary(body), do: body
  def request_body(%{request_binary_body: body}) when is_binary(body), do: body

  def request_body(%{request_body_file_path: path}) when is_binary(path) do
    read_body_file(path, "request")
  end

  def request_body(_), do: nil

  @doc """
  The diff of two bodies of one content type, in the format the staleness
  review shows (`"  "` / `"- "` / `"+ "` line prefixes, JSON pretty-printed
  before the line diff, a hash-and-size summary for binary content). The
  pipeline editor's preview diffs a body before and after its steps with it.
  A content type that names neither JSON nor text is treated as text when
  both bodies are valid UTF-8. JSON keeps each object's keys in the order
  the body has them: a pipeline step writes them in the order of its
  mapping or script, and the diff shows that order. (The staleness review
  sorts them, so a response whose keys only moved shows no change.)
  """
  @spec diff_bodies(binary() | nil, binary() | nil, String.t() | nil) :: String.t()
  def diff_bodies(old_body, new_body, content_type) do
    cond do
      json?(content_type) ->
        diff_json(old_body, new_body, :ordered)

      text?(content_type) ->
        diff_text(old_body, new_body)

      String.valid?(old_body || "") and String.valid?(new_body || "") ->
        diff_text(old_body, new_body)

      true ->
        diff_binary(old_body, new_body)
    end
  end

  # Private helper functions

  # BodyStorage enforces storage-root containment; the column is API-writable
  # and the content is rendered back in the diff UI.
  defp read_body_file(path, kind) do
    case BodyStorage.retrieve_body(%{storage_type: :file, file_path: path}) do
      {:ok, content} ->
        content

      {:error, reason} ->
        Logger.warning(
          "[ResponseDiffer] Failed to read #{kind} body file #{path}: #{inspect(reason)}"
        )

        nil
    end
  end

  defp get_response_body(record), do: response_body(record)

  defp json?(content_type) when is_binary(content_type) do
    String.contains?(String.downcase(content_type), "json")
  end

  defp json?(_), do: false

  defp text?(content_type) when is_binary(content_type) do
    content_type_lower = String.downcase(content_type)

    String.contains?(content_type_lower, "text") or
      String.contains?(content_type_lower, "html") or
      String.contains?(content_type_lower, "xml") or
      String.contains?(content_type_lower, "javascript")
  end

  defp text?(_), do: false

  defp xml?(content_type) when is_binary(content_type) do
    String.contains?(String.downcase(content_type), "xml")
  end

  defp xml?(_), do: false

  # JSON diff using simple field comparison. `:sorted` (the staleness
  # review) decodes objects into maps, so the keys come out sorted and a
  # reordering is no change; `:ordered` (`diff_bodies/3`) keeps each
  # object's keys in the body's order.
  defp diff_json(old_body, new_body, order \\ :sorted) do
    with {:ok, old_json} <- decode_json(old_body, order),
         {:ok, new_json} <- decode_json(new_body, order) do
      # Generate a simple textual diff
      old_formatted = Jason.encode!(old_json, pretty: true)
      new_formatted = Jason.encode!(new_json, pretty: true)

      generate_text_diff(old_formatted, new_formatted)
    else
      _ ->
        # Fall back to text diff if JSON parsing fails
        diff_text(old_body, new_body)
    end
  end

  defp decode_json(body, order \\ :sorted)

  defp decode_json(body, :ordered) when is_binary(body),
    do: Jason.decode(body, objects: :ordered_objects)

  defp decode_json(body, :sorted) when is_binary(body), do: Jason.decode(body)

  defp decode_json(_body, _order), do: {:error, :not_json}

  # Text diff using line-by-line comparison
  defp diff_text(old_body, new_body) do
    generate_text_diff(old_body || "", new_body || "")
  end

  # Binary diff using hash comparison
  defp diff_binary(old_body, new_body) do
    old_hash = :crypto.hash(:sha256, old_body || "") |> Base.encode16()
    new_hash = :crypto.hash(:sha256, new_body || "") |> Base.encode16()

    old_size = byte_size(old_body || "")
    new_size = byte_size(new_body || "")

    if old_hash == new_hash do
      "Binary content unchanged"
    else
      """
      Binary content changed
      Old: #{format_size(old_size)} (SHA256: #{String.slice(old_hash, 0..15)}...)
      New: #{format_size(new_size)} (SHA256: #{String.slice(new_hash, 0..15)}...)
      Size change: #{format_size_change(new_size - old_size)}
      """
    end
  end

  # Generate a unified diff format.
  #
  # Uses the Myers algorithm (`List.myers_difference/2`) so the unchanged lines
  # are the longest common subsequence of the two bodies. The previous
  # implementation compared by line index, which meant a single inserted or
  # removed line shifted every following line and reported the whole remainder
  # of the body as changed — one deleted key could render as hundreds of edits.
  #
  # Emits the same column-0 `"  "` / `"- "` / `"+ "` prefixes as before: the
  # ignore rules, the staleness checker and the diff viewer all parse them, and
  # diffs already stored on update candidates are in this format. Removals are
  # emitted before insertions, which `IgnoreRuleMatcher` relies on when pairing
  # the two sides of a change.
  defp generate_text_diff(old_text, new_text) do
    old_lines = String.split(old_text, "\n")
    new_lines = String.split(new_text, "\n")

    cond do
      old_text == new_text ->
        Enum.map_join(old_lines, "\n", &("  " <> &1))

      too_large_to_diff?(old_lines, new_lines) ->
        oversized_diff(old_lines, new_lines)

      true ->
        old_lines
        |> List.myers_difference(new_lines)
        |> Enum.flat_map(fn
          {:eq, lines} -> Enum.map(lines, &("  " <> &1))
          {:del, lines} -> Enum.map(lines, &("- " <> &1))
          {:ins, lines} -> Enum.map(lines, &("+ " <> &1))
        end)
        |> Enum.join("\n")
    end
  end

  # Myers is O(N x D) in the edit distance, so a large body that changed a lot
  # can cost O(N^2). `ResponseDiffer` runs synchronously inside the LiveView
  # when a review modal opens, where there is no timeout to catch it, so bail
  # out above a line ceiling instead of freezing the page.
  defp too_large_to_diff?(old_lines, new_lines) do
    length(old_lines) > @max_diff_lines or length(new_lines) > @max_diff_lines
  end

  # Keeps the `- ` / `+ ` prefixes so the change is still detected by
  # `diff_has_changes?/1` and is not silently swallowed as "no changes".
  defp oversized_diff(old_lines, new_lines) do
    """
    - <previous body: #{length(old_lines)} lines>
    + <new body: #{length(new_lines)} lines>
      Body exceeds #{@max_diff_lines} lines - shown as a summary instead of a line diff.
    """
    |> String.trim_trailing()
  end

  # Diff headers, excluding volatile ones. Header NAMES are case-insensitive
  # (RFC 9110 §5.1) and stored keys preserve original casing, so entries are
  # matched on the downcased name (otherwise "Content-Type" vs "content-type"
  # would falsely diff as added+removed); one original casing is kept for the
  # reported key.
  defp diff_headers(old_headers, new_headers) when is_map(old_headers) and is_map(new_headers) do
    old_stable = old_headers |> filter_stable_headers() |> index_by_lower_name()
    new_stable = new_headers |> filter_stable_headers() |> index_by_lower_name()

    all_keys =
      MapSet.union(
        MapSet.new(Map.keys(old_stable)),
        MapSet.new(Map.keys(new_stable))
      )

    Enum.reduce(all_keys, %{}, fn lower, acc ->
      old_entry = Map.get(old_stable, lower)
      new_entry = Map.get(new_stable, lower)
      {display_key, _} = new_entry || old_entry
      old_value = old_entry && elem(old_entry, 1)
      new_value = new_entry && elem(new_entry, 1)

      cond do
        old_value == new_value ->
          acc

        old_value == nil ->
          Map.put(acc, display_key, %{change: "added", value: new_value})

        new_value == nil ->
          Map.put(acc, display_key, %{change: "removed", value: old_value})

        true ->
          Map.put(acc, display_key, %{change: "changed", old: old_value, new: new_value})
      end
    end)
  end

  defp diff_headers(_old, _new), do: %{}

  # Index headers by downcased name, remembering one original casing for display.
  defp index_by_lower_name(headers) do
    Map.new(headers, fn {k, v} -> {String.downcase(to_string(k)), {to_string(k), v}} end)
  end

  defp filter_stable_headers(headers) when is_map(headers) do
    headers
    |> Enum.reject(fn {key, _value} ->
      key_lower = String.downcase(to_string(key))

      Enum.any?(@volatile_headers, fn excluded ->
        String.starts_with?(key_lower, excluded)
      end)
    end)
    |> Map.new()
  end

  # Count changes in JSON with detailed categorization
  defp count_json_changes(old_body, new_body) do
    with {:ok, old_json} <- decode_json(old_body),
         {:ok, new_json} <- decode_json(new_body) do
      old_fields = flatten_json(old_json)
      new_fields = flatten_json(new_json)

      old_keys = MapSet.new(Map.keys(old_fields))
      new_keys = MapSet.new(Map.keys(new_fields))

      added_keys = MapSet.difference(new_keys, old_keys) |> MapSet.to_list()
      removed_keys = MapSet.difference(old_keys, new_keys) |> MapSet.to_list()

      # Get array indices that exist in both old and new (for structural change detection)
      old_array_indices = extract_array_indices(old_keys)
      new_array_indices = extract_array_indices(new_keys)
      common_array_indices = MapSet.intersection(old_array_indices, new_array_indices)

      # Categorize added/removed keys into array items vs object fields
      {array_items_added, object_fields_added} = categorize_keys(added_keys, common_array_indices)

      {array_items_removed, object_fields_removed} =
        categorize_keys(removed_keys, common_array_indices)

      # Count value changes (same key, different value)
      changed =
        MapSet.intersection(old_keys, new_keys)
        |> Enum.count(fn key ->
          Map.get(old_fields, key) != Map.get(new_fields, key)
        end)

      # Return detailed counts
      %{
        fields_added: length(object_fields_added),
        fields_removed: length(object_fields_removed),
        fields_changed: changed,
        array_items_added: length(array_items_added),
        array_items_removed: length(array_items_removed)
      }
    else
      _ ->
        %{
          fields_added: 0,
          fields_removed: 0,
          fields_changed: 0,
          array_items_added: 0,
          array_items_removed: 0
        }
    end
  end

  # Extract unique array index prefixes from keys
  # e.g., from ["items[0].name", "items[1].name", "data[0]"] -> ["items[0]", "items[1]", "data[0]"]
  defp extract_array_indices(keys) do
    keys
    |> Enum.flat_map(fn key ->
      # Find all array index patterns in the key
      Regex.scan(~r/^(.*?\[\d+\])/, key)
      |> Enum.map(fn [_, prefix] -> prefix end)
    end)
    |> MapSet.new()
  end

  # Categorize keys into array item count changes vs structural/field changes
  # - Array item count: fields within NEW array indices (not in common_indices)
  # - Structural change: new fields within EXISTING array indices (in common_indices)
  #   or non-array fields
  defp categorize_keys(keys, common_array_indices) do
    Enum.split_with(keys, fn key ->
      # Check if this key belongs to a new array index (not in common)
      case Regex.run(~r/^(.*?\[\d+\])/, key) do
        [_, array_prefix] ->
          # It's an array-related key - is it in a NEW array index?
          not MapSet.member?(common_array_indices, array_prefix)

        nil ->
          # Not an array key - it's a structural/field change
          false
      end
    end)
  end

  # Count changes in text (line-based)
  # Counted from the same Myers diff that `generate_text_diff/2` renders, so the
  # summary and the visible diff agree. Set difference was used here before,
  # which collapsed repeated lines into one and reported a pure reordering as no
  # change at all.
  #
  # `changed` stays 0: text has no "changed" category, and `IgnoreRuleMatcher`
  # treats a 1-added/1-removed text diff as a value change.
  defp count_text_changes(old_body, new_body) do
    old_lines = String.split(old_body || "", "\n")
    new_lines = String.split(new_body || "", "\n")

    cond do
      old_body == new_body ->
        {0, 0, 0}

      # Same ceiling as the rendered diff. The counts are necessarily coarser
      # here - every line counts as changed - so a capped body is never mistaken
      # for a small edit by the granular ignore rules.
      too_large_to_diff?(old_lines, new_lines) ->
        {length(new_lines), 0, length(old_lines)}

      true ->
        {added, removed} =
          old_lines
          |> List.myers_difference(new_lines)
          |> Enum.reduce({0, 0}, fn
            {:eq, _lines}, acc -> acc
            {:ins, lines}, {added, removed} -> {added + length(lines), removed}
            {:del, lines}, {added, removed} -> {added, removed + length(lines)}
          end)

        {added, 0, removed}
    end
  end

  # Flatten nested JSON structure for comparison
  defp flatten_json(json, prefix \\ "") do
    case json do
      map when is_map(map) ->
        Enum.reduce(map, %{}, fn {key, value}, acc ->
          new_prefix = if prefix == "", do: key, else: "#{prefix}.#{key}"
          Map.merge(acc, flatten_json(value, new_prefix))
        end)

      list when is_list(list) ->
        list
        |> Enum.with_index()
        |> Enum.reduce(%{}, fn {value, index}, acc ->
          new_prefix = "#{prefix}[#{index}]"
          Map.merge(acc, flatten_json(value, new_prefix))
        end)

      value ->
        %{prefix => value}
    end
  end

  defp format_size(bytes) when bytes < 1024, do: "#{bytes} B"
  defp format_size(bytes) when bytes < 1024 * 1024, do: "#{Float.round(bytes / 1024, 2)} KB"

  defp format_size(bytes) when bytes < 1024 * 1024 * 1024,
    do: "#{Float.round(bytes / (1024 * 1024), 2)} MB"

  defp format_size(bytes), do: "#{Float.round(bytes / (1024 * 1024 * 1024), 2)} GB"

  defp format_size_change(bytes) when bytes > 0, do: "+#{format_size(bytes)}"
  defp format_size_change(bytes) when bytes < 0, do: "-#{format_size(abs(bytes))}"
  defp format_size_change(0), do: "no change"
end
