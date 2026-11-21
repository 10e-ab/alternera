defmodule AlterneraProxy.Pipelines.ApiDefinitions.Compile do
  @moduledoc """
  An API definition as a step checks requests and responses against it
  (a plugin settings field marked `api_definition: true`,
  `AlterneraProxy.Plugin.schema_field`): its operations with the
  parameters, request body and responses each states, every schema
  self-contained, so the step looks nothing up while it runs.

  For each operation of the document (`Operations.methods/0` under each
  path item):

    * `parameters`: the path item's and the operation's (the operation's
      win by `in` and `name`), in `path`, `query`, `header` or `cookie`; a
      header named `Accept`, `Content-Type` or `Authorization` is left
      out, as OpenAPI says it is ignored. `style` and `explode` take
      OpenAPI's defaults (`simple` for a path or a header, `form` and
      explode for a query or a cookie). A parameter that gives its
      schema under `content` instead of `schema` takes that media type's,
      and names the media type as its `content`;
    * `request_body`: nil, or whether it is required and its `content`,
      media type to schema;
    * `responses`: each status as the document keys it, with its `content`
      and its `headers` (name, required, schema, `explode`, and `content`
      as a parameter's; `Content-Type` left out).

  A body's schema is as its direction sees it (`ReadWriteOnly`): a
  request body's `required` names no `readOnly` property, a response's
  no `writeOnly` one.

  A `$ref` to `#/components/parameters`, `requestBodies`, `responses` or
  `headers` is followed inside the document. In a schema, a `$ref` to
  `#/components/schemas/<name>` is rewritten to the same schema embedded
  under the root's `$defs` as `openapi:<name>` (only the ones the schema
  reaches), and a `registry:` reference is resolved to the tenant's stored
  schema (`SchemaRegistry.Closure`). A schema without `$schema` is given
  2020-12, OpenAPI 3.1's dialect.

  Pure, apart from the `lookup` the caller hands in for the registry.
  """

  alias AlterneraProxy.Pipelines.ApiDefinitions.Operations
  alias AlterneraProxy.Pipelines.ApiDefinitions.ReadWriteOnly
  alias AlterneraProxy.Pipelines.SchemaRegistry.Closure

  @draft_2020_12 "https://json-schema.org/draft/2020-12/schema"
  @draft_07 "http://json-schema.org/draft-07/schema"
  @component_ref "#/components/schemas/"
  @embedded "openapi:"
  @ignored_headers ~w(accept content-type authorization)

  @doc """
  The definition `name` at `revision` with `document` and `base_path`, as
  the step reads it (`version`, when given, the release it was read
  from): `{:ok, compiled}` or `{:error, reason}` (a schema
  that refers to a component or a registry schema there is none of).
  """
  @spec compile(map(), Closure.lookup()) :: {:ok, map()} | {:error, String.t()}
  def compile(
        %{name: name, revision: revision, base_path: base_path, document: document} = definition,
        lookup
      )
      when is_map(document) do
    paths = if is_map(document["paths"]), do: document["paths"], else: %{}

    paths
    |> Enum.sort()
    |> Enum.flat_map(fn {path, item} ->
      case follow(document, item) do
        %{} = item ->
          for method <- Operations.methods(),
              %{} = op <- [item[method]],
              do: {path, item, method, op}

        _other ->
          []
      end
    end)
    |> Enum.reduce_while({:ok, []}, fn {path, item, method, op}, {:ok, acc} ->
      case operation(document, path, item, method, op, lookup) do
        {:ok, operation} ->
          {:cont, {:ok, [operation | acc]}}

        {:error, reason} ->
          {:halt, {:error, "#{String.upcase(method)} #{path}: #{reason}"}}
      end
    end)
    |> case do
      {:ok, operations} ->
        {:ok,
         %{
           "name" => name,
           "revision" => revision,
           "version" => Map.get(definition, :version),
           "base_path" => base_path,
           "operations" => Enum.reverse(operations)
         }}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def compile(%{name: name}, _lookup),
    do: {:error, "API definition #{name} has no document"}

  defp operation(document, path, item, method, op, lookup) do
    with {:ok, parameters} <- parameters(document, item, op, lookup),
         {:ok, body} <- request_body(document, op["requestBody"], lookup),
         {:ok, responses} <- responses(document, op["responses"], lookup) do
      {:ok,
       %{
         "method" => String.upcase(method),
         "path" => path,
         "parameters" => parameters,
         "request_body" => body,
         "responses" => responses
       }}
    end
  end

  # ---- Parameters -----------------------------------------------------------------

  defp parameters(document, item, op, lookup) do
    (List.wrap(item["parameters"]) ++ List.wrap(op["parameters"]))
    |> Enum.map(&follow(document, &1))
    |> Enum.filter(&checked_parameter?/1)
    # The operation's come last and win by place and name.
    |> Enum.reverse()
    |> Enum.uniq_by(&{&1["in"], key_name(&1)})
    |> Enum.reverse()
    |> collect(fn parameter ->
      with {:ok, schema, media_type} <- parameter_schema(document, parameter, lookup) do
        {:ok,
         %{
           "name" => parameter["name"],
           "in" => parameter["in"],
           "required" => parameter["required"] == true or parameter["in"] == "path",
           "schema" => schema,
           "style" => parameter["style"] || default_style(parameter["in"]),
           "explode" => explode(parameter)
         }
         |> put_content_type(media_type)}
      end
    end)
  end

  defp checked_parameter?(%{"in" => place, "name" => name})
       when place in ["path", "query", "cookie"] and is_binary(name),
       do: true

  defp checked_parameter?(%{"in" => "header", "name" => name}) when is_binary(name),
    do: String.downcase(name) not in @ignored_headers

  defp checked_parameter?(_other), do: false

  # Header names are compared without case.
  defp key_name(%{"in" => "header", "name" => name}), do: String.downcase(name)
  defp key_name(%{"name" => name}), do: name

  # `{:ok, schema, media_type}`: a parameter's or a header's schema, and
  # the media type it came from when it gives it under `content` (nil
  # under `schema`, or with none).
  defp parameter_schema(document, %{"schema" => %{} = schema}, lookup) do
    with {:ok, compiled} <- schema(document, schema, lookup), do: {:ok, compiled, nil}
  end

  defp parameter_schema(document, %{"content" => %{} = content}, lookup) do
    case Enum.find(Enum.sort(content), fn {_type, media} -> is_map(media["schema"]) end) do
      {type, media} ->
        with {:ok, compiled} <- schema(document, media["schema"], lookup),
             do: {:ok, compiled, type}

      nil ->
        {:ok, nil, nil}
    end
  end

  defp parameter_schema(_document, _parameter, _lookup), do: {:ok, nil, nil}

  # A parameter or header given by `content` names the media type its
  # schema came from: its value is that media type's text, not a style's.
  defp put_content_type(compiled, nil), do: compiled
  defp put_content_type(compiled, media_type), do: Map.put(compiled, "content", media_type)

  defp default_style(place) when place in ["query", "cookie"], do: "form"
  defp default_style(_place), do: "simple"

  defp explode(%{"explode" => explode}) when is_boolean(explode), do: explode
  defp explode(parameter), do: (parameter["style"] || default_style(parameter["in"])) == "form"

  # ---- Bodies -----------------------------------------------------------------------

  defp request_body(document, body, lookup) do
    case follow(document, body) do
      %{} = body ->
        with {:ok, content} <- content(document, body["content"], lookup, :request) do
          {:ok, %{"required" => body["required"] == true, "content" => content}}
        end

      _none ->
        {:ok, nil}
    end
  end

  defp responses(document, %{} = responses, lookup) do
    responses
    |> Enum.sort()
    |> collect(fn {status, response} ->
      case follow(document, response) do
        %{} = response ->
          with {:ok, content} <- content(document, response["content"], lookup, :response),
               {:ok, headers} <- response_headers(document, response["headers"], lookup) do
            {:ok, {to_string(status), %{"content" => content, "headers" => headers}}}
          end

        _missing ->
          {:ok, {to_string(status), %{"content" => %{}, "headers" => []}}}
      end
    end)
    |> case do
      {:ok, pairs} -> {:ok, Map.new(pairs)}
      error -> error
    end
  end

  defp responses(_document, _responses, _lookup), do: {:ok, %{}}

  # A body's schemas, each as its direction sees it (`ReadWriteOnly`).
  defp content(document, %{} = content, lookup, direction) do
    content
    |> Enum.sort()
    |> collect(fn
      {type, %{"schema" => %{} = schema}} ->
        with {:ok, schema} <- schema(document, schema, lookup),
             do: {:ok, {type, ReadWriteOnly.for_direction(schema, direction)}}

      {type, _media} ->
        {:ok, {type, nil}}
    end)
    |> case do
      {:ok, pairs} -> {:ok, Map.new(pairs)}
      error -> error
    end
  end

  defp content(_document, _content, _lookup, _direction), do: {:ok, %{}}

  defp response_headers(document, %{} = headers, lookup) do
    headers
    |> Enum.sort()
    |> Enum.reject(fn {name, _header} -> String.downcase(to_string(name)) == "content-type" end)
    |> collect(fn {name, header} ->
      header = follow(document, header) || %{}

      with {:ok, schema, media_type} <- parameter_schema(document, header, lookup) do
        {:ok,
         %{
           "name" => to_string(name),
           "required" => header["required"] == true,
           "schema" => schema,
           "explode" => header["explode"] == true
         }
         |> put_content_type(media_type)}
      end
    end)
  end

  defp response_headers(_document, _headers, _lookup), do: {:ok, []}

  # ---- Schemas ----------------------------------------------------------------------

  @doc """
  `schema` from `document` made self-contained (see the moduledoc):
  `{:ok, schema}` or `{:error, reason}`.
  """
  @spec schema(map(), map(), Closure.lookup()) :: {:ok, map()} | {:error, String.t()}
  def schema(document, schema, lookup) when is_map(schema) do
    root =
      if Map.has_key?(schema, "$schema"),
        do: schema,
        else: Map.put(schema, "$schema", @draft_2020_12)

    key = defs_key(root)

    with {:ok, names} <- reach(document, components(schema), MapSet.new()) do
      embedded =
        Map.new(names, fn name ->
          {@embedded <> name, rewrite(document["components"]["schemas"][name], key)}
        end)

      root =
        root
        |> rewrite(key)
        |> embed(key, embedded)

      Closure.resolve(root, lookup)
    end
  end

  defp defs_key(%{"$schema" => uri}) when is_binary(uri) do
    if String.trim_trailing(String.replace_prefix(uri, "https://", "http://"), "#") == @draft_07,
      do: "definitions",
      else: "$defs"
  end

  defp embed(root, _key, embedded) when map_size(embedded) == 0, do: root

  defp embed(root, key, embedded) do
    Map.update(root, key, embedded, fn
      existing when is_map(existing) -> Map.merge(existing, embedded)
      _other -> embedded
    end)
  end

  # Every component name reached from the ones found, transitively.
  defp reach(_document, [], found), do: {:ok, MapSet.to_list(found)}

  defp reach(document, [name | rest], found) do
    cond do
      MapSet.member?(found, name) ->
        reach(document, rest, found)

      is_map(get_in(document, ["components", "schemas", name])) ->
        body = document["components"]["schemas"][name]
        reach(document, components(body) ++ rest, MapSet.put(found, name))

      true ->
        {:error, "a schema refers to #{@component_ref}#{name}, which the document does not have"}
    end
  end

  # The component names `value` refers to directly.
  defp components(%{"$ref" => @component_ref <> rest} = map) do
    [component_name(rest) | components(Map.delete(map, "$ref"))]
  end

  defp components(%{} = map), do: Enum.flat_map(map, fn {_key, value} -> components(value) end)
  defp components(list) when is_list(list), do: Enum.flat_map(list, &components/1)
  defp components(_value), do: []

  defp component_name(rest), do: rest |> String.split("/") |> hd() |> unescape()

  defp rewrite(%{"$ref" => @component_ref <> rest} = map, key) do
    map
    |> Map.delete("$ref")
    |> rewrite(key)
    |> Map.put("$ref", "#/#{key}/#{@embedded}#{rest}")
  end

  defp rewrite(%{} = map, key), do: Map.new(map, fn {k, v} -> {k, rewrite(v, key)} end)
  defp rewrite(list, key) when is_list(list), do: Enum.map(list, &rewrite(&1, key))
  defp rewrite(value, _key), do: value

  # ---- Helpers ----------------------------------------------------------------------

  defp collect(items, fun) do
    items
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, values} -> {:ok, Enum.reverse(values)}
      error -> error
    end
  end

  # A `$ref` into the document (`#/...`), followed once; anything else as it is.
  defp follow(document, %{"$ref" => "#/" <> pointer}) do
    keys = pointer |> String.split("/") |> Enum.map(&unescape/1)

    case get_in(document, keys) do
      %{} = target -> target
      _missing -> nil
    end
  end

  defp follow(_document, value), do: value

  defp unescape(segment),
    do: segment |> String.replace("~1", "/") |> String.replace("~0", "~")
end
