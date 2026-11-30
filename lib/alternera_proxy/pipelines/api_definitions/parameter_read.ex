defmodule AlterneraProxy.Pipelines.ApiDefinitions.ParameterRead do
  @moduledoc """
  A parameter's value read from the text a request sent, by its schema and
  style, as an example holds it: what **From traffic** and **Save as
  example** (`ApiExamples.FromExchange`) write, so that `ExampleFit`
  checks a typed value and `ExampleRequest` writes it back as it was sent.

  It reads as a Validate API step does (`Plugins.ValidateApi.Check`,
  "Parameters"), from text already decoded: `integer`, `number` and
  `boolean` parse (text that does not stays text, so the fit says why),
  an `array` splits as its style does (a query or cookie in `form` with
  `explode` is one value per pair; otherwise on `,`, `|` for
  `pipeDelimited`, a space for `spaceDelimited`), each item by the items'
  schema, and an `object` is read into its properties, each by its
  property's schema: from pairs (`{:pairs, [{property, text}]}`, which
  the caller collects for `deepObject` and for an exploded `form` object,
  `spread?/1`), from alternating names and values (`r,1,g,2`, `form` or
  `simple` without explode), or from `r=1,g=2` (`simple` with explode). A
  parameter given by `content` is decoded when its media type is JSON. A
  schema with no type is read as an object when it describes properties,
  else kept as text; a parameter with no schema too.

  The text arrives decoded, so a `,` that was sent encoded inside an item
  splits it here, where the step would keep it. Pure.
  """

  alias AlterneraProxy.Pipelines.ApiDefinitions.Examples

  @doc """
  The value of `parameter` (as compiled, `ApiDefinitions.Compile`: `in`,
  `style`, `explode`, `schema` or `content`) from `raw`: the texts sent
  under its name, in order, or `{:pairs, pairs}` for an object spread over
  several names. A single text a scalar schema reads stays one value; more
  than one, a list of them.
  """
  @spec read(map(), [String.t()] | {:pairs, [{String.t(), String.t()}]}) :: term()
  def read(parameter, {:pairs, pairs}), do: object(parameter["schema"] || %{}, pairs)

  def read(%{"content" => media_type}, raw) when is_binary(media_type) do
    text = Enum.join(raw, ",")

    if Examples.json_media_type?(media_type) do
      case Jason.decode(text) do
        {:ok, value} -> value
        {:error, _not_json} -> text
      end
    else
      text
    end
  end

  def read(%{"schema" => %{} = schema} = parameter, raw) do
    case type(schema, schema) do
      "array" ->
        item_type = type(resolve(schema["items"] || %{}, schema), schema)
        Enum.map(split(raw, parameter), &scalar(item_type, &1))

      "object" ->
        read_object(schema, raw, parameter)

      nil ->
        if object?(schema), do: read_object(schema, raw, parameter), else: one(nil, raw)

      type ->
        one(type, raw)
    end
  end

  def read(_parameter, raw), do: one(nil, raw)

  @doc """
  Whether `parameter` is an object spread over several query or cookie
  names, read from `{:pairs, …}`: `deepObject` (`color[r]=1`), or an
  object in `form` with `explode` (`r=1&g=2`) whose schema names its
  properties (one that names none cannot be told from the other pairs).
  """
  @spec spread?(map()) :: boolean()
  def spread?(%{"schema" => %{} = schema} = parameter) do
    not Map.has_key?(parameter, "content") and
      (parameter["style"] == "deepObject" or
         (parameter["style"] == "form" and parameter["explode"] == true and object?(schema) and
            properties(schema) != []))
  end

  def spread?(_parameter), do: false

  @doc """
  The pairs of the spread object `parameter` among `pairs` (`{name,
  text}`, decoded): for `deepObject` each `name[property]`, else each
  pair named as one of the schema's properties. Each as `{name sent,
  property, text}`, so the caller knows which names it used.
  """
  @spec spread_pairs(map(), [{String.t(), String.t()}]) :: [
          {String.t(), String.t(), String.t()}
        ]
  def spread_pairs(%{"style" => "deepObject", "name" => name}, pairs) do
    for {key, text} <- pairs,
        property = deep_property(key, name),
        property != nil,
        do: {key, property, text}
  end

  def spread_pairs(%{"schema" => schema}, pairs) do
    names = MapSet.new(properties(schema))
    for {key, text} <- pairs, MapSet.member?(names, key), do: {key, key, text}
  end

  # `name[property]`'s property, or nil for another name or an empty one;
  # `name[a][b]` is the property `a[b]`, as the step reads it.
  defp deep_property(key, name) do
    prefix = name <> "["

    with true <- String.starts_with?(key, prefix) and String.ends_with?(key, "]"),
         inner when inner != "" <-
           binary_part(key, byte_size(prefix), byte_size(key) - byte_size(prefix) - 1) do
      case String.split(inner, "][", parts: 2) do
        [property] -> property
        [property, nested] -> property <> "[" <> nested <> "]"
      end
    else
      _other -> nil
    end
  end

  defp one(type, [text]), do: scalar(type, text)
  defp one(type, texts), do: Enum.map(texts, &scalar(type, &1))

  defp split(raw, %{"in" => place, "style" => "form", "explode" => true})
       when place in ["query", "cookie"],
       do: raw

  defp split(raw, parameter) do
    separator = separator(parameter["style"])
    raw |> Enum.join(separator) |> String.split(separator)
  end

  defp separator("spaceDelimited"), do: " "
  defp separator("pipeDelimited"), do: "|"
  defp separator(_form_or_simple), do: ","

  # An object sent under its own name: `form` or `simple` without explode
  # alternate names and values, `simple` with it writes `r=1,g=2`; an
  # empty value is the empty object. Text of another shape, or another
  # style, stays text (the fit says it is not an object).
  defp read_object(schema, raw, parameter) do
    text = Enum.join(raw, ",")
    parts = String.split(text, ",")

    cond do
      parameter["style"] not in ["form", "simple"] ->
        text

      parts == [""] ->
        %{}

      parameter["explode"] != true ->
        if rem(length(parts), 2) == 0,
          do: object(schema, for([key, value] <- Enum.chunk_every(parts, 2), do: {key, value})),
          else: text

      parameter["style"] == "simple" ->
        pairs = Enum.map(parts, &String.split(&1, "=", parts: 2))

        if Enum.all?(pairs, &match?([_key, _value], &1)),
          do: object(schema, for([key, value] <- pairs, do: {key, value})),
          else: text

      true ->
        text
    end
  end

  # The object `pairs` make, each property read by its schema: one sent
  # more than once is a list.
  defp object(schema, pairs) do
    pairs
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {property, texts} ->
      property_schema = property_schema(schema, property)

      value =
        case {type(property_schema, schema), texts} do
          {"array", texts} ->
            item_type = type(resolve(property_schema["items"] || %{}, schema), schema)
            Enum.map(texts, &scalar(item_type, &1))

          {type, texts} ->
            one(type, texts)
        end

      {property, value}
    end)
  end

  defp object?(schema) do
    case type(schema, schema) do
      "object" ->
        true

      nil ->
        object = resolve(schema, schema)
        Map.has_key?(object, "properties") or Map.has_key?(object, "additionalProperties")

      _other ->
        false
    end
  end

  defp properties(schema) do
    case resolve(schema, schema)["properties"] do
      %{} = properties -> properties |> Map.keys() |> Enum.sort()
      _none -> []
    end
  end

  defp property_schema(schema, property) do
    object = resolve(schema, schema)

    case object["properties"] do
      %{^property => %{} = property_schema} ->
        resolve(property_schema, schema)

      _other ->
        case object["additionalProperties"] do
          %{} = additional -> resolve(additional, schema)
          _none -> %{}
        end
    end
  end

  # The schema's type: its own, the first that is not "null" of a list, or
  # that of the `$defs` entry it refers to (`root` holds the `$defs`).
  defp type(%{"type" => type}, _root) when is_binary(type), do: type
  defp type(%{"type" => types}, _root) when is_list(types), do: Enum.find(types, &(&1 != "null"))

  defp type(%{"$ref" => "#/$defs/" <> _name} = schema, root) do
    case resolve(schema, root) do
      %{"$ref" => _unresolved} -> nil
      target -> type(Map.delete(target, "$ref"), root)
    end
  end

  defp type(_schema, _root), do: nil

  defp resolve(%{"$ref" => "#/$defs/" <> name} = schema, root) do
    case get_in(root, ["$defs", unescape(name)]) do
      %{} = target -> target
      _missing -> schema
    end
  end

  defp resolve(schema, _root), do: schema

  defp unescape(segment), do: segment |> String.replace("~1", "/") |> String.replace("~0", "~")

  defp scalar("integer", text) do
    case Integer.parse(text) do
      {integer, ""} -> integer
      _other -> text
    end
  end

  defp scalar("number", text) do
    case {Integer.parse(text), Float.parse(text)} do
      {{integer, ""}, _float} -> integer
      {_integer, {float, ""}} -> float
      _other -> text
    end
  end

  defp scalar("boolean", "true"), do: true
  defp scalar("boolean", "false"), do: false
  defp scalar(_type, text), do: text
end
