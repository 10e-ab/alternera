defmodule AlterneraProxy.Proxy.Streaming.ExchangeHeads do
  @moduledoc """
  Carries header writes a body-phase step made to the exchange's view of a
  head (`Pipelines.Runner.exchange/1`, `Plugin.Location`) onto the header
  list a codec forwards.

  The view holds a head's headers as a map; a codec holds them as a list
  with the sender's casing, order and repeated names. `changes/2` finds the
  headers a step wrote (a name whose value differs, or a new one) by
  comparing the map before and after the phase, without regard to the case
  of names; `apply/2` puts them on the list: the first header of that name
  takes the value and keeps its spelling, any further one goes (a write
  replaces the header, as `Location.write/3` does), and a new one is
  appended under the name the step gave it.
  """

  alias AlterneraProxy.HeaderUtils
  alias AlterneraProxy.Proxy.Streaming.HeaderFold

  @typedoc "Headers a step wrote: `[{name, value}]`."
  @type changes :: [{String.t(), String.t()}]

  @doc "The headers written between `before` and `after` (header maps or nil)."
  @spec changes(map() | nil, map() | nil) :: changes()
  def changes(before, after_phase) do
    before = index(before)

    for {name, value} <- after_phase || %{},
        text = value_text(name, value),
        Map.get(before, HeaderUtils.downcase(to_string(name))) != text,
        do: {to_string(name), text}
  end

  @doc """
  `headers` with `changes` applied; see the module doc. With
  `lowercase_names: true` (HTTP/2, whose field names are lower case,
  RFC 9113 §8.2.1) a header the step adds is named in lower case.
  """
  @spec apply([{String.t(), String.t()}], changes(), keyword()) :: [{String.t(), String.t()}]
  def apply(headers, changes, opts \\ [])
  def apply(headers, [], _opts), do: headers

  def apply(headers, changes, opts) do
    lowercase? = Keyword.get(opts, :lowercase_names, false)

    Enum.reduce(changes, headers, fn {name, value}, acc ->
      wanted = HeaderUtils.downcase(name)

      {kept, found?} =
        Enum.flat_map_reduce(acc, false, fn {key, _old} = header, found? ->
          cond do
            not HeaderUtils.lower?(to_string(key), wanted) -> {[header], found?}
            found? -> {[], true}
            true -> {[{key, value}], true}
          end
        end)

      cond do
        found? -> kept
        lowercase? -> kept ++ [{wanted, value}]
        true -> kept ++ [{name, value}]
      end
    end)
  end

  defp index(nil), do: %{}

  defp index(headers) do
    Enum.reduce(headers, %{}, fn {name, value}, acc ->
      lower = HeaderUtils.downcase(to_string(name))
      Map.put_new(acc, lower, value_text(lower, value))
    end)
  end

  defp value_text(_name, value) when is_binary(value), do: value

  defp value_text(name, values) when is_list(values),
    do: Enum.map_join(values, HeaderFold.separator(name), &to_string/1)

  defp value_text(_name, value), do: to_string(value)
end
