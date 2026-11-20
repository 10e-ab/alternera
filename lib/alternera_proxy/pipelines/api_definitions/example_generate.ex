defmodule AlterneraProxy.Pipelines.ApiDefinitions.ExampleGenerate do
  @moduledoc """
  An example (a scenario, `ApiDefinitions.Examples`) made from an
  operation's schemas, for **Generate examples** and a new example's
  first text. It reads the operation compiled (`ApiDefinitions.Compile`),
  where every schema is self-contained, and the document for what a
  compiled operation drops (a parameter's own `example`).

  The scenario holds:

    * **Parameters**: every path parameter and each required query,
      header and cookie parameter, valued as Try falls back
      (`ExampleRequest`): the parameter's `example`, then a value from its
      schema (a cookie's from the document, which the compiled operation
      drops, and `"string"` when that schema refers elsewhere);
    * **Body**: the request body's first media type (JSON first, then
      one a value can be written under, then by name) with a value from
      its schema, when it has one and the media type is JSON, a form or
      `text/plain`;
    * **Responses**: one, the first success status (`2XX` after the
      numbered ones, `default` when no status succeeds), with its first
      media type as above, a value from its schema and each required
      header.

  A value from a schema (`value/1`) is the schema's own first: `const`,
  `examples[0]`, `example`, `default`, `enum[0]`. Otherwise it is made
  from the type and its bounds:

    * a string by its `format` (`date` `2026-01-31`, `date-time`,
      `email` `user@example.com`, `uuid`, `uri`, …), `"string"`
      otherwise, padded to `minLength` and cut to `maxLength`. A `pattern`
      is not followed, so such a value may not fit (the fit check says so);
    * a number or integer inside `minimum`/`maximum` (exclusive ones
      too: an integer steps one past an exclusive bound, a number takes
      the middle of its range, or 1 past a bound with no other) and on
      `multipleOf`, 1 (1.5 for a number) when nothing bounds it;
    * an array of `minItems` items (one when unbounded, three at most),
      from `prefixItems` then `items`;
    * an object with every property it declares, but a `readOnly` one
      in a request and a `writeOnly` one in a response unless `required`
      names it (a compiled schema's does not: `ReadWriteOnly`), and a
      required one it does not describe is `"string"`.
      A `$ref` the walk is already inside is a cycle: the second time
      only the required properties are kept, and a third time the
      property is left out (an array is empty there, and a required one
      is `"string"`, which the fit check names);
    * `allOf` merged, the first of `oneOf`/`anyOf` that is not `null`
      (merged with what the schema says beside it, its properties and
      `required`), the first type of a type list that is not `null`.
      Keywords that only annotate (`description`, `title`, `nullable`,
      …) are no part of a value.

  `$ref`s resolve inside the schema: a JSON pointer from its root
  (`#/$defs/openapi:Order`, through array indexes too) and an embedded
  registry schema by its `$id` (`registry:orders/Order`). One that does
  not resolve gives nothing. Beside a `$ref`, what the target says wins.
  Pure.
  """

  alias AlterneraProxy.Pipelines.ApiDefinitions.Examples

  @max_depth 12

  # Keywords that say nothing of a value's shape: what is left of a schema
  # beside `$ref`, `allOf` or `oneOf`/`anyOf` without them is walked only
  # when something is left.
  @annotations ~w(description title nullable deprecated readOnly writeOnly
    externalDocs xml discriminator $comment $schema $id $anchor $defs
    definitions)
  @max_items 3

  @string_formats %{
    "date" => "2026-01-31",
    "date-time" => "2026-01-31T12:00:00Z",
    "time" => "12:00:00",
    "duration" => "P1D",
    "email" => "user@example.com",
    "idn-email" => "user@example.com",
    "hostname" => "example.com",
    "idn-hostname" => "example.com",
    "ipv4" => "192.0.2.1",
    "ipv6" => "2001:db8::1",
    "uri" => "https://example.com/",
    "uri-reference" => "https://example.com/",
    "iri" => "https://example.com/",
    "iri-reference" => "https://example.com/",
    "url" => "https://example.com/",
    "uuid" => "123e4567-e89b-42d3-a456-426614174000",
    "byte" => "ZXhhbXBsZQ==",
    "binary" => "example",
    "password" => "password"
  }

  @summary "Generated from the operation's schemas"

  @doc "The summary a generated scenario carries."
  @spec summary() :: String.t()
  def summary, do: @summary

  @doc """
  The scenario for `operation` (`GET /orders/{id}`) of `document`, from
  `compiled` (`Compile.compile/2`'s map): `{:ok, body}` with `summary`
  (default `summary/0`), or `:error` when the compiled definition has no
  such operation.
  """
  @spec scenario(map(), map(), String.t(), String.t()) :: {:ok, map()} | :error
  def scenario(compiled, document, operation, summary \\ @summary)

  def scenario(%{"operations" => operations}, document, operation, summary)
      when is_binary(operation) do
    with [method, path] <- String.split(operation, " ", parts: 2),
         %{} = op <- Enum.find(operations, &(&1["method"] == method and &1["path"] == path)) do
      document_parameters = document_parameters(document, operation)
      own = own_examples(document_parameters)

      request =
        %{}
        |> put_parameters(op["parameters"], own, "path", "path")
        |> put_parameters(op["parameters"], own, "query", "query")
        |> put_parameters(op["parameters"], own, "header", "headers")
        |> put_parameters(cookies(document_parameters), own, "cookie", "cookies")
        |> put_body(op["request_body"])

      body =
        %{"summary" => summary}
        |> then(&if(request == %{}, do: &1, else: Map.put(&1, "request", request)))
        |> Map.put("responses", List.wrap(response(op["responses"])))

      {:ok, body}
    else
      _missing -> :error
    end
  end

  def scenario(_compiled, _document, _operation, _summary), do: :error

  # The operation's parameters as the document has them: the compiled
  # operation keeps only their schemas, and no cookie at all.
  defp document_parameters(document, operation) do
    case Examples.operation(document || %{}, operation) do
      {:ok, %{parameters: parameters}} -> parameters
      :error -> []
    end
  end

  # The parameters' own `example`s, by place and name.
  defp own_examples(parameters) do
    for %{"in" => in_, "name" => name} = parameter <- parameters,
        Map.has_key?(parameter, "example"),
        into: %{},
        do: {{in_, key_name(in_, name)}, parameter["example"]}
  end

  # The cookie parameters, whose schema is used only when it stands alone
  # (a document's may refer to its components, which only the compiled
  # form resolves); `"string"` otherwise.
  defp cookies(parameters) do
    for %{"in" => "cookie"} = parameter <- parameters do
      if standalone?(parameter["schema"]), do: parameter, else: Map.delete(parameter, "schema")
    end
  end

  defp standalone?(%{} = schema), do: not refers?(schema)
  defp standalone?(_schema), do: false

  defp refers?(%{"$ref" => _}), do: true
  defp refers?(%{} = map), do: Enum.any?(map, fn {_key, value} -> refers?(value) end)
  defp refers?(list) when is_list(list), do: Enum.any?(list, &refers?/1)
  defp refers?(_other), do: false

  defp key_name("header", name), do: String.downcase(name)
  defp key_name(_in, name), do: name

  defp put_parameters(request, parameters, own, in_, section) do
    values =
      for %{"in" => ^in_, "name" => name} = parameter <- List.wrap(parameters),
          parameter["required"] == true,
          {:ok, value} <- [parameter_value(parameter, Map.fetch(own, {in_, key_name(in_, name)}))],
          into: %{},
          do: {name, long_form(value)}

    if values == %{}, do: request, else: Map.put(request, section, values)
  end

  defp parameter_value(_parameter, {:ok, value}), do: {:ok, value}
  defp parameter_value(parameter, :error), do: parameter_schema_value(parameter["schema"])

  defp parameter_schema_value(schema, direction \\ :request)
  defp parameter_schema_value(%{} = schema, direction), do: value(schema, direction)
  defp parameter_schema_value(_none, _direction), do: {:ok, "string"}

  # A map is always an Example Object in a scenario (`Examples`).
  defp long_form(value) when is_map(value), do: %{"value" => value}
  defp long_form(value), do: value

  defp put_body(request, %{"content" => %{} = content}) when map_size(content) > 0 do
    {media_type, schema} = first_media(content)

    body =
      case writable?(media_type) && schema && value(schema, :request) do
        {:ok, value} -> %{"mediaType" => media_type, "value" => value}
        _none -> %{"mediaType" => media_type}
      end

    Map.put(request, "body", body)
  end

  defp put_body(request, _body), do: request

  defp response(%{} = responses) when map_size(responses) > 0 do
    status = success_status(Map.keys(responses))
    %{"content" => content, "headers" => headers} = Map.fetch!(responses, status)

    response =
      case content do
        %{} = content when map_size(content) > 0 ->
          {media_type, schema} = first_media(content)

          case writable?(media_type) && schema && value(schema, :response) do
            {:ok, value} -> %{"status" => status, "mediaType" => media_type, "value" => value}
            _none -> %{"status" => status, "mediaType" => media_type}
          end

        _none ->
          %{"status" => status}
      end

    header_values =
      for %{"name" => name, "required" => true, "schema" => schema} <- List.wrap(headers),
          {:ok, value} <- [parameter_schema_value(schema, :response)],
          into: %{},
          do: {name, long_form(value)}

    if header_values == %{},
      do: response,
      else: Map.put(response, "headers", header_values)
  end

  defp response(_responses), do: %{"status" => "200"}

  # The numbered successes first, then `2XX`, then `default`, then the rest.
  defp success_status(statuses) do
    Enum.min_by(statuses, fn status ->
      cond do
        String.match?(status, ~r/\A2\d\d\z/) -> {0, status}
        String.upcase(status) == "2XX" -> {1, status}
        status == "default" -> {2, status}
        true -> {3, status}
      end
    end)
  end

  # JSON first, then a media type a value can be written under.
  defp first_media(content),
    do:
      content
      |> Enum.sort_by(fn {type, _} -> {not json?(type), not writable?(type), type} end)
      |> hd()

  defp writable?(media_type),
    do: json?(media_type) or form?(media_type) or text?(media_type)

  defp json?(type), do: Examples.json_media_type?(type)

  defp form?(type),
    do: String.starts_with?(String.downcase(type), "application/x-www-form-urlencoded")

  defp text?(type), do: String.starts_with?(String.downcase(type), "text/plain")

  # ---- A value from a schema --------------------------------------------------------

  @doc """
  A value for the self-contained `schema` (see the moduledoc):
  `{:ok, value}`, or `:none` when it gives none (`false`, an unresolved
  `$ref`, a cycle that cannot stop). `direction` (`:request`,
  `:response`) leaves out `readOnly` properties in a request and
  `writeOnly` ones in a response; with nil, neither is left out.
  """
  @spec value(map() | boolean(), :request | :response | nil) :: {:ok, term()} | :none
  def value(schema, direction \\ nil) when is_map(schema) or is_boolean(schema) do
    walk(schema, %{
      root: schema,
      ids: ids(schema),
      refs: %{},
      depth: 0,
      required_only: false,
      direction: direction
    })
  end

  # Every embedded schema with an `$id`, at any depth under `$defs`.
  defp ids(%{} = schema) do
    defs = Map.merge(map_or_empty(schema["$defs"]), map_or_empty(schema["definitions"]))

    Enum.reduce(defs, %{}, fn
      {_name, %{"$id" => id} = embedded}, acc when is_binary(id) ->
        acc |> Map.put(id, embedded) |> Map.merge(ids(embedded))

      {_name, %{} = embedded}, acc ->
        Map.merge(acc, ids(embedded))

      _other, acc ->
        acc
    end)
  end

  defp ids(_schema), do: %{}

  defp map_or_empty(%{} = map), do: map
  defp map_or_empty(_other), do: %{}

  defp walk(_schema, %{depth: depth}) when depth > @max_depth, do: :none
  defp walk(true, _ctx), do: {:ok, "string"}
  defp walk(false, _ctx), do: :none

  defp walk(%{} = schema, ctx) do
    cond do
      Map.has_key?(schema, "const") -> {:ok, schema["const"]}
      match?([_ | _], schema["examples"]) -> {:ok, hd(schema["examples"])}
      Map.has_key?(schema, "example") -> {:ok, schema["example"]}
      Map.has_key?(schema, "default") -> {:ok, schema["default"]}
      match?([_ | _], schema["enum"]) -> {:ok, hd(schema["enum"])}
      is_binary(schema["$ref"]) -> ref(schema, ctx)
      match?([_ | _], schema["allOf"]) -> all_of(schema, ctx)
      match?([_ | _], schema["oneOf"]) -> one_of(schema, "oneOf", ctx)
      match?([_ | _], schema["anyOf"]) -> one_of(schema, "anyOf", ctx)
      true -> typed(type(schema), schema, ctx)
    end
  end

  defp walk(_schema, _ctx), do: :none

  # What of `schema` is left without `keys` and the annotations; nil when
  # nothing is.
  defp rest(schema, keys) do
    rest = Map.drop(schema, keys ++ @annotations)
    if rest == %{}, do: nil, else: rest
  end

  defp ref(%{"$ref" => ref} = schema, ctx) do
    seen = Map.get(ctx.refs, ref, 0)

    with true <- seen < 2,
         {:ok, target, root} <- resolve(ref, ctx) do
      inner = %{
        ctx
        | refs: Map.put(ctx.refs, ref, seen + 1),
          depth: ctx.depth + 1,
          required_only: ctx.required_only or seen == 1,
          root: root
      }

      case {walk(target, inner), rest(schema, ["$ref"])} do
        {{:ok, value}, %{} = siblings} when is_map(value) ->
          # The siblings are walked where the `$ref` stands, the target
          # where it lives; what the target says wins.
          case walk(siblings, %{ctx | depth: ctx.depth + 1}) do
            {:ok, more} when is_map(more) -> {:ok, deep_merge(more, value)}
            _other -> {:ok, value}
          end

        {result, _siblings} ->
          result
      end
    else
      _cycle_or_unresolved -> :none
    end
  end

  defp resolve("#" <> pointer, ctx) do
    pointer
    |> String.trim_leading("/")
    |> String.split("/", trim: true)
    |> Enum.map(&(&1 |> String.replace("~1", "/") |> String.replace("~0", "~")))
    |> Enum.reduce_while({:ok, ctx.root}, fn key, {:ok, at} ->
      case step(at, key) do
        {:ok, next} -> {:cont, {:ok, next}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, target} when not is_nil(target) -> {:ok, target, ctx.root}
      _missing -> :error
    end
  end

  defp resolve(ref, ctx) do
    {id, pointer} =
      case String.split(ref, "#", parts: 2) do
        [id, pointer] -> {id, "#" <> pointer}
        [id] -> {id, nil}
      end

    case ctx.ids do
      %{^id => embedded} when is_nil(pointer) -> {:ok, embedded, embedded}
      %{^id => embedded} -> resolve(pointer, %{ctx | root: embedded})
      _missing -> :error
    end
  end

  # One step of a JSON pointer: a map's key or a list's index.
  defp step(%{} = map, key), do: Map.fetch(map, key)

  defp step(list, key) when is_list(list) do
    case Integer.parse(key) do
      {index, ""} when index >= 0 and index < length(list) -> {:ok, Enum.at(list, index)}
      _other -> :error
    end
  end

  defp step(_other, _key), do: :error

  defp all_of(schema, ctx) do
    parts = Enum.reject([rest(schema, ["allOf"]) | schema["allOf"]], &is_nil/1)
    inner = %{ctx | depth: ctx.depth + 1}

    values =
      for part <- parts, {:ok, value} <- [walk(part, inner)], do: value

    case values do
      [] ->
        :none

      [_ | _] ->
        case Enum.filter(values, &is_map/1) do
          [] -> {:ok, hd(values)}
          maps -> {:ok, Enum.reduce(maps, %{}, &deep_merge(&2, &1))}
        end
    end
  end

  defp deep_merge(left, right) do
    Map.merge(left, right, fn
      _key, %{} = a, %{} = b -> deep_merge(a, b)
      _key, _a, b -> b
    end)
  end

  # The first choice that gives a value, `null` last, each with what the
  # schema says beside the `oneOf`/`anyOf` (an object's shared properties
  # and `required`).
  defp one_of(schema, key, ctx) do
    base = rest(schema, [key])
    inner = %{ctx | depth: ctx.depth + 1}

    schema[key]
    |> Enum.sort_by(&null_schema?/1)
    |> Enum.find_value(:none, fn choice ->
      case walk(with_base(base, choice), inner) do
        {:ok, _value} = found -> found
        :none -> nil
      end
    end)
  end

  defp with_base(nil, choice), do: choice
  defp with_base(_base, %{"type" => "null"} = choice), do: choice

  # A `$ref` choice keeps the base as its siblings, which its target wins over.
  defp with_base(base, %{"$ref" => _} = choice), do: Map.merge(base, choice)

  defp with_base(base, %{} = choice) do
    properties =
      Map.merge(map_or_empty(base["properties"]), map_or_empty(choice["properties"]))

    required = Enum.uniq(List.wrap(base["required"]) ++ List.wrap(choice["required"]))

    base
    |> Map.merge(choice)
    |> then(&if(properties == %{}, do: &1, else: Map.put(&1, "properties", properties)))
    |> then(&if(required == [], do: &1, else: Map.put(&1, "required", required)))
  end

  defp with_base(_base, choice), do: choice

  defp null_schema?(%{"type" => "null"}), do: true
  defp null_schema?(_schema), do: false

  defp type(%{"type" => type}) when is_binary(type), do: type

  defp type(%{"type" => [_ | _] = types}),
    do: Enum.find(types, hd(types), &(&1 != "null"))

  defp type(schema) do
    cond do
      Map.has_key?(schema, "properties") or Map.has_key?(schema, "required") -> "object"
      Map.has_key?(schema, "items") or Map.has_key?(schema, "prefixItems") -> "array"
      true -> "string"
    end
  end

  defp typed("string", schema, _ctx), do: {:ok, string(schema)}
  defp typed("integer", schema, _ctx), do: {:ok, integer(schema)}
  defp typed("number", schema, _ctx), do: {:ok, number(schema)}
  defp typed("boolean", _schema, _ctx), do: {:ok, true}
  defp typed("null", _schema, _ctx), do: {:ok, nil}
  defp typed("array", schema, ctx), do: {:ok, array(schema, ctx)}
  defp typed("object", schema, ctx), do: object(schema, ctx)
  defp typed(_unknown, _schema, _ctx), do: {:ok, "string"}

  defp string(schema) do
    base = Map.get(@string_formats, schema["format"], "string")
    min = if is_integer(schema["minLength"]), do: schema["minLength"], else: 0
    max = if is_integer(schema["maxLength"]), do: schema["maxLength"], else: nil

    padded =
      if String.length(base) < min,
        do: base <> String.duplicate("x", min - String.length(base)),
        else: base

    if max, do: String.slice(padded, 0, max), else: padded
  end

  # An integer: 1, else the nearest inside the bounds (one past an
  # exclusive one), then on `multipleOf`.
  defp integer(schema) do
    low =
      case lower(schema) do
        {value, true} -> floor(value) + 1
        {value, false} -> ceil(value)
        nil -> nil
      end

    high =
      case upper(schema) do
        {value, true} -> ceil(value) - 1
        {value, false} -> floor(value)
        nil -> nil
      end

    candidate =
      cond do
        low != nil and 1 < low -> low
        high != nil and 1 > high -> high
        true -> 1
      end

    case multiple_of(schema) do
      nil ->
        candidate

      step ->
        value = on_step(candidate, step, &inside?(&1, low && {low, false}, high && {high, false}))
        if is_float(value) and value == trunc(value), do: trunc(value), else: value
    end
  end

  # A number: 1.5, else inside the bounds: an inclusive bound itself, the
  # middle of a range with an exclusive bound, or 1 past an exclusive bound
  # with nothing on the other side. Then on `multipleOf`.
  defp number(schema) do
    low = lower(schema)
    high = upper(schema)

    candidate =
      cond do
        inside?(1.5, low, high) -> 1.5
        low != nil and below?(1.5, low) -> toward(low, high, 1)
        true -> toward(high, low, -1)
      end

    case multiple_of(schema) do
      nil -> candidate
      step -> on_step(candidate, step, &inside?(&1, low, high))
    end
  end

  # From the bound that was crossed, into the range.
  defp toward({value, false}, _other, _direction), do: value
  defp toward({value, true}, {other, _}, _direction), do: (value + other) / 2
  defp toward({value, true}, nil, direction), do: value + direction

  defp below?(value, {low, true}), do: value <= low
  defp below?(value, {low, false}), do: value < low

  defp inside?(value, low, high) do
    (low == nil or not below?(value, low)) and
      (high == nil or
         case high do
           {bound, true} -> value < bound
           {bound, false} -> value <= bound
         end)
  end

  # `{bound, exclusive?}`, in OpenAPI 3.0's boolean form and 3.1's number
  # form both.
  defp lower(schema), do: bound(schema["minimum"], schema["exclusiveMinimum"])
  defp upper(schema), do: bound(schema["maximum"], schema["exclusiveMaximum"])

  defp bound(_value, exclusive) when is_number(exclusive), do: {exclusive, true}
  defp bound(value, true) when is_number(value), do: {value, true}
  defp bound(value, _exclusive) when is_number(value), do: {value, false}
  defp bound(_value, _exclusive), do: nil

  defp multiple_of(%{"multipleOf" => step}) when is_number(step) and step > 0, do: step
  defp multiple_of(_schema), do: nil

  # The multiple of `step` nearest above `candidate` that is inside, else
  # the nearest below, else the one above.
  defp on_step(candidate, step, inside?) do
    n = candidate / step
    up = tidy(Float.ceil(n) * step, step)
    down = tidy(Float.floor(n) * step, step)

    Enum.find([up, down, tidy((Float.ceil(n) + 1) * step, step)], up, inside?)
  end

  # A multiple of an integer step stays an integer; one of a fractional
  # step loses the float noise of the product (0.1 * 16).
  defp tidy(value, step) when is_integer(step), do: trunc(value)
  defp tidy(value, _step), do: Float.round(value * 1.0, 10)

  defp array(schema, ctx) do
    count =
      case schema["minItems"] do
        min when is_integer(min) and min > 0 -> min(min, @max_items)
        _none -> 1
      end

    count = if is_integer(schema["maxItems"]), do: min(count, schema["maxItems"]), else: count
    inner = %{ctx | depth: ctx.depth + 1}
    prefix = if is_list(schema["prefixItems"]), do: schema["prefixItems"], else: []
    items = Map.get(schema, "items", true)

    for index <- 0..(count - 1)//1,
        item_schema = Enum.at(prefix, index, items),
        {:ok, value} <- [walk(item_schema, inner)],
        do: value
  end

  defp object(schema, ctx) do
    properties = if is_map(schema["properties"]), do: schema["properties"], else: %{}

    required =
      if is_list(schema["required"]), do: Enum.filter(schema["required"], &is_binary/1), else: []

    hidden = hidden(properties, ctx.direction) -- required
    inner = %{ctx | depth: ctx.depth + 1}

    names =
      properties
      |> Map.keys()
      |> Enum.reject(&(&1 in hidden))
      |> then(
        &if(ctx.required_only, do: Enum.filter(&1, fn name -> name in required end), else: &1)
      )

    values =
      for name <- names,
          {:ok, value} <- [walk(properties[name], inner)],
          into: %{},
          do: {name, value}

    # A required name the properties do not describe still needs a value.
    {:ok, Enum.reduce(required, values, &Map.put_new(&2, &1, "string"))}
  end

  # The properties a request does not send (`readOnly`) or a response does
  # not carry (`writeOnly`), as marked where the property is declared. A
  # property `required` names is kept all the same; in a compiled schema
  # `required` no longer names such a property (`ReadWriteOnly`), so
  # there it is left out.
  defp hidden(properties, :request), do: marked(properties, "readOnly")
  defp hidden(properties, :response), do: marked(properties, "writeOnly")
  defp hidden(_properties, nil), do: []

  defp marked(properties, flag),
    do: for({name, %{^flag => true}} <- properties, do: name)
end
