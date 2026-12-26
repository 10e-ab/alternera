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
  equal ones are compared field by field. Arrays with more than 1,000 items
  between their common start and end are lined up by position.

  Any other body is one difference for the whole body, with
  `ResponseDiffer`'s line diff in `diff`. Two bodies of different kinds
  (`ResponseComparability.body_kind/1`) get no line diff.
  """

  alias Alternera.DataRedactor
  alias Alternera.Testing.Difference
  alias Alternera.Testing.IgnoreRuleMatcher
  alias Alternera.Testing.ResponseComparability, as: Comparability
  alias Alternera.Testing.ResponseDiffer

  require Logger

  @max_aligned_items 1_000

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
      {:ok, _json} = decoded -> decoded
      false -> :error
    end
  end

  defp decode(_read, _content_type), do: :error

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
    cond do
      marked?(old_body) or marked?(new_body) ->
        body_gap(:redacted, rules)

      not Comparability.bodies_comparable?(old.content_type, new.content_type) ->
        whole_body(:changed, nil, rules)

      true ->
        text(old, new, rules)
    end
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
  defp text(old, new, rules) do
    result = ResponseDiffer.generate_diff(as_response(old), as_response(new))
    binary? = result.diff_summary.content_type == "binary"
    ignored? = not binary? and IgnoreRuleMatcher.body_diff_ignored?(rules, result)
    whole_body(:changed, result.response_diff, rules, ignored?)
  end

  defp as_response(%{read: {:ok, body}} = side) do
    %{
      status_code: nil,
      response_headers: %{},
      response_text_body: body,
      response_content_type: text_type(side.content_type, body)
    }
  end

  defp text_type(content_type, body) do
    cond do
      Comparability.body_kind(content_type) in [:xml, :text] -> content_type
      String.valid?(body) -> "text/plain"
      true -> "application/octet-stream"
    end
  end

  # -- JSON --------------------------------------------------------------------

  # A list of differences and gaps, nils among them.
  defp json(old, new, path, rules) do
    cond do
      # `==`, not `===`: 1 and 1.0 are one JSON number.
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
    ignored? = IgnoreRuleMatcher.body_path_ignored?(path, rules)
    Difference.new(:body, path, change, [ignored?: ignored?] ++ values)
  end

  defp arrays(old, new, path, rules) do
    old
    |> aligned(new)
    |> Enum.chunk_by(fn {edit, _items} -> edit == :eq end)
    |> Enum.flat_map_reduce({0, 0}, fn
      [{:eq, _} | _] = run, {old_at, new_at} ->
        items = items(run, :eq)
        found = pair_items(items, items, old_at, new_at, path, rules)
        {found, {old_at + length(items), new_at + length(items)}}

      changed, {old_at, new_at} ->
        olds = items(changed, :del)
        news = items(changed, :ins)
        found = pair_items(olds, news, old_at, new_at, path, rules)
        {found, {old_at + length(olds), new_at + length(news)}}
    end)
    |> elem(0)
  end

  # Myers takes time in proportion to the lengths times the changes, so the
  # equal start is taken off first and what is left is only aligned while it
  # is short.
  defp aligned(old, new) do
    {start, old, new} = common_start(old, new, [])
    {ending, old, new} = common_start(Enum.reverse(old), Enum.reverse(new), [])
    {old, new} = {Enum.reverse(old), Enum.reverse(new)}

    middle =
      if length(old) > @max_aligned_items or length(new) > @max_aligned_items,
        do: [del: old, ins: new],
        else: List.myers_difference(old, new)

    [eq: Enum.reverse(start)] ++ middle ++ [eq: ending]
  end

  defp common_start([same | old], [same | new], acc), do: common_start(old, new, [same | acc])
  defp common_start(old, new, acc), do: {acc, old, new}

  defp items(edits, kind),
    do: Enum.flat_map(edits, fn {edit, l} -> if edit == kind, do: l, else: [] end)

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
    body_rules = Map.get(rules, "body", %{})
    by_path = %{"body" => Map.take(body_rules, ["ignore_all", "ignored_field_patterns"])}

    ignored? =
      body_rules["ignore_array_length_changes"] == true or
        IgnoreRuleMatcher.body_path_ignored?(path, by_path)

    Difference.new(:body, path, change, [ignored?: ignored?] ++ values)
  end

  defp value_difference(path, old, new, rules) do
    Difference.new(:body, path, :changed,
      old: old,
      new: new,
      ignored?: IgnoreRuleMatcher.body_value_path_ignored?(path, rules)
    )
  end

  defp value_gap(path, rules) do
    if not IgnoreRuleMatcher.body_value_path_ignored?(path, rules),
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
