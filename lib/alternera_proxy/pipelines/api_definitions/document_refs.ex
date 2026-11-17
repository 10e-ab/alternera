defmodule AlterneraProxy.Pipelines.ApiDefinitions.DocumentRefs do
  @moduledoc """
  The schema positions of an OpenAPI document, and the registry names it
  refers to there with `{"$ref": "registry:<name>"}`.

  `Closure.references/1` reads one JSON Schema, and there `default`,
  `examples`, `const` and `enum` are data: a `$ref` inside one is not a
  reference. An OpenAPI document is not a schema. Its `responses.default`
  is a Response object, and a component may be named `examples`; a schema
  walker run over the whole document skips both, so a reference written
  inline under `responses.default` went unread. This module walks the
  document's own structure instead (`map_reduce_schemas/3`) and hands each
  schema it reaches to `Closure.references/1`:

    * `paths` and `webhooks` (Path Items), `components` (`schemas`,
      `responses`, `parameters`, `requestBodies`, `headers`, `pathItems`,
      `callbacks`);
    * in a Path Item, its `parameters` and every operation; in an
      operation, its `parameters`, `requestBody`, every response under
      `responses` (`default` among them) and its `callbacks`;
    * in a Parameter or Header, its `schema` and `content`; in a Request
      Body or Response, its `content` (and a Response's `headers`); in a
      Media Type, its `schema` and the `headers` of its `encoding`.

  Every other field of these objects (an `x-` extension, a key OpenAPI
  does not define) is read as a schema too, so a reference in it still
  counts. Only data is left unread: a Parameter's, Header's or Media
  Type's `example` and `examples`, a Response's `links`, and
  `components.examples` and `components.links`. A map keyed by names
  (`content`, `headers`, a components section) reads every entry by
  value, so a header named `examples` is a header.

  A Reference object naming the registry in place of a Path Item,
  Parameter, Header, Request Body, Response or Callback is not a schema
  reference: the registry holds schemas, and the Validate API definition
  step follows only `#/` pointers there. `misplaced/1` lists those, and the
  save check refuses them.

  `OpenApi.merge/3` and `OpenApi.split/2` rewrite references through the
  same walk, so what is read as a reference here is what they rewrite.
  """

  alias AlterneraProxy.Pipelines.SchemaRegistry.Closure

  @methods ~w(get put post delete options head patch trace)

  @typedoc """
  What the walk meets: a schema, or a registry Reference object standing
  in for an OpenAPI object of a kind (`"response"`, `"parameter"`, …).
  """
  @type event :: {:schema, term()} | {:misplaced, String.t(), String.t()}

  @doc """
  The registry names `document` refers to at its schema positions (see
  the moduledoc), sorted, without the `registry:` prefix; `[]` for
  anything that is not a map.
  """
  @spec references(term()) :: [String.t()]
  def references(document) do
    {_document, names} =
      map_reduce_schemas(document, [], fn
        {:schema, schema}, names -> {schema, Closure.references(schema) ++ names}
        {:misplaced, _kind, _name}, names -> {nil, names}
      end)

    names |> Enum.uniq() |> Enum.sort()
  end

  @doc """
  `{kind, name}` of each registry reference that stands in for an OpenAPI
  object rather than a schema, sorted.
  """
  @spec misplaced(term()) :: [{String.t(), String.t()}]
  def misplaced(document) do
    {_document, misplaced} =
      map_reduce_schemas(document, [], fn
        {:schema, schema}, found -> {schema, found}
        {:misplaced, kind, name}, found -> {nil, [{kind, name} | found]}
      end)

    misplaced |> Enum.uniq() |> Enum.sort()
  end

  @doc """
  Walks `document` (see the moduledoc), calling `fun` with each event and
  the accumulator. For `{:schema, schema}`, `fun` returns `{new_schema,
  acc}` and the schema is replaced; for `{:misplaced, kind, name}` its
  first element is ignored and the object stays. Anything but a map is
  returned as it is.
  """
  @spec map_reduce_schemas(term(), acc, (event(), acc -> {term(), acc})) :: {term(), acc}
        when acc: term()
  def map_reduce_schemas(document, acc, fun) when is_map(document) do
    fields(document, acc, fun, %{
      "paths" => entries(&path_item/3),
      "webhooks" => named(&path_item/3),
      "components" => &components/3
    })
  end

  def map_reduce_schemas(other, acc, _fun), do: {other, acc}

  defp components(components, acc, fun) when is_map(components) do
    fields(
      components,
      acc,
      fun,
      %{
        "schemas" => named(&schema/3),
        "responses" => named(&response/3),
        "parameters" => named(parameter("parameter")),
        "requestBodies" => named(&request_body/3),
        "headers" => named(parameter("header")),
        "pathItems" => named(&path_item/3),
        "callbacks" => named(&callback/3)
      },
      ~w(examples links)
    )
  end

  defp components(other, acc, _fun), do: {other, acc}

  defp path_item(item, acc, fun) do
    handlers =
      Map.new(@methods, &{&1, fn value, acc, fun -> operation(value, acc, fun) end})
      |> Map.put("parameters", list(parameter("parameter")))

    object(item, acc, fun, "path item", &fields(&1, &2, &3, handlers))
  end

  defp operation(operation, acc, fun) when is_map(operation) do
    fields(operation, acc, fun, %{
      "parameters" => list(parameter("parameter")),
      "requestBody" => &request_body/3,
      "responses" => entries(&response/3),
      "callbacks" => named(&callback/3)
    })
  end

  defp operation(other, acc, _fun), do: {other, acc}

  defp callback(callback, acc, fun),
    do: object(callback, acc, fun, "callback", entries(&path_item/3))

  # A Parameter or a Header: the same two places hold a schema.
  defp parameter(kind) do
    fn parameter, acc, fun ->
      object(parameter, acc, fun, kind, fn parameter, acc, fun ->
        fields(
          parameter,
          acc,
          fun,
          %{"schema" => &schema/3, "content" => named(&media_type/3)},
          ~w(example examples)
        )
      end)
    end
  end

  defp request_body(body, acc, fun) do
    object(body, acc, fun, "request body", fn body, acc, fun ->
      fields(body, acc, fun, %{"content" => named(&media_type/3)})
    end)
  end

  defp response(response, acc, fun) do
    object(response, acc, fun, "response", fn response, acc, fun ->
      fields(
        response,
        acc,
        fun,
        %{"headers" => named(parameter("header")), "content" => named(&media_type/3)},
        ["links"]
      )
    end)
  end

  defp media_type(media, acc, fun) when is_map(media) do
    fields(
      media,
      acc,
      fun,
      %{"schema" => &schema/3, "encoding" => named(&encoding/3)},
      ~w(example examples)
    )
  end

  defp media_type(other, acc, _fun), do: {other, acc}

  defp encoding(encoding, acc, fun) when is_map(encoding),
    do: fields(encoding, acc, fun, %{"headers" => named(parameter("header"))})

  defp encoding(other, acc, _fun), do: {other, acc}

  defp schema(schema, acc, fun), do: fun.({:schema, schema}, acc)

  # An object OpenAPI lets a Reference object stand in for: a registry
  # one is misplaced, any other is walked as written.
  defp object(%{"$ref" => "registry:" <> name} = object, acc, fun, kind, _walk) do
    {_ignored, acc} = fun.({:misplaced, kind, name}, acc)
    {object, acc}
  end

  defp object(object, acc, fun, _kind, walk) when is_map(object), do: walk.(object, acc, fun)
  defp object(other, acc, _fun, _kind, _walk), do: {other, acc}

  # An object's fields: each modelled one by its handler, `data` ones as
  # written, every other one read as a schema.
  defp fields(map, acc, fun, handlers, data \\ []) do
    {entries, acc} =
      Enum.map_reduce(map, acc, fn {key, value}, acc ->
        {value, acc} =
          cond do
            Map.has_key?(handlers, key) -> Map.fetch!(handlers, key).(value, acc, fun)
            key in data -> {value, acc}
            true -> schema(value, acc, fun)
          end

        {{key, value}, acc}
      end)

    {Map.new(entries), acc}
  end

  # A map keyed by names (components, headers, media types): every value.
  defp named(handler) do
    fn
      map, acc, fun when is_map(map) ->
        {entries, acc} =
          Enum.map_reduce(map, acc, fn {name, value}, acc ->
            {value, acc} = handler.(value, acc, fun)
            {{name, value}, acc}
          end)

        {Map.new(entries), acc}

      other, acc, _fun ->
        {other, acc}
    end
  end

  # A Paths, Responses or Callback object: its `x-` fields are extensions,
  # read as schemas, the rest are its entries.
  defp entries(handler) do
    named(fn value, acc, fun -> handler.(value, acc, fun) end)
    |> extensions_as_schemas()
  end

  defp extensions_as_schemas(entry) do
    fn
      map, acc, fun when is_map(map) ->
        {extensions, rest} = Map.split_with(map, &match?({"x-" <> _rest, _value}, &1))
        {rest, acc} = entry.(rest, acc, fun)
        {extensions, acc} = fields(extensions, acc, fun, %{})
        {Map.merge(rest, extensions), acc}

      other, acc, _fun ->
        {other, acc}
    end
  end

  defp list(handler) do
    fn
      list, acc, fun when is_list(list) -> Enum.map_reduce(list, acc, &handler.(&1, &2, fun))
      other, acc, _fun -> {other, acc}
    end
  end
end
