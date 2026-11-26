defmodule AlterneraProxy.Pipelines.ApiDefinitions.PathInference do
  @moduledoc """
  Path templates inferred from recorded request paths, for a definition
  inferred from traffic (`Infer`) and for grouping the requests the drift
  report's traffic check finds no operation for (`TrafficDrift`).

  Two rules make a segment a parameter:

    * **its value looks like an identifier**: a number, a UUID, a hex
      string of 16 or more characters, or a token of 20 or more letters,
      digits, `-` or `_` holding at least one digit;
    * **many values at one place**: among the paths that agree on every
      segment before it, the last of which is a literal (the collection,
      `users`), `distinct_values/0` or more different literals at the same
      place (a slug, a name: `/users/alice`, `/users/bob`, ...). A literal
      that some path follows with a parameter is a collection itself
      (`/api/orders/12`), not a value, so it is neither counted nor
      replaced; and a place with no literal before it (the first, or one
      after a parameter), or right after a namespace segment (`api`,
      `rest`, or a version such as `v1` or `v2.1`), stays as it is. Ten
      resources side by side (`/orders`, `/users`, ..., or the same under
      `/api/v1`) therefore stay ten literals, collections or not. The
      price: values right after a namespace (`/api/acme/orders`, a tenant
      slug with no digit) are never one, and each stays its own literal.

  A parameter is named after the literal segment before it, singular, in
  camel case, with `Id` after it (`/orders/123` gives `/orders/{orderId}`,
  `/line-items/7` gives `/line-items/{lineItemId}`); one with no literal
  before it is `{id}`. A name taken twice in one template gets a number
  (`{id2}`). Empty segments are dropped, so a trailing `/` reads as none.
  """

  @distinct_values 10

  @uuid ~r/\A[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\z/
  @number ~r/\A\d+\z/
  @hex ~r/\A[0-9a-fA-F]{16,}\z/
  @token ~r/\A(?=.*\d)[A-Za-z0-9_-]{20,}\z/
  # A segment that groups resources rather than naming a collection of
  # values: what follows it is a resource name, never a slug.
  @namespace ~r/\A(?:api|rest|v\d+(?:\.\d+)*)\z/i

  @doc """
  Whether `segment` groups resources rather than naming one: `api`,
  `rest` or a version (`v1`, `v2.1`), in any case.
  """
  @spec namespace?(String.t()) :: boolean()
  def namespace?(segment), do: Regex.match?(@namespace, segment)

  @doc "How many different literals at one place make it a parameter."
  @spec distinct_values() :: pos_integer()
  def distinct_values, do: @distinct_values

  @doc """
  The template of each of `paths`: `%{path => template}`.
  """
  @spec templates([String.t()]) :: %{String.t() => String.t()}
  def templates(paths) do
    paths = Enum.uniq(paths)
    split = Map.new(paths, fn path -> {path, Enum.map(segments(path), &classify/1)} end)
    by_place = split |> Map.values() |> Enum.uniq() |> widen(0)

    Map.new(split, fn {path, marked} -> {path, render(Map.fetch!(by_place, marked))} end)
  end

  @doc "Whether `segment` looks like an identifier (the first rule)."
  @spec identifier?(String.t()) :: boolean()
  def identifier?(segment), do: classify(segment) == :param

  defp segments(path), do: path |> String.split("/") |> Enum.reject(&(&1 == ""))

  defp classify(segment) do
    if Regex.match?(@number, segment) or Regex.match?(@uuid, segment) or
         Regex.match?(@hex, segment) or Regex.match?(@token, segment) or
         String.contains?(segment, ["{", "}"]),
       do: :param,
       else: segment
  end

  # The second rule, place by place from the left: what is a parameter at
  # one place decides which paths agree on the prefix of the next. The
  # result maps each path's marked segments (after the first rule) to its
  # segments after both.
  defp widen(marked, place) do
    widened =
      marked
      |> Enum.group_by(&Enum.take(&1, place))
      |> Enum.flat_map(fn {prefix, group} ->
        values = if values_place?(prefix), do: values(group, place), else: MapSet.new()

        if MapSet.size(values) >= @distinct_values,
          do: Enum.map(group, &{&1, put_param(&1, place, values)}),
          else: Enum.map(group, &{&1, &1})
      end)

    longest = marked |> Enum.map(&length/1) |> Enum.max(fn -> 0 end)

    if place + 1 >= longest do
      Map.new(widened)
    else
      next = widened |> Enum.map(&elem(&1, 1)) |> Enum.uniq() |> widen(place + 1)
      Map.new(widened, fn {original, now} -> {original, Map.fetch!(next, now)} end)
    end
  end

  # Whether the place after `prefix` can hold values: a literal comes
  # right before it, and that literal is not a namespace (`/api/v1/…`).
  defp values_place?(prefix) do
    case List.last(prefix) do
      literal when is_binary(literal) -> not namespace?(literal)
      _none_or_param -> false
    end
  end

  # The literals at `place` that read as values: those no path of `group`
  # follows with a parameter (`orders` in `/orders/12` is a collection).
  defp values(group, place) do
    {literals, collections} =
      Enum.reduce(group, {MapSet.new(), MapSet.new()}, fn segments, {literals, collections} ->
        case Enum.drop(segments, place) do
          [literal, :param | _rest] when is_binary(literal) ->
            {MapSet.put(literals, literal), MapSet.put(collections, literal)}

          [literal | _rest] when is_binary(literal) ->
            {MapSet.put(literals, literal), collections}

          _other ->
            {literals, collections}
        end
      end)

    MapSet.difference(literals, collections)
  end

  defp put_param(segments, place, values) do
    if MapSet.member?(values, Enum.at(segments, place)),
      do: List.replace_at(segments, place, :param),
      else: segments
  end

  defp render([]), do: "/"

  defp render(segments) do
    {parts, _previous, _taken} =
      Enum.reduce(segments, {[], nil, MapSet.new()}, fn
        :param, {parts, previous, taken} ->
          name = unique(param_name(previous), taken)
          {["{#{name}}" | parts], nil, MapSet.put(taken, name)}

        literal, {parts, _previous, taken} ->
          {[literal | parts], literal, taken}
      end)

    "/" <> (parts |> Enum.reverse() |> Enum.join("/"))
  end

  defp unique(name, taken) do
    if MapSet.member?(taken, name) do
      2
      |> Stream.iterate(&(&1 + 1))
      |> Stream.map(&"#{name}#{&1}")
      |> Enum.find(&(not MapSet.member?(taken, &1)))
    else
      name
    end
  end

  defp param_name(nil), do: "id"

  defp param_name(literal) do
    words =
      literal
      |> String.split(~r/[^A-Za-z0-9]+/, trim: true)
      |> Enum.map(&String.downcase/1)

    case words do
      [] ->
        "id"

      words ->
        {init, [last]} = Enum.split(words, -1)
        [first | rest] = init ++ [singular(last)]
        name = String.slice(first <> Enum.map_join(rest, &String.capitalize/1), 0, 56) <> "Id"
        if Regex.match?(~r/\A[A-Za-z_]/, name), do: name, else: "id"
    end
  end

  defp singular(word) do
    cond do
      String.ends_with?(word, "ies") and byte_size(word) > 4 ->
        String.slice(word, 0..-4//1) <> "y"

      String.ends_with?(word, ~w(sses xes ches shes)) ->
        String.slice(word, 0..-3//1)

      String.ends_with?(word, "s") and not String.ends_with?(word, ~w(ss us is)) and
          byte_size(word) > 3 ->
        String.slice(word, 0..-2//1)

      true ->
        word
    end
  end
end
