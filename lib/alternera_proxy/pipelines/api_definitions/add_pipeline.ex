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
  """

  require Logger

  alias AlterneraProxy.Pipelines.ApiDefinitions
  alias AlterneraProxy.Pipelines.ApiDefinitions.BasePath
  alias AlterneraProxy.Pipelines.ApiDefinitions.Contract
  alias AlterneraProxy.Pipelines.ApiDefinitions.Drift
  alias AlterneraProxy.Pipelines.ApiDefinitions.Generate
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
    with {:ok, document} <- document(definition, text),
         {:ok, hosts} <- hosts(definition),
         {:ok, additions} <-
           added(check(document, pipeline, Contract.of(pipeline), {hosts, definition.base_path})) do
      text = SourceText.add_operations(text, document, additions)
      {:ok, text, for({path, method, _op} <- additions, do: String.upcase(method) <> " " <> path)}
    end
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
