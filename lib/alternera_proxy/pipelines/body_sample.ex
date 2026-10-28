defmodule AlterneraProxy.Pipelines.BodySample do
  @moduledoc """
  A sample of a large response body for the pipeline editor's preview.

  A JSON object or array is first the same document with every array, at
  every depth, cut to its first `max_items` items; objects keep all their
  keys, in their order. When that is still over `max_bytes` (a body of
  few, large items, or one with no array to cut), the document is cut
  further to fit: it keeps its start, in order, and drops what follows
  the point where the budget runs out (the rest of an array, the
  remaining keys of an object, the tail of a string), so the sample is
  still valid JSON and a step that decodes it still can. A body that is
  not a JSON object or array is never sampled: cutting XML, CSV or a form
  short would hand the steps a malformed body they do not get live.

  The editor previews a response body over `threshold_bytes/0` (64 KB,
  the size a body stays inline under) on it while sampling is on
  (`Pipelines.Preview`'s `:sample` option, the editor's sampling control,
  which is shown only for such a body, starts at `default_max_items/0`
  items and `default_max_bytes/0` and lasts the editor session), so a
  change costs what the steps cost on a few items rather than on the
  whole body; a run on the full body is one click away. The step editors
  (a Script step's starter, the JSON field suggestions) take the same
  sample. What depends on the whole body (counts, totals, positions past
  the cut, a Validate step's item counts) differs from live traffic on a
  sample, which the preview says.

  A body of `threshold_bytes/0` or less, or one with nothing to cut, is
  not sampled (`:as_is`).
  """

  @threshold_bytes 65_536
  @default_max_items 10
  @default_max_bytes 524_288

  @type opts :: %{max_items: pos_integer(), max_bytes: pos_integer()}

  @typedoc "What a sample cut: arrays to their first items, the size to `max_bytes`, or both."
  @type cut :: %{items?: boolean(), capped?: boolean()}

  @doc "Over this many bytes a response body is previewed on a sample."
  @spec threshold_bytes() :: pos_integer()
  def threshold_bytes, do: @threshold_bytes

  @doc "How many items of each array a sample keeps, until changed."
  @spec default_max_items() :: pos_integer()
  def default_max_items, do: @default_max_items

  @doc "The size a sample is cut to when cutting the arrays leaves it larger, until changed."
  @spec default_max_bytes() :: pos_integer()
  def default_max_bytes, do: @default_max_bytes

  @doc """
  The sample of `body`: `{:sampled, sample, cut}` when it is over
  `threshold_bytes/0` and the arrays or the size cut something, `:as_is`
  otherwise.
  """
  @spec sample(binary(), opts()) :: {:sampled, binary(), cut()} | :as_is
  def sample(body, %{max_items: max_items, max_bytes: max_bytes})
      when is_binary(body) and byte_size(body) > @threshold_bytes and is_integer(max_items) and
             max_items > 0 and is_integer(max_bytes) and max_bytes > 0 do
    case Jason.decode(body, objects: :ordered_objects) do
      {:ok, json} when is_list(json) or is_struct(json, Jason.OrderedObject) ->
        json_sample(body, json, max_items, max_bytes)

      _not_a_document ->
        :as_is
    end
  end

  def sample(_body, _opts), do: :as_is

  defp json_sample(body, json, max_items, max_bytes) do
    {json, items?} = cut(json, max_items)
    encoded = if items?, do: Jason.encode!(json), else: body

    if byte_size(encoded) > max_bytes do
      {json, _size} = fit(json, byte_size(encoded), max_bytes)
      {:sampled, Jason.encode!(json), %{items?: items?, capped?: true}}
    else
      if items?, do: {:sampled, encoded, %{items?: true, capped?: false}}, else: :as_is
    end
  end

  @doc """
  What a sample kept, as a phrase for the preview: "the first 10 items of
  each array", with ", cut to its first 512 KB" when the size cut it
  further, or "its first 512 KB" alone.
  """
  @spec describe(%{
          :max_items => pos_integer(),
          :max_bytes => pos_integer(),
          :items? => boolean(),
          :capped? => boolean(),
          optional(atom()) => term()
        }) :: String.t()
  def describe(%{items?: true, capped?: false, max_items: n}),
    do: "the first #{n} items of each array"

  def describe(%{items?: true, capped?: true, max_items: n, max_bytes: b}),
    do: "the first #{n} items of each array, cut to its first #{size_text(b)}"

  def describe(%{capped?: true, max_bytes: b}), do: "its first #{size_text(b)}"

  defp size_text(bytes) when rem(bytes, 1024) == 0, do: "#{div(bytes, 1024)} KB"
  defp size_text(bytes), do: "#{bytes} bytes"

  # `{value, cut?}`: the value with its arrays cut, and whether any was.
  defp cut(%Jason.OrderedObject{values: pairs} = object, max) do
    {pairs, cut?} =
      Enum.map_reduce(pairs, false, fn {key, value}, cut? ->
        {value, inner?} = cut(value, max)
        {{key, value}, cut? or inner?}
      end)

    {%{object | values: pairs}, cut?}
  end

  defp cut(list, max) when is_list(list) do
    {kept, rest} = Enum.split(list, max)

    {kept, cut?} =
      Enum.map_reduce(kept, rest != [], fn value, cut? ->
        {value, inner?} = cut(value, max)
        {value, cut? or inner?}
      end)

    {kept, cut?}
  end

  defp cut(value, _max), do: {value, false}

  # `{value, size}`: `value`, which encodes to `size` bytes, cut to encode
  # to at most `budget`: whole children in order while they fit, then the
  # first one that does not cut to what is left, then nothing. `nil` when
  # not even an empty container or a scalar fits. Each level encodes only
  # the children up to the one that overflows, and descends into that one
  # alone.
  defp fit(value, size, budget) when size <= budget, do: {value, size}

  defp fit(%Jason.OrderedObject{values: pairs} = object, _size, budget) when budget >= 2 do
    {pairs, size} = fit_children(pairs, budget - 2, &pair_parts/1)
    {%{object | values: pairs}, size + 2}
  end

  defp fit(list, _size, budget) when is_list(list) and budget >= 2 do
    {items, size} = fit_children(list, budget - 2, &{"", &1})
    {items, size + 2}
  end

  defp fit(string, _size, budget) when is_binary(string) and budget >= 2,
    do: fit_string(string, budget, byte_size(string))

  defp fit(_value, _size, _budget), do: {nil, 0}

  # A child as `{prefix, value}`: an object pair's encoded key and colon,
  # nothing for an array item.
  defp pair_parts({key, value}), do: {Jason.encode!(key) <> ":", {key, value}}

  defp fit_children(children, budget, parts) do
    children
    |> Enum.reduce_while({[], 0}, fn child, {kept, used} ->
      comma = if kept == [], do: 0, else: 1
      {prefix, child} = parts.(child)
      value = child_value(child)
      value_size = value |> Jason.encode!() |> byte_size()
      left = budget - used - comma - byte_size(prefix)

      cond do
        value_size <= left ->
          {:cont, {[child | kept], used + comma + byte_size(prefix) + value_size}}

        left > 0 ->
          case fit(value, value_size, left) do
            {nil, _size} ->
              {:halt, {kept, used}}

            {cut, cut_size} ->
              {:halt,
               {[put_child_value(child, cut) | kept], used + comma + byte_size(prefix) + cut_size}}
          end

        true ->
          {:halt, {kept, used}}
      end
    end)
    |> then(fn {kept, used} -> {Enum.reverse(kept), used} end)
  end

  defp child_value({_key, value}), do: value
  defp child_value(value), do: value

  defp put_child_value({key, _value}, value), do: {key, value}
  defp put_child_value(_child, value), do: value

  # The longest prefix of `string`, on a character boundary, whose JSON
  # encoding (escapes and quotes included) is at most `budget` bytes.
  defp fit_string(string, budget, take) do
    prefix = utf8_prefix(string, max(take, 0))
    size = prefix |> Jason.encode!() |> byte_size()

    cond do
      size <= budget -> {prefix, size}
      take <= 0 -> {nil, 0}
      true -> fit_string(string, budget, take - max(size - budget, 1))
    end
  end

  # The first `n` bytes of `binary`, less a character cut in two (up to
  # three bytes); a binary that is not UTF-8 to begin with is kept as cut.
  defp utf8_prefix(binary, n) when byte_size(binary) <= n, do: binary

  defp utf8_prefix(binary, n) do
    prefix = binary_part(binary, 0, n)

    Enum.find_value(0..min(3, n), prefix, fn drop ->
      shorter = binary_part(prefix, 0, n - drop)
      String.valid?(shorter) && shorter
    end)
  end
end
