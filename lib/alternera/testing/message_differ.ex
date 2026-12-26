defmodule Alternera.Testing.MessageDiffer do
  @moduledoc """
  Compares the headers and the bodies of two recorded messages, requests or
  answers alike, part by part. `RequestDiffer` and `FlowDiff` build on it.

  Both functions return `{differences, gaps}` (`Testing.Difference`). The
  rules are the merged ignore rules (`IgnoreRuleMatcher.merge_ignore_rules/2`)
  and mark each difference they cover as ignored. A value redaction
  replaced on either side is a gap: two redacted values may have been
  different. That holds for equal markers too. A gap the rules would have
  covered is left out.

  ## Bodies

  JSON is compared by structure, so the order of keys does not matter, and
  each differing field is a difference of its own. The items of two arrays
  are lined up by `List.myers_difference/2`, so one inserted item is one
  added item and does not shift the rest; items that changed between two
  equal ones are compared field by field. Fields the rules ignore take no
  part in the lining up, so a generated id in each item does not make them
  all differ. Arrays with more than 1,000 items between their common start and
  end are lined up by position. An ignored field is matched by its whole path
  (`IgnoreRuleMatcher.whole_path_ignored?/2`).

  Any other body is one difference for the whole body, with
  `ResponseDiffer`'s line diff in `diff`. Two bodies of different kinds
  (`ResponseComparability.body_kind/1`) get no line diff. When such a body
  holds a redacted value it is a gap, and a difference as well when lines
  apart from the redacted ones changed.
  """

  alias Alternera.DataRedactor
  alias Alternera.Testing.Difference
  alias Alternera.Testing.IgnoreRuleMatcher
  alias Alternera.Testing.ResponseComparability, as: Comparability
  alias Alternera.Testing.ResponseDiffer

  require Logger

  @max_aligned_items 1_000
  @binary "application/octet-stream"

  @typedoc "A body as read, with its content type."
  @type body :: %{
          read: {:ok, binary()} | {:error, term()},
          content_type: String.t() | nil,
          json: {:ok, term()} | :error
        }

  @type outcome :: {[Difference.t()], [Difference.gap()]}

  # -- Headers -----------------------------------------------------------------

  @doc """
  Compares two header maps by lower-case name. `skip?` takes a lower-case
  name and says whether to leave the header out.
  """
  @spec headers(map() | nil, map() | nil, map(), (String.t() -> boolean())) :: outcome()
  def headers(old, new, rules, skip?) do
    old = by_lower_name(old)
    new = by_lower_name(new)

    (Map.keys(old) ++ Map.keys(new))
    |> Enum.uniq()
    |> Enum.reject(skip?)
    |> Enum.sort()
    |> Enum.map(&header(&1, Map.get(old, &1), Map.get(new, &1), rules))
    |> split()
  end

  defp header(name, old, new, rules) do
    cond do
      is_nil(old) -> header_difference(name, :added, old, new, rules)
      is_nil(new) -> header_difference(name, :removed, old, new, rules)
      marked?(old) or marked?(new) -> header_gap(name, rules)
      old == new -> nil
      true -> header_difference(name, :changed, old, new, rules)
    end
  end

  defp header_difference(name, change, old, new, rules) do
    Difference.new(:header, name, change,
      old: old,
      new: new,
      ignored?: header_ignored?(name, change, rules)
    )
  end

  defp header_gap(name, rules) do
    if not header_ignored?(name, :changed, rules),
      do: Difference.gap(:header, name, :redacted)
  end

  defp header_ignored?(name, change, rules) do
    IgnoreRuleMatcher.headers_diff_ignored?(rules, %{
      headers_diff: %{name => %{change: to_string(change)}}
    })
  end

  @doc "The headers by lower-case name, a repeated one joined with `\", \"`."
  @spec by_lower_name(map() | nil) :: %{String.t() => String.t()}
  def by_lower_name(headers) do
    Map.new(headers || %{}, fn {name, value} ->
      {String.downcase(to_string(name)), header_value(value)}
    end)
  end

  defp header_value(values) when is_list(values), do: Enum.map_join(values, ", ", &header_value/1)
  defp header_value(value), do: value |> to_string() |> String.trim()

  # -- Bodies ------------------------------------------------------------------

  @doc """
  A body ready to compare: `read` is what `RecordedBody.read/2` gave, and
  the JSON is decoded here, once, when the content type is JSON or unknown.
  A whole number written with a fraction (`10.0`) is decoded as `10`: it is
  the same JSON number, and platforms differ in how they write it.
  """
  @spec prepare_body({:ok, binary()} | {:error, term()}, String.t() | nil) :: body()
  def prepare_body(read, content_type),
    do: %{read: read, content_type: content_type, json: decode(read, content_type)}

  defp decode({:ok, body}, content_type) when body != "" do
    kind = Comparability.body_kind(content_type)

    with true <- kind in [:json, :unknown],
         {:error, error} <- Jason.decode(body) do
      if kind == :json do
        Logger.warning(
          "[MessageDiffer] A recorded JSON body does not decode; compared as text: " <>
            Exception.message(error)
        )
      end

      :error
    else
      {:ok, json} -> {:ok, plain_numbers(json)}
      false -> :error
    end
  end

  defp decode(_read, _content_type), do: :error

  # Above 2^53 a float no longer holds every whole number.
  defp plain_numbers(float) when is_float(float) and abs(float) < 9_007_199_254_740_992 do
    whole = trunc(float)
    if whole == float, do: whole, else: float
  end

  defp plain_numbers(map) when is_map(map),
    do: Map.new(map, fn {key, value} -> {key, plain_numbers(value)} end)

  defp plain_numbers(list) when is_list(list), do: Enum.map(list, &plain_numbers/1)
  defp plain_numbers(value), do: value

  @doc "Compares two bodies from `prepare_body/2`."
  @spec body(body(), body(), map()) :: outcome()
  def body(%{read: {:ok, same}}, %{read: {:ok, same}} = new, rules) do
    if marked?(same), do: marked_body(new, rules), else: {[], []}
  end

  def body(%{read: {:ok, ""}}, %{read: {:ok, _}}, rules), do: whole_body(:added, nil, rules)
  def body(%{read: {:ok, _}}, %{read: {:ok, ""}}, rules), do: whole_body(:removed, nil, rules)

  def body(%{json: {:ok, old}}, %{json: {:ok, new}}, rules),
    do: old |> json(new, "$", rules) |> split()

  def body(%{read: {:ok, old_body}} = old, %{read: {:ok, new_body}} = new, rules) do
    marked? = marked?(old_body) or marked?(new_body)

    {differences, []} =
      if Comparability.bodies_comparable?(old.content_type, new.content_type),
        do: text(old, new, rules, marked?),
        else: whole_body(:changed, nil, rules)

    if marked?,
      do: {differences, elem(body_gap(:redacted, rules), 1)},
      else: {differences, []}
  end

  def body(%{read: {:error, reason}}, _new, rules), do: body_gap(reason, rules)
  def body(_old, %{read: {:error, reason}}, rules), do: body_gap(reason, rules)

  # Equal bodies that hold a redaction marker: the marked fields are gaps,
  # the rest is equal.
  defp marked_body(%{json: {:ok, json}}, rules), do: json |> marked_paths("$", rules) |> split()
  defp marked_body(_not_json, rules), do: body_gap(:redacted, rules)

  defp body_gap(reason, rules) do
    if all_ignored?(rules), do: {[], []}, else: {[], [Difference.gap(:body, nil, reason)]}
  end

  defp whole_body(change, diff, rules, ignored? \\ false) do
    {[Difference.new(:body, nil, change, diff: diff, ignored?: ignored? or all_ignored?(rules))],
     []}
  end

  defp all_ignored?(rules), do: get_in(rules, ["body", "ignore_all"]) == true

  # `ResponseDiffer` reads a record's response side, so the two bodies are
  # handed to it as one. Its verdict on a binary body has no changed line,
  # which the ignore rules would take for no change.
  defp text(old, new, rules, marked?) do
    type = text_type(old, new)
    result = ResponseDiffer.generate_diff(as_response(old, type), as_response(new, type))

    cond do
      type == @binary ->
        if marked?, do: {[], []}, else: whole_body(:changed, result.response_diff, rules)

      marked? ->
        beside_markers(result, old, new, rules)

      true ->
        text_difference(result, result.response_diff, rules)
    end
  end

  defp text_difference(judged, diff, rules),
    do: whole_body(:changed, diff, rules, IgnoreRuleMatcher.body_diff_ignored?(rules, judged))

  # One type for the two sides, so that `ResponseDiffer` diffs them.
  defp text_type(%{read: {:ok, old_body}} = old, %{read: {:ok, new_body}} = new) do
    kinds = [Comparability.body_kind(old.content_type), Comparability.body_kind(new.content_type)]

    cond do
      not String.valid?(old_body) or not String.valid?(new_body) -> @binary
      :xml in kinds -> "text/xml"
      true -> "text/plain"
    end
  end

  defp as_response(%{read: {:ok, body}}, type) do
    %{
      status_code: nil,
      response_headers: %{},
      response_text_body: body,
      response_content_type: type
    }
  end

  # What is known to differ in two texts of which one holds a redacted
  # value. A run of changed lines with a marker in it may differ in nothing
  # but that value, so it is read as unchanged; any other run did change. A
  # body too long for a line diff says nothing here.
  defp beside_markers(result, old, new, rules) do
    lines =
      result.response_diff
      |> String.split("\n")
      |> Enum.chunk_by(&changed_line?/1)
      |> Enum.flat_map(fn run ->
        if changed_line?(hd(run)) and Enum.any?(run, &marked?/1),
          do: Enum.map(run, &("  " <> binary_part(&1, 2, byte_size(&1) - 2))),
          else: run
      end)

    added = Enum.count(lines, &String.starts_with?(&1, "+ "))
    removed = Enum.count(lines, &String.starts_with?(&1, "- "))

    if added + removed == 0 or too_long?(old) or too_long?(new) do
      {[], []}
    else
      summary =
        Map.merge(result.diff_summary, %{
          fields_added: added,
          fields_removed: removed,
          total_changes: added + removed
        })

      judged = %{result | response_diff: Enum.join(lines, "\n"), diff_summary: summary}
      text_difference(judged, result.response_diff, rules)
    end
  end

  defp changed_line?(line), do: String.starts_with?(line, ["+ ", "- "])

  defp too_long?(%{read: {:ok, body}}),
    do: length(String.split(body, "\n")) > ResponseDiffer.max_diff_lines()

  # -- JSON --------------------------------------------------------------------

  # A list of differences and gaps, nils among them.
  defp json(old, new, path, rules) do
    cond do
      old == new -> marked_paths(new, path, rules)
      is_map(old) and is_map(new) -> objects(old, new, path, rules)
      is_list(old) and is_list(new) -> arrays(old, new, path, rules)
      marked?(old) or marked?(new) -> [value_gap(path, rules)]
      true -> [value_difference(path, old, new, rules)]
    end
  end

  defp objects(old, new, path, rules) do
    (Map.keys(old) ++ Map.keys(new))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.flat_map(fn key ->
      child = path <> "." <> key

      case {old, new} do
        {%{^key => old_value}, %{^key => new_value}} -> json(old_value, new_value, child, rules)
        {%{^key => old_value}, _} -> [field(child, :removed, [old: old_value], rules)]
        {_, %{^key => new_value}} -> [field(child, :added, [new: new_value], rules)]
      end
    end)
  end

  defp field(path, change, values, rules) do
    ignored? = blanket?(rules, "ignore_structural_changes") or path_ignored?(path, rules)
    Difference.new(:body, path, change, [ignored?: ignored?] ++ values)
  end

  defp arrays(old, new, path, rules) do
    old
    |> aligned(new, path, rules)
    |> Enum.flat_map_reduce({0, 0}, fn {olds, news}, {old_at, new_at} ->
      found = pair_items(olds, news, old_at, new_at, path, rules)
      {found, {old_at + length(olds), new_at + length(news)}}
    end)
    |> elem(0)
  end

  # The two arrays in runs, `{old items, new items}`: the items of a run are
  # paired by position. Myers takes time in proportion to the lengths times
  # the changes, so the equal start and end are taken off first and what is
  # left is only aligned while it is short.
  defp aligned(old, new, path, rules) do
    old_keys = without_ignored(old, path, rules)
    new_keys = without_ignored(new, path, rules)

    start = common_start(old_keys, new_keys, 0)
    old_middle = Enum.drop(old_keys, start)
    new_middle = Enum.drop(new_keys, start)
    ending = common_start(Enum.reverse(old_middle), Enum.reverse(new_middle), 0)
    old_middle = Enum.drop(old_middle, -ending)
    new_middle = Enum.drop(new_middle, -ending)

    middle =
      if length(old_middle) > @max_aligned_items or length(new_middle) > @max_aligned_items,
        do: [{length(old_middle), length(new_middle)}],
        else: old_middle |> List.myers_difference(new_middle) |> run_lengths()

    take_runs([{start, start}] ++ middle ++ [{ending, ending}], old, new)
  end

  defp common_start([same | old], [same | new], count), do: common_start(old, new, count + 1)
  defp common_start(_old, _new, count), do: count

  defp run_lengths(edits) do
    edits
    |> Enum.chunk_by(fn {edit, _items} -> edit == :eq end)
    |> Enum.map(fn
      [{:eq, items}] -> {length(items), length(items)}
      changed -> {count(changed, :del), count(changed, :ins)}
    end)
  end

  defp count(edits, kind),
    do: Enum.sum(for {edit, items} <- edits, edit == kind, do: length(items))

  defp take_runs([], [], []), do: []

  defp take_runs([{old_count, new_count} | runs], old, new) do
    {olds, old} = Enum.split(old, old_count)
    {news, new} = Enum.split(new, new_count)
    [{olds, news} | take_runs(runs, old, new)]
  end

  # The items with the fields the rules ignore taken out, to line them up
  # by. A path is judged once, however many items have it.
  defp without_ignored(items, path, rules) do
    if get_in(rules, ["body", "ignored_field_patterns"]) in [nil, []] do
      items
    else
      item_path = path <> "[]"

      ignored =
        items
        |> field_paths(item_path, MapSet.new())
        |> Enum.filter(&path_ignored?(&1, rules))
        |> MapSet.new()

      Enum.map(items, &drop_fields(&1, item_path, ignored))
    end
  end

  defp field_paths(items, item_path, acc),
    do: Enum.reduce(items, acc, &value_paths(&1, item_path, &2))

  defp value_paths(map, path, acc) when is_map(map) do
    Enum.reduce(map, acc, fn {key, value}, acc ->
      child = path <> "." <> key
      value_paths(value, child, MapSet.put(acc, child))
    end)
  end

  defp value_paths(list, path, acc) when is_list(list), do: field_paths(list, path <> "[]", acc)
  defp value_paths(_scalar, _path, acc), do: acc

  defp drop_fields(map, path, ignored) when is_map(map) do
    for {key, value} <- map,
        child = path <> "." <> key,
        not MapSet.member?(ignored, child),
        into: %{},
        do: {key, drop_fields(value, child, ignored)}
  end

  defp drop_fields(list, path, ignored) when is_list(list),
    do: Enum.map(list, &drop_fields(&1, path <> "[]", ignored))

  defp drop_fields(scalar, _path, _ignored), do: scalar

  defp pair_items([old | olds], [new | news], old_at, new_at, path, rules),
    do:
      json(old, new, "#{path}[#{old_at}]", rules) ++
        pair_items(olds, news, old_at + 1, new_at + 1, path, rules)

  defp pair_items([], [], _old_at, _new_at, _path, _rules), do: []

  defp pair_items([old | olds], [], old_at, new_at, path, rules),
    do: [
      item("#{path}[#{old_at}]", :removed, [old: old], rules)
      | pair_items(olds, [], old_at + 1, new_at, path, rules)
    ]

  defp pair_items([], [new | news], old_at, new_at, path, rules),
    do: [
      item("#{path}[#{new_at}]", :added, [new: new], rules)
      | pair_items([], news, old_at, new_at + 1, path, rules)
    ]

  # An item more or less is the array's length, which has a rule of its own;
  # the rule for added and removed fields does not cover it.
  defp item(path, change, values, rules) do
    ignored? = blanket?(rules, "ignore_array_length_changes") or path_ignored?(path, rules)
    Difference.new(:body, path, change, [ignored?: ignored?] ++ values)
  end

  defp value_difference(path, old, new, rules) do
    Difference.new(:body, path, :changed,
      old: old,
      new: new,
      ignored?: value_ignored?(path, rules)
    )
  end

  defp value_ignored?(path, rules),
    do: blanket?(rules, "ignore_value_changes") or path_ignored?(path, rules)

  defp blanket?(rules, name), do: all_ignored?(rules) or get_in(rules, ["body", name]) == true

  defp path_ignored?(path, rules), do: IgnoreRuleMatcher.whole_path_ignored?(path, rules)

  defp value_gap(path, rules) do
    if not value_ignored?(path, rules),
      do: Difference.gap(:body, path, :redacted)
  end

  # The redacted values inside a value both sides have.
  defp marked_paths(map, path, rules) when is_map(map),
    do: Enum.flat_map(map, fn {key, value} -> marked_paths(value, path <> "." <> key, rules) end)

  defp marked_paths(list, path, rules) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.flat_map(fn {value, at} -> marked_paths(value, "#{path}[#{at}]", rules) end)
  end

  defp marked_paths(value, path, rules),
    do: if(marked?(value), do: [value_gap(path, rules)], else: [])

  # -- Shared ------------------------------------------------------------------

  @doc "Whether `value` is text that holds the redaction marker."
  @spec marked?(term()) :: boolean()
  def marked?(value) when is_binary(value),
    do: String.contains?(value, DataRedactor.redacted_value())

  def marked?(_value), do: false

  @doc "Sorts a list of differences, gaps and nils into `{differences, gaps}`."
  @spec split([Difference.t() | Difference.gap() | nil]) :: outcome()
  def split(found),
    do: found |> Enum.reject(&is_nil/1) |> Enum.split_with(&is_struct(&1, Difference))
end
