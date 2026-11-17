defmodule AlterneraProxy.Pipelines.ApiDefinitions.DocumentRefs do
  @moduledoc """
  The registry names an OpenAPI document refers to with
  `{"$ref": "registry:<name>"}`, read where the document holds a schema.

  `Closure.references/1` reads one JSON Schema, and there `default`,
  `examples`, `const` and `enum` are data: a `$ref` inside one is not a
  reference. An OpenAPI document is not a schema. Its `responses.default`
  is a Response object, and a component may be named `examples`; a schema
  walker run over the whole document skips both, so a reference written
  inline under `responses.default` went unread. This module walks the
  document's own structure instead and hands each schema it reaches to
  `Closure.references/1`:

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
  `components.examples` and `components.links`.

  A Reference object naming the registry in place of a Path Item,
  Parameter, Header, Request Body, Response or Callback is not a schema
  reference: the registry holds schemas, and the Validate API definition
  step follows only `#/` pointers there. `misplaced/1` lists those, and the
  save check refuses them.
  """

  alias AlterneraProxy.Pipelines.SchemaRegistry.Closure

  @methods ~w(get put post delete options head patch trace)

  @type item :: {:schema, term()} | {:misplaced, String.t(), String.t()}

  @doc """
  The registry names `document` refers to at its schema positions (see
  the moduledoc), sorted, without the `registry:` prefix; `[]` for
  anything that is not a map.
  """
  @spec references(term()) :: [String.t()]
  def references(document) do
    for({:schema, schema} <- items(document), name <- Closure.references(schema), do: name)
    |> Enum.uniq()
    |> Enum.sort()
  end

  @doc """
  `{kind, name}` of each registry reference that stands in for an OpenAPI
  object rather than a schema (`kind` is `"response"`, `"parameter"`, …),
  sorted.
  """
  @spec misplaced(term()) :: [{String.t(), String.t()}]
  def misplaced(document) do
    for({:misplaced, kind, name} <- items(document), do: {kind, name})
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp items(document) when is_map(document) do
    each_field(document["paths"], &path_item/1) ++
      each_value(document["webhooks"], &path_item/1) ++
      components(document["components"]) ++
      rest(document, ~w(paths webhooks components))
  end

  defp items(_document), do: []

  defp components(components) when is_map(components) do
    each_value(components["schemas"], &[{:schema, &1}]) ++
      each_value(components["responses"], &response/1) ++
      each_value(components["parameters"], &parameter(&1, "parameter")) ++
      each_value(components["requestBodies"], &request_body/1) ++
      each_value(components["headers"], &parameter(&1, "header")) ++
      each_value(components["pathItems"], &path_item/1) ++
      each_value(components["callbacks"], &callback/1) ++
      rest(
        components,
        ~w(schemas responses parameters requestBodies headers pathItems callbacks examples links)
      )
  end

  defp components(_components), do: []

  defp path_item(item) do
    object(item, "path item", fn item ->
      each(item["parameters"], &parameter(&1, "parameter")) ++
        Enum.flat_map(@methods, &operation(item[&1])) ++
        rest(item, ["parameters" | @methods])
    end)
  end

  defp operation(operation) when is_map(operation) do
    each(operation["parameters"], &parameter(&1, "parameter")) ++
      request_body(operation["requestBody"]) ++
      each_field(operation["responses"], &response/1) ++
      each_value(operation["callbacks"], &callback/1) ++
      rest(operation, ~w(parameters requestBody responses callbacks))
  end

  defp operation(_operation), do: []

  defp callback(callback),
    do: object(callback, "callback", &each_field(&1, fn item -> path_item(item) end))

  # A Parameter or a Header: the same two places hold a schema.
  defp parameter(parameter, kind) do
    object(parameter, kind, fn parameter ->
      schema(parameter["schema"]) ++
        content(parameter["content"]) ++
        rest(parameter, ~w(schema content example examples))
    end)
  end

  defp request_body(body) do
    object(body, "request body", fn body ->
      content(body["content"]) ++ rest(body, ["content"])
    end)
  end

  defp response(response) do
    object(response, "response", fn response ->
      each_value(response["headers"], &parameter(&1, "header")) ++
        content(response["content"]) ++
        rest(response, ~w(headers content links))
    end)
  end

  defp content(content), do: each_value(content, &media_type/1)

  defp media_type(media) when is_map(media) do
    schema(media["schema"]) ++
      each_value(media["encoding"], &encoding/1) ++
      rest(media, ~w(schema encoding example examples))
  end

  defp media_type(_media), do: []

  defp encoding(encoding) when is_map(encoding),
    do: each_value(encoding["headers"], &parameter(&1, "header")) ++ rest(encoding, ["headers"])

  defp encoding(_encoding), do: []

  defp schema(nil), do: []
  defp schema(schema), do: [{:schema, schema}]

  # An object OpenAPI lets a Reference object stand in for: a registry
  # one is misplaced, any other is read as written.
  defp object(%{"$ref" => "registry:" <> name}, kind, _walk), do: [{:misplaced, kind, name}]
  defp object(object, _kind, walk) when is_map(object), do: walk.(object)
  defp object(_object, _kind, _walk), do: []

  # The fields the walk does not model, each read as a schema.
  defp rest(map, modelled),
    do: map |> Map.drop(modelled) |> Map.values() |> Enum.map(&{:schema, &1})

  # A map of names (components, headers, media types): every value.
  defp each_value(map, fun) when is_map(map), do: map |> Map.values() |> Enum.flat_map(fun)
  defp each_value(_map, _fun), do: []

  # A Paths, Responses or Callback object: its `x-` fields are extensions,
  # read as schemas, the rest are its entries.
  defp each_field(map, fun) when is_map(map) do
    Enum.flat_map(map, fn
      {"x-" <> _rest, value} -> [{:schema, value}]
      {_key, value} -> fun.(value)
    end)
  end

  defp each_field(_map, _fun), do: []

  defp each(list, fun) when is_list(list), do: Enum.flat_map(list, fun)
  defp each(_list, _fun), do: []
end
