defmodule AlterneraProxy.Pipelines.ApiDefinitions.AddPipeline do
  @moduledoc """
  A pipeline's operations added to an API definition's document, the way
  Generate writes them (`ApiDefinitions.Generate.shape/2` and
  `Generate.operation/1`): an operation per OpenAPI method of its method
  condition, at its `template` path without the definition's base path,
  with its name, description, path parameters and the bodies its Validate
  JSON steps check (`ApiDefinitions.Contract.of/1`).

  The facts are the pipeline's own, not the ones of the pipeline that
  answers in the end: the user picked this one.

  `check/4` says whether there is anything to add; `source/3` gives the
  definition's YAML text with the operations added
  (`ApiDefinitions.SourceText.add_operations/3`), for the user to save.
  Nothing is saved here.

  `source/4` takes recorded requests too (`Traffic.samples/4`, read by
  the caller within its masking access) and fills each added operation
  from the ones its method and template match (`fill/2`, over
  `Infer.inline_operation/3`): what the pipeline states wins, and the
  traffic adds what it leaves out, without body schemas. The responses: a
  pipeline without a response contract states only a placeholder
  `default`, which the statuses seen replace; otherwise each status seen
  that the pipeline does not list is added, and a status it lists without
  content takes the traffic's content types. The query names seen are
  added as parameters, and the request body's content types when the
  pipeline states none. A schema is left to the pipeline's Validate JSON:
  one the traffic inferred and the pipeline does not check would be drift
  as soon as it is saved. The Drift tab's Add to the definition uses it;
  the MCP tool, which reads no traffic, does not. `traffic_source/5`, for
  requests no pipeline answers, keeps the inferred schemas.
  """

  require Logger

  alias AlterneraProxy.Matching.PathTemplate
  alias AlterneraProxy.Pipelines.ApiDefinitions
  alias AlterneraProxy.Pipelines.ApiDefinitions.BasePath
  alias AlterneraProxy.Pipelines.ApiDefinitions.Contract
  alias AlterneraProxy.Pipelines.ApiDefinitions.Drift
  alias AlterneraProxy.Pipelines.ApiDefinitions.Generate
  alias AlterneraProxy.Pipelines.ApiDefinitions.Infer
  alias AlterneraProxy.Pipelines.ApiDefinitions.SourceText
  alias AlterneraProxy.Pipelines.Private
  alias AlterneraProxy.Pipelines.YamlSource

  @log "[ApiDefinitions.AddPipeline]"

  @typedoc "An operation to add: its path in the document, its method in lower case, its object."
  @type addition :: {String.t(), String.t(), map()}

  @doc """
  The operations `pipeline` (with its `contract`) would add to `document`
  of a definition over `hosts` under `base_path`: `{:ok, additions}` or
  `{:skip, reason}` (private, not under the hosts or the base path, no
  template or method, or every operation already in the document).
  """
  @spec check(map(), map(), Contract.t(), {[String.t()], String.t() | nil}) ::
          {:ok, [addition()]} | {:skip, String.t()}
  def check(document, pipeline, contract, {hosts, base_path}) do
    cond do
      Private.private?(pipeline) ->
        {:skip, "it is private"}

      not Drift.under?(pipeline, hosts) ->
        {:skip, "it does not answer the definition's hosts"}

      not BasePath.under?(pipeline, base_path) ->
        {:skip, "its path is not under #{base_path}"}

      true ->
        additions(document, contract, base_path)
    end
  end

  defp additions(document, contract, base_path) do
    with {:ok, paths} <- paths(document),
         {:ok, methods, template} <- Generate.shape(contract, base_path) do
      # A path the document writes with other parameter names is the
      # same path: OpenAPI allows one of them, so the operation goes
      # under the document's, its parameters renamed to match.
      path = Enum.find(Map.keys(paths), template, &(shape(&1) == shape(template)))
      described = Map.get(paths, path) || %{}
      operation = contract |> Generate.operation() |> rename_parameters(template, path)

      case for(m <- methods, not has_method?(described, m), do: m) do
        [] ->
          {:skip, "the document already has #{Enum.join(methods, ", ")} #{path}"}

        new ->
          {:ok, for(m <- new, do: {path, String.downcase(m), operation})}
      end
    end
  end

  defp paths(document) when is_map(document) do
    case Map.get(document, "paths") do
      nil -> {:ok, %{}}
      %{} = paths -> {:ok, paths}
      _other -> {:skip, "the document's paths is not a map; fix it first"}
    end
  end

  defp paths(_document), do: {:skip, "the document is not a map; fix it first"}

  defp has_method?(%{} = item, method), do: Map.has_key?(item, String.downcase(method))
  defp has_method?(_item, _method), do: false

  # A path with every `{name}` as `{}`: two paths of the same shape are
  # one path to OpenAPI.
  defp shape(path), do: Regex.replace(~r/\{[^}]*\}/, path, "{}")

  defp names(path),
    do: Regex.scan(~r/\{([^}]*)\}/, path, capture: :all_but_first) |> List.flatten()

  defp rename_parameters(operation, same, same), do: operation

  defp rename_parameters(operation, template, path) do
    renames = Map.new(Enum.zip(names(template), names(path)))

    case operation do
      %{"parameters" => parameters} ->
        renamed =
          Enum.map(parameters, fn
            %{"in" => "path", "name" => name} = parameter ->
              %{parameter | "name" => Map.get(renames, name, name)}

            parameter ->
              parameter
          end)

        %{operation | "parameters" => renamed}

      _none ->
        operation
    end
  end

  @doc """
  `text` (`definition`'s YAML, as saved or as the editor holds it) with
  `pipeline`'s operations added: `{:ok, text, keys}` (`keys` as
  `"GET /orders"`) or `{:error, reason}`.
  """
  @spec source(map(), map(), String.t()) ::
          {:ok, String.t(), [String.t()]} | {:error, String.t()}
  def source(definition, pipeline, text) do
    with {:ok, text, keys, _used} <- source(definition, pipeline, text, []) do
      {:ok, text, keys}
    end
  end

  @doc """
  As `source/3`, each added operation filled from `samples` (see the
  moduledoc): `{:ok, text, keys, used}`, `used` how many recorded requests
  went into them.
  """
  @spec source(map(), map(), String.t(), [map()]) ::
          {:ok, String.t(), [String.t()], non_neg_integer()} | {:error, String.t()}
  def source(definition, pipeline, text, samples) do
    with {:ok, document} <- document(definition, text),
         {:ok, hosts} <- hosts(definition),
         {:ok, additions} <-
           added(check(document, pipeline, Contract.of(pipeline), {hosts, definition.base_path})) do
      {additions, used} = fill(additions, matching(samples, definition.base_path))
      text = SourceText.add_operations(text, document, additions)

      {:ok, text, for({path, method, _op} <- additions, do: String.upcase(method) <> " " <> path),
       used}
    end
  end

  @doc """
  `text` with the operation inferred from the recorded requests of
  `method` that `template` matches (a group of the traffic check's
  requests no operation matches, and no pipeline the definition leaves
  out answers), its schemas in place (`Infer.inline_operation/3`):
  `{:ok, text, keys, used}` or `{:error, reason}`. A path of the same
  shape the document already writes takes it, its parameters renamed.
  """
  @spec traffic_source(map(), String.t(), String.t(), String.t(), [map()]) ::
          {:ok, String.t(), [String.t()], non_neg_integer()} | {:error, String.t()}
  def traffic_source(definition, text, method, template, samples) do
    method = String.upcase(method)

    with {:ok, document} <- document(definition, text),
         {:ok, paths} <- added(paths(document)),
         seen when seen != [] <-
           definition.base_path
           |> then(&matching(samples, &1))
           |> Enum.filter(&(&1.method == method and matches?(&1, template))) do
      path = Enum.find(Map.keys(paths), template, &(shape(&1) == shape(template)))

      if has_method?(Map.get(paths, path) || %{}, method) do
        {:error, "the document already has #{method} #{path}"}
      else
        operation =
          template
          |> Infer.inline_operation(method, seen)
          |> rename_parameters(template, path)

        text =
          SourceText.add_operations(text, document, [{path, String.downcase(method), operation}])

        {:ok, text, ["#{method} #{path}"], length(seen)}
      end
    else
      [] -> {:error, "no recorded request matches #{method} #{template} now"}
      {:error, reason} -> {:error, reason}
    end
  end

  # The samples under the base path, their paths without it.
  defp matching(samples, base_path) do
    for sample <- samples,
        {:ok, path} <- [BasePath.strip(base_path, sample.path)],
        do: %{sample | path: path}
  end

  @doc false
  # Each addition filled from the samples its method and path template
  # match: `{additions, used}`.
  def fill(additions, samples) do
    Enum.map_reduce(additions, 0, fn {path, method, operation}, used ->
      case Enum.filter(samples, &(String.downcase(&1.method) == method and matches?(&1, path))) do
        [] ->
          {{path, method, operation}, used}

        seen ->
          traffic = Infer.inline_operation(path, method, seen)
          {{path, method, merge(operation, traffic)}, used + length(seen)}
      end
    end)
  end

  defp matches?(sample, template) do
    trimmed = if sample.path == "/", do: "/", else: String.trim_trailing(sample.path, "/")
    PathTemplate.match(trimmed, template) != :no_match
  end

  # What the pipeline states wins; the traffic fills what it leaves out,
  # without a schema: a body schema the pipeline's Validate JSON does not
  # check would be drift (`Drift`: Only in the definition, or Differs from
  # a by-status check) the moment it is saved.
  defp merge(operation, traffic) do
    operation
    |> Map.put("responses", merge_responses(operation["responses"], traffic["responses"]))
    |> merge_query(traffic["parameters"] || [])
    |> then(fn op ->
      if is_nil(op["requestBody"]) and traffic["requestBody"],
        do: Map.put(op, "requestBody", without_schemas(traffic["requestBody"])),
        else: op
    end)
  end

  defp merge_responses(stated, nil), do: stated
  defp merge_responses(stated, seen) when map_size(seen) == 0, do: stated

  defp merge_responses(stated, seen) do
    seen = Map.new(seen, fn {status, response} -> {status, without_schemas(response)} end)

    if placeholder?(stated),
      do: seen,
      else:
        Map.merge(seen, stated, fn _status, from_traffic, from_pipeline ->
          if Map.has_key?(from_pipeline, "content"),
            do: from_pipeline,
            else: Map.merge(from_traffic, from_pipeline)
        end)
  end

  # A response or request body with its content types and no schemas.
  defp without_schemas(%{"content" => %{} = content} = body),
    do: %{body | "content" => Map.new(content, fn {type, _media} -> {type, %{}} end)}

  defp without_schemas(body), do: body

  # `Generate.operation/1`'s responses when the pipeline checks none.
  defp placeholder?(%{"default" => response} = stated) when map_size(stated) == 1,
    do: not Map.has_key?(response, "content")

  defp placeholder?(_stated), do: false

  defp merge_query(operation, seen) do
    stated = operation["parameters"] || []
    names = for %{"in" => "query", "name" => name} <- stated, into: MapSet.new(), do: name
    added = for %{"in" => "query", "name" => name} = p <- seen, name not in names, do: p

    if added == [], do: operation, else: Map.put(operation, "parameters", stated ++ added)
  end

  defp document(%{source: text, document: document}, text), do: {:ok, document}

  defp document(_definition, text) do
    case YamlSource.read(text) do
      {:ok, document, _text} when is_map(document) -> {:ok, document}
      {:ok, _other, _text} -> {:error, "the document is not a map; fix it first"}
      {:error, message} -> {:error, "the document does not read (#{message}); fix it first"}
    end
  end

  defp hosts(definition) do
    case ApiDefinitions.hosts(definition) do
      {:ok, [_ | _] = hosts} ->
        {:ok, hosts}

      {:ok, []} ->
        {:error, "the definition has no hosts"}

      {:error, error} ->
        Logger.error(
          "#{@log} the hosts of API definition #{definition.id} could not be read: " <>
            inspect(error)
        )

        {:error, "the definition's hosts could not be read"}
    end
  end

  defp added({:ok, additions}), do: {:ok, additions}
  defp added({:skip, reason}), do: {:error, reason}
end
