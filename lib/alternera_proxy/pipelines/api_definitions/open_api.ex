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
      schemas, to `registry:<namespace>/X`; a schema's pointers into
      itself (`#/components/schemas/X/$defs/Y`) become its own again
      (`#/$defs/Y`).
    * `merge/3` is the way back: the stored document with every registry
      schema it reaches put under `components.schemas` and its references
      rewritten to them, so the result stands on its own. A schema under
      the definition's namespace keeps its short name; one from elsewhere
      in the registry takes its whole name with `/` as `.`. A schema's
      own pointers (`#/$defs/Y`) take its component's path in front
      (`own_ref_prefix/2`), so they do not depend on how a reader
      resolves a pointer inside a component.

  Schema objects are found where OpenAPI puts them: `components.schemas`,
  every `schema` key (parameters, media types, headers) and, inside a
  schema, the subschema keywords of JSON Schema 2020-12.
  """

  alias AlterneraProxy.Pipelines.ApiDefinitions
  alias AlterneraProxy.Pipelines.ApiDefinitions.DocumentRefs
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
  A reference into another schema (`#/components/schemas/X/properties/y`)
  is left as it is; one from X into itself becomes X's own (`#/…`).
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
        own = @components_prefix <> pointer_token(name)

        body =
          body
          |> rewrite_schema(&component_to_own(&1, own), & &1)
          |> rewrite_schema(&to_registry/1, rename)

        {rename.(name), body}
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
  # document: at the schema positions `DocumentRefs` reads references at,
  # so what counts as a reference there is what is rewritten here.
  defp rewrite_document(document, parse, rename) do
    {document, nil} =
      DocumentRefs.map_reduce_schemas(document, nil, fn
        {:schema, schema}, nil -> {rewrite_schema(schema, parse, rename), nil}
        {:misplaced, _kind, _name}, nil -> {nil, nil}
      end)

    document
  end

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

    # Own pointers first: the registry references rewritten after them
    # start with `#/` too.
    components =
      Map.new(bodies, fn {name, body} ->
        component = key.(name)

        body =
          case own_ref_prefix(body, component) do
            nil -> body
            prefix -> rewrite_schema(body, &own_to_component(&1, prefix), & &1)
          end

        {component, rewrite_schema(body, to_component, & &1)}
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

  @doc """
  The pointer a registry schema's own references (`#`, `#/$defs/X`) take
  in front once the schema sits under `components.schemas` as
  `component`: `#/components/schemas/<component>`. Written as they are,
  they would be read from the document's root, where there is no
  `$defs`. nil for a schema with an `$id` below its root: a pointer
  there may be relative to that embedded resource instead, so its
  references are left as written.
  """
  @spec own_ref_prefix(map(), String.t()) :: String.t() | nil
  def own_ref_prefix(body, component) do
    if embedded_id?(body, true),
      do: nil,
      else: @components_prefix <> pointer_token(component)
  end

  # A pointer already into `#/components/` names another component (one
  # `split/2` left as written, as it has no registry name): it is read
  # from the document's root as it is.
  defp own_to_component("#/components/" <> _rest, _prefix), do: :keep
  defp own_to_component("#", prefix), do: {:ref, prefix}
  defp own_to_component("#/" <> rest, prefix), do: {:ref, prefix <> "/" <> rest}
  defp own_to_component(_ref, _prefix), do: :keep

  # `split/2`'s way back: a component's pointers into itself become its
  # own again.
  defp component_to_own(ref, prefix) do
    cond do
      ref == prefix ->
        {:ref, "#"}

      String.starts_with?(ref, prefix <> "/") ->
        {:ref, "#" <> String.replace_prefix(ref, prefix, "")}

      true ->
        :keep
    end
  end

  # JSON Pointer (RFC 6901): `~` and `/` in a name are escaped.
  defp pointer_token(name), do: name |> String.replace("~", "~0") |> String.replace("/", "~1")

  defp embedded_id?(%{} = schema, root?) do
    (not root? and Map.has_key?(schema, "$id")) or
      Enum.any?(schema, fn
        {key, _value} when key in @data_keywords ->
          false

        {key, named} when key in @named_keywords and is_map(named) ->
          Enum.any?(named, fn {_name, value} -> embedded_id?(value, false) end)

        {_key, value} ->
          embedded_id?(value, false)
      end)
  end

  defp embedded_id?(list, _root?) when is_list(list),
    do: Enum.any?(list, &embedded_id?(&1, false))

  defp embedded_id?(_other, _root?), do: false

  @doc """
  `document` with each server given as a path (`/v1`, as a base path is
  written) named on `hosts` instead: one `https://<host>/v1` per host, in
  the document's `servers` and in each path's and operation's. A wildcard
  host (`*.example.com`) names no host and is left out; with none left,
  or a server that names its own host, the server stays as written.
  """
  @spec with_hosts(map(), [String.t()]) :: map()
  def with_hosts(document, hosts) when is_map(document) do
    case Enum.reject(hosts, &String.contains?(&1, "*")) do
      [] ->
        document

      hosts ->
        document = hosted_servers(document, hosts)

        case document["paths"] do
          %{} = paths ->
            paths = Map.new(paths, fn {path, item} -> {path, hosted_path_item(item, hosts)} end)
            Map.put(document, "paths", paths)

          _none ->
            document
        end
    end
  end

  @http_methods ~w(get put post delete options head patch trace)

  defp hosted_path_item(%{} = item, hosts) do
    item
    |> hosted_servers(hosts)
    |> Map.new(fn
      {method, %{} = operation} when method in @http_methods ->
        {method, hosted_servers(operation, hosts)}

      entry ->
        entry
    end)
  end

  defp hosted_path_item(other, _hosts), do: other

  defp hosted_servers(%{"servers" => servers} = object, hosts) when is_list(servers) do
    Map.put(object, "servers", Enum.flat_map(servers, &hosted_server(&1, hosts)))
  end

  defp hosted_servers(object, _hosts), do: object

  defp hosted_server(%{"url" => "/" <> rest} = server, hosts) do
    if String.starts_with?(rest, "/"),
      do: [server],
      else: Enum.map(hosts, &Map.put(server, "url", "https://" <> &1 <> "/" <> rest))
  end

  defp hosted_server(server, _hosts), do: [server]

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
