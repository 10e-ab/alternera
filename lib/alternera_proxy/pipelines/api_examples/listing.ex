defmodule AlterneraProxy.Pipelines.ApiExamples.Listing do
  @moduledoc """
  A definition's examples as the screens list them: each stored row with
  what the document no longer has of it (`Examples.missing/2`, a detached
  example), the values that do not fit their schemas (`ExampleFit.check/2`
  against the stored document compiled with the newest registry schemas)
  and what Try could not fill in (`ExampleRequest.build/3`'s gaps). All of
  it is worked out when read and never stored.

  `list/3` reads the rows as the viewer, so the resource policies decide
  what is listed; detached examples come first, then by operation and,
  within one, by `position` (the order set by hand), the key breaking a tie.
  Compiling the document is the costly part: a caller that lists the same
  revision again passes `compile/1`'s result back in.
  """

  require Ash.Query
  require Logger

  alias AlterneraProxy.Pipelines.ApiDefinitions.Compile
  alias AlterneraProxy.Pipelines.ApiDefinitions.ExampleFit
  alias AlterneraProxy.Pipelines.ApiDefinitions.ExampleRequest
  alias AlterneraProxy.Pipelines.ApiDefinitions.Examples
  alias AlterneraProxy.Pipelines.ApiExample
  alias AlterneraProxy.Pipelines.SchemaRegistry

  @type row :: %{
          example: ApiExample.t(),
          summary: String.t() | nil,
          statuses: [String.t()],
          missing: [String.t()],
          misfits: [ExampleFit.misfit()],
          gaps: [String.t()]
        }

  @doc """
  The examples of `definition` read as `actor`: `{:ok, [row]}`, or `:error`
  when they could not be read (logged). `compiled` is `compile/1`'s result
  for the definition, or `:compile` to compile it here.
  """
  @spec list(map(), term(), map() | nil | :compile) :: {:ok, [row()]} | :error
  def list(definition, actor, compiled \\ :compile) do
    case ApiExample.for_definition(definition.id, actor: actor, tenant: definition.tenant_id) do
      {:ok, examples} ->
        {:ok, describe(definition, examples, compiled)}

      {:error, error} ->
        Logger.error(
          "Failed to read the examples of API definition #{definition.id} of tenant " <>
            "#{definition.tenant_id}: #{inspect(error)}"
        )

        :error
    end
  end

  @doc "`examples` of `definition` as rows (`list/3`), detached first."
  @spec describe(map(), [ApiExample.t()], map() | nil | :compile) :: [row()]
  def describe(definition, examples, compiled \\ :compile) do
    compiled = if compiled == :compile, do: compile(definition), else: compiled

    examples
    |> Enum.map(&row(definition, compiled, &1))
    |> Enum.sort_by(
      &{&1.missing == [], &1.example.operation, &1.example.position, &1.example.key}
    )
  end

  @doc """
  The examples of the operations a pipeline implements or wraps, by its
  `ApiDefinitions.PipelineStatus.of/3` entries, read as `actor` in
  `tenant_id`: `%{{definition id, operation} => [ApiExample]}`, sorted by
  position, then key; `%{}` when they could not be read (logged).
  """
  @spec for_status([map()], term(), String.t()) :: %{
          {String.t(), String.t()} => [ApiExample.t()]
        }
  def for_status(entries, actor, tenant_id) do
    wanted =
      for %{state: state, id: id, operations: operations} <- entries,
          state in [:implements, :wraps],
          %{key: key} <- operations,
          into: MapSet.new(),
          do: {to_string(id), key}

    ids = wanted |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

    if ids == [] do
      %{}
    else
      ApiExample
      |> Ash.Query.filter(api_definition_id in ^ids)
      |> Ash.Query.sort(operation: :asc, position: :asc, key: :asc)
      |> Ash.read(actor: actor, tenant: tenant_id)
      |> case do
        {:ok, examples} ->
          examples
          |> Enum.filter(&MapSet.member?(wanted, {to_string(&1.api_definition_id), &1.operation}))
          |> Enum.group_by(&{to_string(&1.api_definition_id), &1.operation})

        {:error, error} ->
          Logger.error(
            "Failed to read the examples of API definitions #{inspect(ids)} of tenant " <>
              "#{tenant_id}: #{inspect(error)}"
          )

          %{}
      end
    end
  end

  @doc "How many of `rows` each operation has, by its key (`GET /orders`)."
  @spec counts([row()]) :: %{String.t() => pos_integer()}
  def counts(rows), do: Enum.frequencies_by(rows, & &1.example.operation)

  @doc "One example as a row of `definition`'s (`list/3`)."
  @spec row(map(), ApiExample.t()) :: row()
  def row(definition, example), do: row(definition, compile(definition), example)

  defp row(definition, compiled, example) do
    body = example.body || %{}
    document = definition.document || %{}
    scenario = %{operation: example.operation, body: body}
    missing = Examples.missing(document, scenario)

    gaps =
      case ExampleRequest.build(document, scenario, base_path: definition.base_path) do
        {:ok, request} -> request.gaps
        {:error, :no_operation} -> []
      end

    %{
      example: example,
      summary: if(is_binary(body["summary"]), do: body["summary"]),
      statuses: statuses(body),
      missing: missing,
      misfits: if(compiled && missing == [], do: ExampleFit.check(compiled, scenario), else: []),
      gaps: gaps
    }
  end

  defp statuses(%{"responses" => responses}) when is_list(responses),
    do: for(%{"status" => status} <- responses, do: to_string(status))

  defp statuses(_body), do: []

  @doc """
  `definition`'s stored document compiled as a Validate API step reads it,
  with the tenant's newest registry schemas: what the fit is checked
  against; nil when it does not compile (logged), and no fit is checked.
  """
  @spec compile(map()) :: map() | nil
  def compile(%{document: document} = definition) when is_map(document) do
    %{
      name: definition.name,
      revision: definition.revision,
      base_path: definition.base_path,
      document: document
    }
    |> Compile.compile(SchemaRegistry.lookup(definition.tenant_id, :newest))
    |> case do
      {:ok, compiled} ->
        compiled

      {:error, reason} ->
        Logger.warning(
          "No fit check of the examples of API definition #{definition.id}: #{reason}"
        )

        nil
    end
  end

  def compile(_definition), do: nil
end
