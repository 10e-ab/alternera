defmodule AlterneraProxy.Pipelines.ApiDefinitions.ExampleFit do
  @moduledoc """
  Whether an example's values fit the schemas its operation states at
  their places: each path, query and header parameter's schema, the
  request body's for its media type, and each response's body and headers
  for its status and media type. The schemas are the definition compiled
  as a Validate API step reads it (`ApiDefinitions.Compile`), checked with
  the code the drift report uses (`Plugin.Provisional.JsonSchema`).

  A misfit is a warning, never a save refusal: OpenAPI does not require an
  example to fit, and a schema change must not wait on its examples. It is
  worked out when read and never stored, so a schema save shows at once.
  Only values are checked: a `serializedValue` (text as sent) and an
  `externalValue` are not, nor a part whose schema the definition does not
  give. A response status matches as OpenAPI's do (`404`, then `4XX`, then
  `default`). Pure.
  """

  require Logger

  alias AlterneraProxy.Pipelines.ApiDefinitions.Examples
  alias AlterneraProxy.Plugin.Provisional.JsonSchema

  @type misfit :: %{at: String.t(), path: String.t(), message: String.t()}

  @doc """
  The misfits of `example` (`%{operation:, body:}`) against `compiled`
  (`Compile.compile/2`'s map), by place: `[]` when every value it holds
  fits, or when `compiled` has no such operation (a detached example says
  so itself).
  """
  @spec check(map(), %{operation: String.t(), body: map()}) :: [misfit()]
  def check(%{"operations" => operations}, %{operation: operation, body: body}) do
    with [method, path] <- String.split(operation, " ", parts: 2),
         %{} = op <- Enum.find(operations, &(&1["method"] == method and &1["path"] == path)) do
      request = map_or_empty(body["request"])

      parameter_misfits(op, request) ++
        body_misfits(op["request_body"], request["body"]) ++
        Enum.flat_map(List.wrap(body["responses"]), &response_misfits(op["responses"], &1))
    else
      _missing -> []
    end
  end

  def check(_compiled, _example), do: []

  defp parameter_misfits(op, request) do
    for {section, in_} <- [
          {"path", "path"},
          {"query", "query"},
          {"headers", "header"},
          {"cookies", "cookie"}
        ],
        {name, value} <- Enum.sort(map_or_empty(request[section])),
        %{"schema" => %{} = schema} <- [declared(op["parameters"], in_, name)],
        {:ok, value} <- [value(value, :short)],
        misfit <- misfits(schema, value, "#{in_} parameter #{name}"),
        do: misfit
  end

  defp declared(parameters, "header", name),
    do:
      Enum.find(List.wrap(parameters), fn p ->
        p["in"] == "header" and is_binary(p["name"]) and
          String.downcase(p["name"]) == String.downcase(name)
      end)

  defp declared(parameters, in_, name),
    do: Enum.find(List.wrap(parameters), &(&1["in"] == in_ and &1["name"] == name))

  defp body_misfits(%{"content" => %{} = content}, %{"mediaType" => media_type} = example) do
    with %{} = schema <- Map.get(content, media_type),
         {:ok, value} <- value(example, :object) do
      misfits(schema, value, "the request body (#{media_type})")
    else
      _none -> []
    end
  end

  defp body_misfits(_request_body, _example), do: []

  defp response_misfits(%{} = responses, %{"status" => status} = entry) do
    status = to_string(status)

    case response_for(responses, status) do
      %{} = response ->
        content_misfits(response, status, entry) ++ header_misfits(response, status, entry)

      nil ->
        []
    end
  end

  defp response_misfits(_responses, _entry), do: []

  @doc """
  The response `responses` (an operation's, by status) states for
  `status`, as OpenAPI picks one: the exact status, else its range (`4XX`,
  or `4xx` as some documents write it), else `default`; nil for none.
  """
  @spec response_for(map(), String.t()) :: map() | nil
  def response_for(responses, status) when is_map(responses) do
    # OpenAPI writes a range `4XX`; a document may write it `4xx`.
    range = String.slice(status, 0, 1) <> "XX"

    responses[status] || responses[range] || responses[String.downcase(range)] ||
      responses["default"]
  end

  defp content_misfits(response, status, %{"mediaType" => media_type} = entry)
       when is_binary(media_type) do
    with %{} = schema <- Map.get(response["content"] || %{}, media_type),
         {:ok, value} <- value(entry, :object) do
      misfits(schema, value, "response #{status} (#{media_type})")
    else
      _none -> []
    end
  end

  defp content_misfits(_response, _status, _entry), do: []

  defp header_misfits(response, status, entry) do
    for {name, value} <- Enum.sort(map_or_empty(entry["headers"])),
        %{"schema" => %{} = schema} <-
          [
            Enum.find(List.wrap(response["headers"]), fn header ->
              is_binary(header["name"]) and
                String.downcase(header["name"]) == String.downcase(name)
            end)
          ],
        {:ok, value} <- [value(value, :short)],
        misfit <- misfits(schema, value, "header #{name} of response #{status}"),
        do: misfit
  end

  # The value an Example Object holds: `dataValue`, else `value`. A
  # parameter's or header's may be written short, as the value itself: an
  # object too, when it has none of an Example Object's fields.
  defp value(%{"dataValue" => value}, _form), do: {:ok, value}
  defp value(%{"value" => value}, _form), do: {:ok, value}

  defp value(%{} = object, :short) do
    if Examples.example_object?(object), do: :none, else: {:ok, object}
  end

  defp value(%{} = _object, _form), do: :none
  defp value(value, :short), do: {:ok, value}

  defp misfits(schema, value, at) do
    case JsonSchema.run(schema, value) do
      :ok ->
        []

      {:error, errors} ->
        Enum.map(errors, &%{at: at, path: &1.path, message: &1.message})

      {:invalid_schema, reason} ->
        # The fit is worked out on every read and shows this as a misfit, so
        # a warning here would repeat on every list render.
        Logger.debug("A schema of an API definition does not build (#{at}): #{reason}")
        [%{at: at, path: "$", message: "the schema does not build: #{reason}"}]
    end
  end

  defp map_or_empty(%{} = map), do: map
  defp map_or_empty(_other), do: %{}
end
