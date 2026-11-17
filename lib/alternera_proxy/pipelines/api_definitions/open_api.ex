defmodule AlterneraProxy.Pipelines.ApiDefinitions.OpenApi do
  @moduledoc """
  OpenAPI documents in and out of the shape an `ApiDefinition` stores.

    * `parse/1` reads JSON or YAML text into a document.
    * `to_31/1` converts an OpenAPI 3.0 document to 3.1: `openapi` becomes
      `3.1.0`, and in every schema object `nullable: true` adds `"null"` to
      its type (or wraps it in an `anyOf` with `{"type": "null"}` when it
      has none), a boolean `exclusiveMinimum`/`exclusiveMaximum` becomes the
      number it qualified, and `example` becomes `examples: [example]`. A
      3.1 document is returned as it is.
    * `split/2` takes `components.schemas` out into registry schemas under
      a namespace (`orders/Order` for `Order` under `orders`) and rewrites
      every `#/components/schemas/X` reference, in the document and in the
      schemas, to `registry:<namespace>/X`.
    * `merge/3` is the way back: the stored document with every registry
      schema it reaches put under `components.schemas` and its references
      rewritten to them, so the result stands on its own. A schema under
      the definition's namespace keeps its short name; one from elsewhere
      in the registry takes its whole name with `/` as `.`.

  Schema objects are found where OpenAPI puts them: `components.schemas`,
  every `schema` key (parameters, media types, headers) and, inside a
  schema, the subschema keywords of JSON Schema 2020-12.
  """

  alias AlterneraProxy.Pipelines.ApiDefinitions
  alias AlterneraProxy.Pipelines.SchemaRegistry.Closure
  alias AlterneraProxy.Pipelines.YamlSource

  # JSON Schema keywords whose value is data, and those keyed by a name
  # whose every value is a schema (as `JsonSchema` reads them).
  @data_keywords ~w(const enum default examples)
  @named_keywords ~w(properties patternProperties $defs definitions dependentSchemas dependencies)

  @components_prefix "#/components/schemas/"

  # Keywords whose value is a schema, or a list or a map of schemas.
  @one ~w(items additionalProperties not if then else contains propertyNames
          unevaluatedItems unevaluatedProperties additionalItems)
  @list ~w(allOf anyOf oneOf prefixItems)
  @map ~w(properties patternProperties $defs definitions dependentSchemas)

  @doc """
  Reads `text` as JSON, or as YAML when it is not JSON: `{:ok, document}`
  (a map) or `{:error, message}`. YAML with a key that is a list, a map
  or an alias, or a key written twice, is refused
  (`YamlSource.keys_problem/1`), and so is YAML whose aliases expand
  past that check's limit.
  """
  @spec parse(String.t()) :: {:ok, map()} | {:error, String.t()}
  def parse(text) when is_binary(text) do
    case Jason.decode(text) do
      {:ok, %{} = document} ->
        {:ok, document}

      {:ok, _other} ->
        {:error, "the file is JSON but not an object"}

      {:error, _json_error} ->
        parse_yaml(text)
    end
  end

  # The keys are checked first: the check also refuses aliases that would
  # expand past its limit, which the parse would otherwise copy out.
  defp parse_yaml(text) do
    case YamlSource.keys_problem(text) do
      nil -> construct_yaml(text)
      {line, message} -> {:error, "the YAML is refused at line #{line}: #{message}"}
    end
  end

  defp construct_yaml(text) do
    case YamlElixir.read_from_string(text) do
      {:ok, %{} = document} ->
        {:ok, stringify(document)}

      {:ok, _other} ->
        {:error, "the file is neither a JSON nor a YAML object"}

      {:error, error} ->
        {:error, "the file is neither JSON nor YAML: #{yaml_message(error)}"}
    end
  end

  defp yaml_message(%{message: message}) when is_binary(message), do: message
  defp yaml_message(error), do: inspect(error)

  # YAML keys may be numbers (`200:` under responses) or booleans;
  # OpenAPI's are text. A list or a map as a key was refused before.
  defp stringify(%{} = map), do: Map.new(map, fn {k, v} -> {to_string(k), stringify(v)} end)
  defp stringify(list) when is_list(list), do: Enum.map(list, &stringify/1)
  defp stringify(other), do: other

  @doc "The document's OpenAPI version: `:v30`, `:v31` or `:unknown`."
  @spec version(map()) :: :v30 | :v31 | :unknown
  def version(%{"openapi" => "3.0" <> _}), do: :v30
  def version(%{"openapi" => "3.1" <> _}), do: :v31
  def version(_document), do: :unknown

  @doc "See the moduledoc: a 3.0 document as 3.1, anything else unchanged."
  @spec to_31(map()) :: map()
  def to_31(document) do
    if version(document) == :v30 do
      document
      |> Map.put("openapi", "3.1.0")
      |> map_schemas(&convert_schema/1)
    else
      document
    end
  end

  # ---- Walking the document's schemas -------------------------------------------

  # Applies `fun` to every schema object of `document`, outermost first,
  # then to its subschemas.
  defp map_schemas(document, fun) do
    document
    |> walk_document(fun)
    |> update_in_components(fun)
  end

  defp update_in_components(%{"components" => %{"schemas" => %{} = schemas} = c} = doc, fun) do
    schemas = Map.new(schemas, fn {name, schema} -> {name, walk_schema(schema, fun)} end)
    Map.put(doc, "components", Map.put(c, "schemas", schemas))
  end

  defp update_in_components(document, _fun), do: document

  # Every `schema` key outside components.schemas holds a schema.
  defp walk_document(%{} = map, fun) do
    Map.new(map, fn
      {"schema", %{} = schema} -> {"schema", walk_schema(schema, fun)}
      {"components", %{} = components} -> {"components", walk_components(components, fun)}
      {key, value} -> {key, walk_document(value, fun)}
    end)
  end

  defp walk_document(list, fun) when is_list(list), do: Enum.map(list, &walk_document(&1, fun))
  defp walk_document(other, _fun), do: other

  # components.schemas is walked by `update_in_components/2`; the rest of
  # components (parameters, responses, ...) holds `schema` keys.
  defp walk_components(components, fun) do
    Map.new(components, fn
      {"schemas", schemas} -> {"schemas", schemas}
      {key, value} -> {key, walk_document(value, fun)}
    end)
  end

  defp walk_schema(%{} = schema, fun) do
    schema
    |> fun.()
    |> Map.new(fn
      {key, %{} = sub} when key in @one ->
        {key, walk_schema(sub, fun)}

      {key, list} when key in @list and is_list(list) ->
        {key, Enum.map(list, &walk_schema(&1, fun))}

      {key, %{} = subs} when key in @map ->
        {key, Map.new(subs, fn {name, sub} -> {name, walk_schema(sub, fun)} end)}

      # 3.0's `items` may be a list (2020-12's prefixItems).
      {"items", list} when is_list(list) ->
        {"items", Enum.map(list, &walk_schema(&1, fun))}

      pair ->
        pair
    end)
  end

  defp walk_schema(other, _fun), do: other

  # ---- 3.0 to 3.1 -----------------------------------------------------------------

  defp convert_schema(schema) do
    schema
    |> nullable()
    |> exclusive("exclusiveMinimum", "minimum")
    |> exclusive("exclusiveMaximum", "maximum")
    |> example()
  end

  defp nullable(%{"nullable" => true} = schema) do
    rest = Map.delete(schema, "nullable")

    case rest do
      %{"type" => type} when is_binary(type) ->
        Map.put(rest, "type", [type, "null"])

      %{"type" => types} when is_list(types) ->
        Map.put(rest, "type", Enum.uniq(types ++ ["null"]))

      _no_type ->
        %{"anyOf" => [rest, %{"type" => "null"}]}
    end
  end

  defp nullable(%{"nullable" => _false} = schema), do: Map.delete(schema, "nullable")
  defp nullable(schema), do: schema

  defp exclusive(schema, keyword, bound) do
    case schema do
      %{^keyword => true, ^bound => value} ->
        schema |> Map.delete(bound) |> Map.put(keyword, value)

      %{^keyword => flag} when is_boolean(flag) ->
        Map.delete(schema, keyword)

      _other ->
        schema
    end
  end

  defp example(%{"example" => value} = schema) do
    schema
    |> Map.delete("example")
    |> Map.update("examples", [value], &if(is_list(&1), do: &1, else: [value]))
  end

  defp example(schema), do: schema

  # ---- components.schemas <-> the registry -------------------------------------

  @doc """
  `{document, schemas}`: `document` without `components.schemas` (and
  without an emptied `components`), every `#/components/schemas/X`
  reference in it and in the schemas rewritten to
  `registry:<namespace>/X`, and `schemas` as `%{"<namespace>/X" => body}`.
  A reference into a schema (`#/components/schemas/X/properties/y`) is
  left as it is.
  """
  @spec split(map(), String.t()) :: {map(), %{String.t() => map()}}
  def split(document, namespace) do
    rename = fn name -> namespace <> "/" <> name end

    schemas =
      case document do
        %{"components" => %{"schemas" => %{} = schemas}} -> schemas
        _none -> %{}
      end

    stored =
      Map.new(schemas, fn {name, body} ->
        {rename.(name), rewrite_schema(body, &to_registry/1, rename)}
      end)

    rest =
      case document do
        %{"components" => %{} = components} ->
          components = Map.delete(components, "schemas")

          if components == %{},
            do: Map.delete(document, "components"),
            else: Map.put(document, "components", components)

        _none ->
          document
      end

    {rewrite_document(rest, &to_registry/1, rename), stored}
  end

  defp to_registry(@components_prefix <> name) do
    if String.contains?(name, "/"), do: :keep, else: {:name, name}
  end

  defp to_registry(_ref), do: :keep

  # `$ref` values `parse` recognises, as `rename` turns them, in a whole
  # document: only where a reference can be one, as
  # `ApiDefinitions.DocumentRefs` reads them. `components.examples` and
  # `components.links` are data; each `components.schemas` entry is a
  # schema (`rewrite_schema/3`); every other section maps names to objects.
  defp rewrite_document(%{"components" => %{} = components} = document, parse, rename) do
    components =
      Map.new(components, fn
        {section, value} when section in ~w(examples links) ->
          {section, value}

        {"schemas", %{} = schemas} ->
          {"schemas",
           Map.new(schemas, fn {name, body} -> {name, rewrite_schema(body, parse, rename)} end)}

        {section, %{} = named} ->
          {section,
           Map.new(named, fn {name, object} -> {name, rewrite_object(object, parse, rename)} end)}

        {section, value} ->
          {section, rewrite_object(value, parse, rename)}
      end)

    document
    |> Map.delete("components")
    |> rewrite_object(parse, rename)
    |> Map.put("components", components)
  end

  defp rewrite_document(document, parse, rename), do: rewrite_object(document, parse, rename)

  # Inside the document's objects: an `example` or `examples` is data, a
  # `schema` field holds a schema.
  defp rewrite_object(%{} = map, parse, rename) do
    Map.new(map, fn
      {"$ref", ref} when is_binary(ref) -> {"$ref", rewrite_ref(ref, parse, rename)}
      {key, value} when key in ~w(example examples) -> {key, value}
      {"schema", schema} -> {"schema", rewrite_schema(schema, parse, rename)}
      {key, value} -> {key, rewrite_object(value, parse, rename)}
    end)
  end

  defp rewrite_object(list, parse, rename) when is_list(list),
    do: Enum.map(list, &rewrite_object(&1, parse, rename))

  defp rewrite_object(other, _parse, _rename), do: other

  # Inside a schema: the data keywords are left as written, as
  # `Closure.references/1` reads them.
  defp rewrite_schema(%{} = map, parse, rename) do
    Map.new(map, fn
      {"$ref", ref} when is_binary(ref) ->
        {"$ref", rewrite_ref(ref, parse, rename)}

      {key, value} when key in @data_keywords ->
        {key, value}

      {key, named} when key in @named_keywords and is_map(named) ->
        {key,
         Map.new(named, fn {name, value} -> {name, rewrite_schema(value, parse, rename)} end)}

      {key, value} ->
        {key, rewrite_schema(value, parse, rename)}
    end)
  end

  defp rewrite_schema(list, parse, rename) when is_list(list),
    do: Enum.map(list, &rewrite_schema(&1, parse, rename))

  defp rewrite_schema(other, _parse, _rename), do: other

  defp rewrite_ref(ref, parse, rename) do
    case parse.(ref) do
      {:name, name} -> Closure.ref(rename.(name))
      {:ref, new_ref} -> new_ref
      :keep -> ref
    end
  end

  @doc """
  The stored `document` as a document that stands on its own: every
  registry schema it reaches (through `lookup`, a name to its body) under
  `components.schemas`, its references rewritten to
  `#/components/schemas/<key>`. `key` is the name less `<namespace>/` for
  a schema under the namespace, else the whole name with `/` as `.`. A name
  `lookup` cannot find is left as a `registry:` reference and listed:
  `{document, missing}`.
  """
  @spec merge(map(), String.t(), Closure.lookup()) :: {map(), [String.t()]}
  def merge(document, namespace, lookup) do
    {document, missing, _reached} = merge_reached(document, namespace, lookup)
    {document, missing}
  end

  @doc """
  `merge/3` with the registry names it put under `components.schemas`:
  `{document, missing, reached}`, for a caller that writes the schemas
  out itself (`SourceText.merge/4`).
  """
  @spec merge_reached(map(), String.t(), Closure.lookup()) ::
          {map(), [String.t()], [String.t()]}
  def merge_reached(document, namespace, lookup) do
    {bodies, missing} = gather(ApiDefinitions.document_references(document), lookup, %{}, [])
    key = &component_key(&1, namespace)

    to_component = fn
      "registry:" <> name ->
        if Map.has_key?(bodies, name), do: {:ref, @components_prefix <> key.(name)}, else: :keep

      _ref ->
        :keep
    end

    components =
      Map.new(bodies, fn {name, body} ->
        {key.(name), rewrite_schema(body, to_component, & &1)}
      end)

    document = rewrite_document(document, to_component, & &1)

    document =
      if components == %{} do
        document
      else
        existing = get_in(document, ["components", "schemas"]) || %{}

        Map.update(
          document,
          "components",
          %{"schemas" => components},
          &Map.put(&1, "schemas", Map.merge(existing, components))
        )
      end

    {document, Enum.sort(missing), Map.keys(bodies)}
  end

  @doc "The component name `name` takes in a document of `namespace`."
  @spec component_key(String.t(), String.t()) :: String.t()
  def component_key(name, namespace) do
    case String.split(name, namespace <> "/", parts: 2) do
      ["", short] -> if String.contains?(short, "/"), do: dotted(name), else: short
      _other -> dotted(name)
    end
  end

  defp dotted(name), do: String.replace(name, "/", ".")

  defp gather([], _lookup, bodies, missing), do: {bodies, Enum.uniq(missing)}

  defp gather([name | rest], lookup, bodies, missing) do
    if Map.has_key?(bodies, name) or name in missing do
      gather(rest, lookup, bodies, missing)
    else
      case lookup.(name) do
        {:ok, body} ->
          gather(Closure.references(body) ++ rest, lookup, Map.put(bodies, name, body), missing)

        _missing ->
          gather(rest, lookup, bodies, [name | missing])
      end
    end
  end
end
