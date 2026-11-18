defmodule AlterneraProxy.Pipelines.ApiExamples do
  @moduledoc """
  The tenant's API examples (`Pipelines.ApiExample`) as the writers of a
  document read them: which examples a definition's document is written
  out with, for the traffic or the release it is written for.

    * `stored/2`: the definition's examples as they are stored now:
      Download, preview traffic, pipeline tests, and live traffic without
      release control;
    * `live/2`: with release control on, the revisions the active pipeline
      release pinned (`PipelineRelease.pinned_examples`, every example of
      the tenant at the moment the release was made), read from the
      examples' versions, so an edit reaches what a Serve API step
      publishes only with a release; an example made after it is not in
      it. A release made before examples were pinned pins none: the stored
      rows stand in;
    * a definition release holds its own (`ApiDefinitionRelease.examples`).

  Each comes as `%{operation:, key:, body:}`, what
  `ApiDefinitions.Examples.expand/2` writes. `current_revisions/1` is what
  a pipeline release pins.
  """

  require Ash.Query
  require Logger

  alias AlterneraProxy.Pipelines.ApiDefinitions.Examples
  alias AlterneraProxy.Pipelines.ApiExample
  alias AlterneraProxy.Pipelines.PipelineRelease
  alias AlterneraProxy.Pipelines.Releases
  alias AlterneraProxy.Repo
  alias AlterneraProxy.SystemActor
  alias Ecto.Adapters.SQL

  @type example :: %{operation: String.t(), key: String.t(), body: map()}

  @doc """
  The examples of definition `definition_id` as stored, sorted by
  operation and key: `{:ok, [ApiExample]}` or `{:error, error}` (logged).
  """
  @spec rows(String.t(), String.t()) :: {:ok, [ApiExample.t()]} | {:error, term()}
  def rows(tenant_id, definition_id) do
    ApiExample
    |> Ash.Query.filter(api_definition_id == ^definition_id)
    |> Ash.Query.sort(operation: :asc, key: :asc)
    |> Ash.read(actor: SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, rows} ->
        {:ok, rows}

      {:error, error} ->
        Logger.error(
          "Failed to read the examples of API definition #{definition_id} of tenant " <>
            "#{tenant_id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  @doc "The examples of `definition_id` as stored, for writing out: `{:ok, [example]}` or `:error`."
  @spec stored(String.t(), String.t()) :: {:ok, [example()]} | :error
  def stored(tenant_id, definition_id) do
    case rows(tenant_id, definition_id) do
      {:ok, rows} -> {:ok, Enum.map(rows, &example/1)}
      {:error, _error} -> :error
    end
  end

  @doc "A row as `ApiDefinitions.Examples.expand/2` takes it."
  @spec example(map()) :: example()
  def example(%{operation: operation, key: key, body: body}),
    do: %{operation: operation, key: key, body: body}

  def example(%{"operation" => operation, "key" => key, "body" => body}),
    do: %{operation: operation, key: key, body: body}

  @doc """
  A definition release's `examples` (`ApiDefinitionRelease.examples`, as
  a release file may bring them) as `ApiDefinitions.Examples.expand/2`
  takes them: an entry without an operation, a key, or a body that passes
  `ApiDefinitions.Examples.check_body/1` is left out.
  """
  @spec from_release(term()) :: [example()]
  def from_release(examples) when is_list(examples) do
    for %{"operation" => operation, "key" => key, "body" => %{} = body} <- examples,
        is_binary(operation) and is_binary(key),
        Examples.check_body(body) == :ok,
        do: %{operation: operation, key: key, body: body}
  end

  def from_release(_examples), do: []

  @doc """
  The examples of `definition_id` for `source` traffic (`:newest` or
  `:live`, as `SchemaRegistry.lookup/2` takes it): see the moduledoc.
  `{:ok, [example]}` or `:error` (logged).
  """
  @spec for_traffic(String.t(), String.t(), :newest | :live) :: {:ok, [example()]} | :error
  def for_traffic(tenant_id, definition_id, :newest), do: stored(tenant_id, definition_id)

  def for_traffic(tenant_id, definition_id, :live) do
    case pinned(tenant_id) do
      {:ok, nil} -> stored(tenant_id, definition_id)
      {:ok, pins} -> pinned_examples(tenant_id, definition_id, pins)
      :error -> :error
    end
  end

  @doc """
  Every example of the tenant at its revision now, `%{id => revision}`:
  what a pipeline release pins. `{:ok, pins}` or `{:error, error}` (logged).
  """
  @spec current_revisions(String.t()) :: {:ok, %{String.t() => pos_integer()}} | {:error, term()}
  def current_revisions(tenant_id) do
    case SQL.query(
           Repo,
           "SELECT id, revision FROM pipeline_api_examples WHERE tenant_id = $1",
           [Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: rows}} ->
        {:ok, Map.new(rows, fn [id, revision] -> {Ecto.UUID.load!(id), revision} end)}

      {:error, error} ->
        Logger.error("Failed to read the API examples of tenant #{tenant_id}: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc """
  What release control serves: `{:ok, %{id => revision}}` from the active
  release, `{:ok, nil}` without release control or with an active release
  that pinned no examples, or `:error` (logged).
  """
  @spec pinned(String.t()) :: {:ok, %{String.t() => pos_integer()} | nil} | :error
  def pinned(tenant_id) do
    if Releases.control?(tenant_id), do: active_pins(tenant_id), else: {:ok, nil}
  end

  defp active_pins(tenant_id) do
    PipelineRelease
    |> Ash.Query.filter(tenant_id == ^tenant_id and not is_nil(activated_at))
    |> Ash.Query.sort(activated_at: :desc)
    |> Ash.Query.limit(1)
    |> Ash.Query.select([:pinned_examples])
    |> Ash.read_one(actor: SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, nil} ->
        {:ok, nil}

      {:ok, %PipelineRelease{pinned_examples: pins}} ->
        {:ok, pins}

      {:error, error} ->
        Logger.error(
          "Failed to read the active release of tenant #{tenant_id}: #{inspect(error)}"
        )

        :error
    end
  end

  # The pinned revisions of the definition's examples, read from their
  # versions (kept after an example is deleted).
  defp pinned_examples(tenant_id, definition_id, pins) do
    case pinned_versions(tenant_id, pins) do
      {:ok, versions} ->
        {:ok,
         for(
           changes <- versions,
           changes["api_definition_id"] == definition_id,
           do: example(changes)
         )}

      :error ->
        :error
    end
  end

  # The version snapshot of each pinned `%{id => revision}`, sorted by
  # operation and key: `{:ok, [changes]}` or `:error` (logged). Read by the
  # examples' ids, which the versions are indexed by.
  defp pinned_versions(_tenant_id, pins) when map_size(pins) == 0, do: {:ok, []}

  defp pinned_versions(tenant_id, pins) do
    case SQL.query(
           Repo,
           """
           SELECT version_source_id, changes FROM pipeline_api_examples_versions
           WHERE tenant_id = $1 AND version_source_id = ANY($2)
             AND version_action_type <> 'destroy'
           """,
           [Ecto.UUID.dump!(tenant_id), Enum.map(Map.keys(pins), &Ecto.UUID.dump!/1)]
         ) do
      {:ok, %{rows: rows}} ->
        {:ok,
         rows
         |> Enum.filter(fn [id, changes] ->
           Map.get(pins, Ecto.UUID.load!(id)) == changes["revision"]
         end)
         |> Enum.uniq_by(fn [id, _changes] -> id end)
         |> Enum.map(fn [_id, changes] -> changes end)
         |> Enum.sort_by(&{&1["operation"], &1["key"]})}

      {:error, error} ->
        Logger.error(
          "Failed to read the pinned API examples of tenant #{tenant_id}: #{inspect(error)}"
        )

        :error
    end
  end

  # ---- Export ---------------------------------------------------------------------

  @doc """
  The tenant's examples for an export, by definition: `{:ok, %{definition
  id => [%{"operation", "key", "labels", "source"}]}}`, each list by
  operation and key, or `:error` (logged). With `pins` (`%{id =>
  revision}`, a pipeline release's), the revisions it pinned, read from
  the versions; with nil, the stored rows.
  """
  @spec for_export(String.t(), %{String.t() => pos_integer()} | nil) ::
          {:ok, %{String.t() => [map()]}} | :error
  def for_export(tenant_id, nil) do
    ApiExample
    |> Ash.Query.sort(operation: :asc, key: :asc)
    |> Ash.read(actor: SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, rows} ->
        {:ok,
         Enum.group_by(rows, & &1.api_definition_id, fn row ->
           %{
             "operation" => row.operation,
             "key" => row.key,
             "labels" => row.labels || %{},
             "source" => row.source
           }
         end)}

      {:error, error} ->
        Logger.error("Failed to read the API examples of tenant #{tenant_id}: #{inspect(error)}")
        :error
    end
  end

  def for_export(tenant_id, %{} = pins) do
    with {:ok, versions} <- pinned_versions(tenant_id, pins) do
      {:ok,
       Enum.group_by(versions, & &1["api_definition_id"], fn changes ->
         %{
           "operation" => changes["operation"],
           "key" => changes["key"],
           "labels" => changes["labels"] || %{},
           "source" => changes["source"]
         }
       end)}
    end
  end
end
