defmodule ReactiveProxy.Pipelines.BodySample do
  @moduledoc """
  A sample of a large JSON body for the pipeline editor's preview: the
  same document with every array, at every depth, cut to its first
  `max_items` items. Objects keep all their keys, in their order.

  The editor previews a response body over `threshold_bytes/0` (64 KB,
  the size a body stays inline under) on it while sampling is on
  (`Pipelines.Preview`'s `:sample` option, the editor's sampling control,
  which is shown only for such a body, starts at `default_max_items/0`
  and lasts the editor session), so a change costs what the steps cost on
  a few items rather than on the whole body; a run on the full body is
  one click away. What depends on the whole body (counts, totals,
  positions past the cut, a Validate step's item counts) differs from
  live traffic on a sample, which the preview says.

  A body of `threshold_bytes/0` or less, one that is not a JSON object or
  array, or one with no array longer than the cut, is not sampled
  (`:as_is`).
  """

  @threshold_bytes 65_536
  @default_max_items 10

  @doc "Over this many bytes a JSON response body is previewed on a sample."
  @spec threshold_bytes() :: pos_integer()
  def threshold_bytes, do: @threshold_bytes

  @doc "How many items of each array a sample keeps, until changed."
  @spec default_max_items() :: pos_integer()
  def default_max_items, do: @default_max_items

  @doc """
  The sample of `body`: `{:sampled, json}` when it is a JSON object or
  array over `threshold_bytes/0` with an array longer than `max_items`,
  `:as_is` otherwise.
  """
  @spec sample(binary(), pos_integer()) :: {:sampled, binary()} | :as_is
  def sample(body, max_items)
      when is_binary(body) and byte_size(body) > @threshold_bytes and is_integer(max_items) and
             max_items > 0 do
    with {:ok, json} when is_list(json) or is_struct(json, Jason.OrderedObject) <-
           Jason.decode(body, objects: :ordered_objects),
         {cut, true} <- cut(json, max_items) do
      {:sampled, Jason.encode!(cut)}
    else
      _not_sampled -> :as_is
    end
  end

  def sample(_body, _max_items), do: :as_is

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
end
