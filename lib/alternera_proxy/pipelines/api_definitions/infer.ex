defmodule AlterneraProxy.Pipelines.ApiDefinitions.Infer do
  @moduledoc """
  An OpenAPI 3.1 document inferred from recorded traffic
  (`Traffic.samples/4`), for a definition the user then reviews and saves.

  The requests under the base path (the rest are counted and left out)
  are grouped by method and an inferred path template
  (`PathInference.templates/1`); each group is an operation:

    * a path parameter per template variable, `type: integer` when every
      value seen was digits, `string` otherwise;
    * a query parameter, not required, `type: string`, per query name seen;
    * a `requestBody`, required when every request had one, and a
      response per status answered, each with a JSON schema inferred from
      the decoded bodies (`SchemaInference`), merged over the samples. A
      status whose bodies were not JSON, or that had none, has no content.

  Each schema is written under `components.schemas` and referred to from
  its operation, so that saving the document puts them into the registry
  under the definition's namespace, as an import does. Its name is the
  method and the path's literal words in Pascal case, then `Request` or
  `Response` and the status (`GetOrdersResponse200`); two operations
  whose words agree (`/` and `/root`) are numbered (`GetRoot2Response200`). No schema holds
  `enum`, `const`, `examples`, `default`, `pattern` or `format`. A schema
  inferred while some bodies were cut (recorded only in part, or larger
  than the tenant inspects, `Traffic`) says so in
  its `description`, with how many were left out; one with only cut
  bodies is `{}` with that description.
  """

  alias AlterneraProxy.Matching.PathTemplate
  alias AlterneraProxy.Pipelines.ApiDefinitions.BasePath
  alias AlterneraProxy.Pipelines.ApiDefinitions.PathInference
  alias AlterneraProxy.Pipelines.ApiDefinitions.SchemaInference
  alias AlterneraProxy.Pipelines.ApiDefinitions.Traffic

  @type summary :: %{
          requests: non_neg_integer(),
          outside_base: non_neg_integer(),
          operations: non_neg_integer(),
          schemas: non_neg_integer(),
          cut: non_neg_integer()
        }

  @doc """
  `{document, summary}` for a definition called `title` with `base_path`
  from `samples`.
  """
  @spec document(String.t(), [Traffic.sample()], String.t() | nil) :: {map(), summary()}
  def document(title, samples, base_path \\ nil) do
    {inside, outside} =
      Enum.reduce(samples, {[], 0}, fn sample, {inside, outside} ->
        case BasePath.strip(base_path, sample.path) do
          {:ok, path} -> {[%{sample | path: trim(path)} | inside], outside}
          :outside -> {inside, outside + 1}
        end
      end)

    templates = inside |> Enum.map(& &1.path) |> PathInference.templates()

    groups =
      inside
      |> Enum.group_by(&{Map.fetch!(templates, &1.path), &1.method})
      |> Enum.sort()

    stems =
      groups
      |> Enum.map(fn {{template, method}, _group} -> name_stem(method, template) end)
      |> unique_stems()

    operations =
      groups
      |> Enum.zip(stems)
      |> Enum.map(fn {{{template, method}, group}, stem} ->
        operation(template, method, stem, group, :components)
      end)

    paths =
      Enum.reduce(operations, %{}, fn op, paths ->
        Map.update(paths, op.path, %{op.method => op.body}, &Map.put(&1, op.method, op.body))
      end)

    schemas = operations |> Enum.flat_map(& &1.schemas) |> Map.new()

    document =
      %{
        "openapi" => "3.1.0",
        "info" => %{
          "title" => title,
          "version" => "1",
          "description" =>
            "Inferred from #{requests(length(inside))} recorded in the last " <>
              "#{Traffic.window_days()} days. Review it before relying on it."
        },
        "paths" => paths
      }
      |> then(
        &if(schemas == %{}, do: &1, else: Map.put(&1, "components", %{"schemas" => schemas}))
      )

    {document,
     %{
       requests: length(inside),
       outside_base: outside,
       operations: length(operations),
       schemas: map_size(schemas),
       cut: operations |> Enum.map(& &1.cut) |> Enum.sum()
     }}
  end

  @doc """
  The operation `samples` (each already matched to `template` and
  `method`, its path under the base path) give, as `document/3` writes
  one, with its schemas in place (`content.application/json.schema`)
  rather than under `components.schemas`: for an operation added to a
  document that already exists, whose schemas are registry references
  (`ApiDefinitions.AddPipeline`, a traffic group of the Drift tab).
  """
  @spec inline_operation(String.t(), String.t(), [Traffic.sample()]) :: map()
  def inline_operation(template, method, samples) do
    samples = Enum.map(samples, &%{&1 | path: trim(&1.path)})
    operation(template, method, name_stem(method, template), samples, :inline).body
  end

  defp trim("/"), do: "/"
  defp trim(path), do: String.trim_trailing(path, "/")

  # `mode`: `:components` refers to each schema under `components.schemas`
  # (`document/3`), `:inline` writes it in place (`inline_operation/3`).
  defp operation(template, method, stem, samples, mode) do
    lower = String.downcase(method)

    {request_body, request_schemas, request_cut} =
      request_body(stem <> "Request", Enum.map(samples, & &1.request), mode)

    {responses, response_schemas, response_cut} = responses(stem, samples, mode)

    parameters = path_parameters(template, samples) ++ query_parameters(samples)

    body =
      %{
        "summary" => "Inferred from #{requests(length(samples))}",
        "responses" => responses
      }
      |> put_unless_empty("parameters", parameters)
      |> then(&if(request_body, do: Map.put(&1, "requestBody", request_body), else: &1))

    %{
      path: template,
      method: lower,
      body: body,
      schemas: request_schemas ++ response_schemas,
      cut: request_cut + response_cut
    }
  end

  defp put_unless_empty(map, _key, []), do: map
  defp put_unless_empty(map, key, list), do: Map.put(map, key, list)

  defp path_parameters(template, samples) do
    values =
      Enum.reduce(samples, %{}, fn sample, acc ->
        case PathTemplate.match(sample.path, template) do
          {:ok, params} ->
            Enum.reduce(params, acc, fn {name, value}, acc ->
              Map.update(acc, name, [value], &[value | &1])
            end)

          :no_match ->
            acc
        end
      end)

    for {:param, name} <- segments(template) do
      type =
        if Enum.all?(Map.get(values, name, []), &Regex.match?(~r/\A\d+\z/, &1)),
          do: "integer",
          else: "string"

      %{"name" => name, "in" => "path", "required" => true, "schema" => %{"type" => type}}
    end
  end

  defp segments(template) do
    case PathTemplate.parse(template) do
      {:ok, segments} -> segments
      {:error, _reason} -> []
    end
  end

  defp query_parameters(samples) do
    samples
    |> Enum.flat_map(& &1.query_names)
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.map(&%{"name" => &1, "in" => "query", "schema" => %{"type" => "string"}})
  end

  defp request_body(name, bodies, mode) do
    case schema_of(bodies) do
      no_json when no_json in [:no_body, {:not_json, 0}] ->
        {nil, [], 0}

      {schema, cut} ->
        required = Enum.all?(bodies, &(&1 != :none))
        {content, schemas} = content(name, schema, mode)
        {%{"required" => required} |> Map.merge(content), schemas, cut}
    end
  end

  defp requests(1), do: "1 request"
  defp requests(count), do: "#{count} requests"

  defp responses(stem, samples, mode) do
    samples
    |> Enum.group_by(& &1.status)
    |> Enum.sort()
    |> Enum.reduce({%{}, [], 0}, fn {status, group}, {responses, schemas, cut} ->
      key = if status, do: Integer.to_string(status), else: "default"
      described = %{"description" => "Status #{key} seen in traffic"}

      case schema_of(Enum.map(group, & &1.response)) do
        :no_body ->
          {Map.put(responses, key, described), schemas, cut}

        {schema, more_cut} ->
          {content, more} = content("#{stem}Response#{status_word(status)}", schema, mode)

          {Map.put(responses, key, Map.merge(described, content)), schemas ++ more,
           cut + more_cut}
      end
    end)
  end

  defp status_word(nil), do: "Default"
  defp status_word(status), do: Integer.to_string(status)

  # A JSON body's content and its schema under `components.schemas` (or in
  # place, `:inline`), or no content when the bodies were not JSON.
  defp content(_name, :not_json, _mode), do: {%{}, []}

  defp content(_name, schema, :inline),
    do: {%{"content" => %{"application/json" => %{"schema" => schema}}}, []}

  defp content(name, schema, :components) do
    {%{
       "content" => %{
         "application/json" => %{"schema" => %{"$ref" => "#/components/schemas/" <> name}}
       }
     }, [{name, schema}]}
  end

  # The schema the bodies give, with how many were cut: `{schema, cut}`,
  # `{:not_json, 0}` when none decoded, or `:no_body` when there was none.
  defp schema_of(bodies) do
    values = for {:json, value} <- bodies, do: value
    cut = Enum.count(bodies, &(&1 == :cut))

    cond do
      values != [] -> {mark(SchemaInference.infer(values), cut), cut}
      cut > 0 -> {mark(%{}, cut), cut}
      Enum.any?(bodies, &(&1 in [:not_json, :unreadable])) -> {:not_json, 0}
      true -> :no_body
    end
  end

  defp mark(schema, 0), do: schema

  defp mark(schema, cut) do
    Map.put(
      schema,
      "description",
      "Inferred from traffic; #{cut} #{if cut == 1, do: "body was", else: "bodies were"} " <>
        "recorded only in part or too large to read, and left out."
    )
  end

  defp name_stem(method, template) do
    # A parameter reads "By" and its name (`/orders/{orderId}` gives
    # `OrdersByOrderId`), so that it differs from the path without it.
    words =
      template
      |> String.split("/", trim: true)
      |> Enum.flat_map(fn
        "{" <> param -> ["by", String.trim_trailing(param, "}")]
        literal -> String.split(literal, ~r/[^A-Za-z0-9]+/, trim: true)
      end)
      |> Enum.map_join(&upcase_first/1)

    String.capitalize(method) <> if(words == "", do: "Root", else: words)
  end

  # Two templates can give one stem (`/` and `/root`, `/foo-bar` and
  # `/foo_bar`); the later ones are numbered, so that no schema takes
  # another's name.
  defp unique_stems(stems) do
    {unique, _taken} =
      Enum.map_reduce(stems, MapSet.new(), fn stem, taken ->
        name =
          if MapSet.member?(taken, stem),
            do:
              2
              |> Stream.iterate(&(&1 + 1))
              |> Stream.map(&"#{stem}#{&1}")
              |> Enum.find(&(not MapSet.member?(taken, &1))),
            else: stem

        {name, MapSet.put(taken, name)}
      end)

    unique
  end

  defp upcase_first(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest
end
