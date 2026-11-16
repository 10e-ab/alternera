defmodule AlterneraProxy.Pipelines.ApiDefinitions.Operations do
  @moduledoc """
  The operations of a stored OpenAPI 3.1 document, as the drift report
  compares them with pipelines: one per path and method, with the facts
  a pipeline can also state.

    * `path_params`: the names of the `in: path` parameters, the path
      item's and the operation's (the operation's win by name);
    * `request_schema`: the schema of the request body's JSON content
      (`application/json` or a `+json` type), nil without one;
    * `responses`: `%{status => schema | nil}`, each status as the document
      keys it (`"200"`, `"4XX"`, `"default"`), the schema its JSON content
      gives;
    * `response_content`: `%{status => %{media type => schema | nil}}`,
      every media type each response's `content` lists, the schema as the
      document writes it (a `$ref` in it not followed), `%{}` for a
      response without content;
    * `parameters`: the `query`, `header` and `cookie` parameters, the
      path item's and the operation's, as `%{in: in, name: name}`, and
      the `query` and `header` keys of the `apiKey` security schemes the
      operation's requirements name (OpenAPI declares those there, not as
      parameters);
    * `security`: the operation's `security`, else the document's, as a
      list of requirement objects, nil when neither says;
    * `operation_id`, `summary`, `tags`.

  A `$ref` to `#/components/parameters`, `requestBodies` or `responses` is
  followed inside the document; one it cannot follow counts as absent.
  """

  @methods ~w(get put post delete options head patch trace)

  @type t :: %{
          key: String.t(),
          method: String.t(),
          path: String.t(),
          operation_id: String.t() | nil,
          summary: String.t() | nil,
          tags: [String.t()],
          path_params: [String.t()],
          request_schema: map() | nil,
          responses: %{String.t() => map() | nil},
          response_content: %{String.t() => %{String.t() => map() | nil}},
          parameters: [%{in: String.t(), name: String.t()}],
          security: [map()] | nil
        }

  @doc "The operations of `document`, sorted by path then method."
  @spec list(map()) :: [t()]
  def list(%{} = document) do
    paths = if is_map(document["paths"]), do: document["paths"], else: %{}

    paths
    |> Enum.flat_map(fn {path, item} ->
      case follow(document, item) do
        %{} = item ->
          for method <- @methods, %{} = op <- [item[method]], do: {path, item, method, op}

        _other ->
          []
      end
    end)
    |> Enum.map(fn {path, item, method, operation} ->
      %{
        key: String.upcase(method) <> " " <> path,
        method: String.upcase(method),
        path: path,
        operation_id: text(operation["operationId"]),
        summary: text(operation["summary"]),
        tags: Enum.filter(List.wrap(operation["tags"]), &is_binary/1),
        path_params: path_params(document, item, operation),
        request_schema: request_schema(document, operation["requestBody"]),
        responses: responses(document, operation["responses"]),
        response_content: response_content(document, operation["responses"]),
        parameters:
          parameters(document, item, operation) ++
            api_key_parameters(document, security(operation, document)),
        security: security(operation, document)
      }
    end)
    |> Enum.sort_by(
      &{&1.path, Enum.find_index(@methods, fn m -> m == String.downcase(&1.method) end)}
    )
  end

  def list(_document), do: []

  @doc "The HTTP methods an operation may have, lower case."
  @spec methods() :: [String.t()]
  def methods, do: @methods

  defp text(value) when is_binary(value) and value != "", do: value
  defp text(_value), do: nil

  defp path_params(document, item, operation) do
    params = List.wrap(item["parameters"]) ++ List.wrap(operation["parameters"])

    params
    |> Enum.map(&follow(document, &1))
    |> Enum.filter(&match?(%{"in" => "path", "name" => name} when is_binary(name), &1))
    |> Enum.map(& &1["name"])
    |> Enum.uniq()
  end

  defp request_schema(document, body) do
    case follow(document, body) do
      %{"content" => %{} = content} -> json_schema(content)
      _none -> nil
    end
  end

  defp responses(document, %{} = responses) do
    Map.new(responses, fn {status, response} ->
      case follow(document, response) do
        %{"content" => %{} = content} -> {to_string(status), json_schema(content)}
        _other -> {to_string(status), nil}
      end
    end)
  end

  defp responses(_document, _responses), do: %{}

  defp response_content(document, %{} = responses) do
    Map.new(responses, fn {status, response} ->
      case follow(document, response) do
        %{"content" => %{} = content} ->
          {to_string(status),
           Map.new(content, fn {type, media} ->
             {to_string(type), if(is_map(media) and is_map(media["schema"]), do: media["schema"])}
           end)}

        _other ->
          {to_string(status), %{}}
      end
    end)
  end

  defp response_content(_document, _responses), do: %{}

  @places ~w(query header cookie)

  # The operation's win by place and name, as OpenAPI says.
  defp parameters(document, item, operation) do
    (List.wrap(item["parameters"]) ++ List.wrap(operation["parameters"]))
    |> Enum.map(&follow(document, &1))
    |> Enum.filter(
      &match?(%{"in" => place, "name" => name} when place in @places and is_binary(name), &1)
    )
    |> Enum.map(&%{in: &1["in"], name: &1["name"]})
    |> Enum.uniq_by(&{&1.in, parameter_key(&1)})
  end

  defp api_key_parameters(document, requirements) when is_list(requirements) do
    schemes =
      case document do
        %{"components" => %{"securitySchemes" => %{} = schemes}} -> schemes
        _other -> %{}
      end

    for %{} = requirement <- requirements,
        name <- Map.keys(requirement),
        %{"type" => "apiKey", "in" => place, "name" => key} <- [follow(document, schemes[name])],
        place in ["query", "header"] and is_binary(key),
        uniq: true,
        do: %{in: place, name: key}
  end

  defp api_key_parameters(_document, _requirements), do: []

  # A header's name is matched in any case.
  defp parameter_key(%{in: "header", name: name}), do: String.downcase(name)
  defp parameter_key(%{name: name}), do: name

  defp json_schema(content) do
    content
    |> Enum.sort_by(fn {type, _media} -> if type == "application/json", do: 0, else: 1 end)
    |> Enum.find_value(fn {type, media} ->
      if json_type?(type) and is_map(media) and is_map(media["schema"]), do: media["schema"]
    end)
  end

  @doc "Whether a media type is JSON: `application/json` or a `+json` type."
  @spec json_type?(String.t()) :: boolean()
  def json_type?(type) when is_binary(type) do
    base = type |> String.split(";") |> hd() |> String.trim() |> String.downcase()
    base == "application/json" or String.ends_with?(base, "+json")
  end

  defp security(%{"security" => security}, _document) when is_list(security), do: security
  defp security(_operation, %{"security" => security}) when is_list(security), do: security
  defp security(_operation, _document), do: nil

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
