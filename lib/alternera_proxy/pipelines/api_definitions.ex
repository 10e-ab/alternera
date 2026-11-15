defmodule AlterneraProxy.Pipelines.ApiDefinitions do
  @moduledoc """
  The tenant's API definitions (`Pipelines.ApiDefinition`) as the rest of
  the proxy reads them: the hosts each covers (`hosts/2`), the revision a
  release pins (`current_revisions/1`, `pinned/1`, `revision_snapshot/3`),
  the registry schemas a document reaches (`record_schema_revisions/2`) and
  the broadcast every write makes (`saved/1`, `topic/1`).

  Which revision of a definition counts depends on who reads it, as for
  schemas (`SchemaRegistry`): the stored row for the editors, the drift
  report's candidate side and everything without release control; with
  release control on, the revision the active release pinned
  (`PipelineRelease.pinned_definitions`, every definition of the tenant at
  the moment the release was made), read from the definition's versions.
  """

  require Ash.Query
  require Logger

  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.Pipelines.ApiDefinitions.BasePath
  alias AlterneraProxy.Pipelines.ApiDefinitions.SourceText
  alias AlterneraProxy.Pipelines.Changes.ClearCacheAfterChange
  alias AlterneraProxy.Pipelines.PipelineRelease
  alias AlterneraProxy.Pipelines.Releases
  alias AlterneraProxy.Pipelines.SchemaRegistry
  alias AlterneraProxy.Pipelines.SchemaRegistry.Closure
  alias AlterneraProxy.Pipelines.SiteUpstream
  alias AlterneraProxy.Repo
  alias AlterneraProxy.SystemActor
  alias Ecto.Adapters.SQL

  # ---- Writes -----------------------------------------------------------------

  @doc """
  After a definition is saved or deleted, by any writer: the tenant's
  prepared pipelines are dropped on every node, so a step that names it
  (`ApiDefinitions.StepSettings`) reads it again, and the pages listing
  the tenant's definitions are told (`topic/1`).
  """
  @spec saved(String.t()) :: :ok
  def saved(tenant_id) do
    ClearCacheAfterChange.announce(tenant_id)

    case Phoenix.PubSub.broadcast(
           AlterneraProxy.PubSub,
           topic(tenant_id),
           {:api_definitions_changed, tenant_id}
         ) do
      :ok ->
        :ok

      {:error, error} ->
        Logger.error(
          "Failed to announce an API definition change in tenant #{tenant_id}: " <>
            inspect(error)
        )

        :ok
    end
  end

  @doc """
  The PubSub topic of `tenant_id`'s definition changes:
  `{:api_definitions_changed, tenant_id}` after every write (`saved/1`).
  """
  @spec topic(String.t()) :: String.t()
  def topic(tenant_id), do: "api_definitions:" <> tenant_id

  @doc false
  # A save's `before_action`: the revision of every registry schema the
  # document reaches now, so the version holds them.
  def record_schema_revisions(changeset, _context) do
    tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id)
    document = Ash.Changeset.get_attribute(changeset, :document)

    case reached_revisions(tenant_id, document) do
      {:ok, revisions} ->
        Ash.Changeset.force_change_attribute(changeset, :schema_revisions, revisions)

      {:error, error} ->
        Ash.Changeset.add_error(changeset,
          field: :document,
          message: "its schemas could not be read: #{inspect(error)}"
        )
    end
  end

  @doc """
  `%{name => revision}` of every registry schema `document` reaches: the
  ones it refers to and, through their bodies, the ones those refer to.
  A name the registry does not hold is left out (the save check refuses
  it first).
  """
  @spec reached_revisions(String.t(), term()) ::
          {:ok, %{String.t() => pos_integer()}} | {:error, term()}
  def reached_revisions(tenant_id, document) do
    with {:ok, revisions} <- SchemaRegistry.current_revisions(tenant_id) do
      lookup = SchemaRegistry.snapshot(tenant_id, :newest)
      names = reach(Closure.references(document), lookup, MapSet.new())
      {:ok, Map.take(revisions, MapSet.to_list(names))}
    end
  end

  defp reach([], _lookup, seen), do: seen

  defp reach([name | rest], lookup, seen) do
    if MapSet.member?(seen, name) do
      reach(rest, lookup, seen)
    else
      more =
        case lookup.(name) do
          {:ok, body} -> Closure.references(body)
          :error -> []
        end

      reach(more ++ rest, lookup, MapSet.put(seen, name))
    end
  end

  @doc false
  # A save's change: the base path stored as `BasePath.normalize/1` gives it.
  def normalize_base_path(changeset, _context) do
    if Ash.Changeset.changing_attribute?(changeset, :base_path) do
      Ash.Changeset.force_change_attribute(
        changeset,
        :base_path,
        BasePath.normalize(Ash.Changeset.get_attribute(changeset, :base_path))
      )
    else
      changeset
    end
  end

  # ---- Writing out -------------------------------------------------------------

  @doc """
  The definition's text written out whole: its YAML with the text of every
  registry schema it reaches, as it is now, under `components.schemas`
  (`SourceText.merge/4`), and its base path as `servers` when the document
  names none (`SourceText.put_servers/3`). `{:ok, {text, missing}}`,
  `missing` the names not found (left as `registry:` references); `:error`
  when the schemas could not be read (logged).
  """
  @spec whole_source(ApiDefinition.t()) :: {:ok, {String.t(), [String.t()]}} | :error
  def whole_source(definition) do
    with {:ok, schemas} <- SchemaRegistry.newest_sources(definition.tenant_id) do
      {text, missing} =
        SourceText.merge(definition.source, definition.document, definition.namespace, schemas)

      {:ok, {SourceText.put_servers(text, definition.document, definition.base_path), missing}}
    end
  end

  # ---- Hosts ------------------------------------------------------------------

  @doc """
  The hosts `definition` covers: its reverse site's hostnames (exact or
  `*.suffix`), or its typed list. `{:ok, hosts}`, or `:error` (logged)
  when the site's hostnames cannot be read. A site deleted since gives
  none.
  """
  @spec hosts(map(), module()) :: {:ok, [String.t()]} | :error
  def hosts(definition, repo \\ Repo)

  def hosts(%{reverse_site_id: site_id, tenant_id: tenant_id}, repo) when is_binary(site_id),
    do: SiteUpstream.site_hostnames(tenant_id, site_id, repo)

  def hosts(%{hosts: hosts}, _repo) when is_list(hosts), do: {:ok, hosts}
  def hosts(_definition, _repo), do: {:ok, []}

  # ---- Releases ---------------------------------------------------------------

  @doc """
  Every definition of the tenant at its revision now, `%{id => revision}`:
  what a release pins. `{:ok, pins}` or `{:error, error}` (logged).
  """
  @spec current_revisions(String.t()) :: {:ok, %{String.t() => pos_integer()}} | {:error, term()}
  def current_revisions(tenant_id) do
    case SQL.query(
           Repo,
           "SELECT id, revision FROM api_definitions WHERE tenant_id = $1",
           [Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: rows}} ->
        {:ok, Map.new(rows, fn [id, revision] -> {Ecto.UUID.load!(id), revision} end)}

      {:error, error} ->
        Logger.error(
          "Failed to read the API definitions of tenant #{tenant_id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  @doc """
  What release control serves: `{:ok, %{id => revision}}` from the active
  release, `{:ok, nil}` without release control or with an active release
  that pinned no definitions, or `:error` (logged).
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
    |> Ash.Query.select([:pinned_definitions])
    |> Ash.read_one(actor: SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, nil} ->
        {:ok, nil}

      {:ok, %PipelineRelease{pinned_definitions: pins}} ->
        {:ok, pins}

      {:error, error} ->
        Logger.error(
          "Failed to read the active release of tenant #{tenant_id}: #{inspect(error)}"
        )

        :error
    end
  end

  @doc """
  The definition `id` as it was at `revision`, from its versions (kept
  after it is deleted): `{:ok, snapshot}` with string keys, or `:error`
  (logged).
  """
  @spec revision_snapshot(String.t(), String.t(), pos_integer()) :: {:ok, map()} | :error
  def revision_snapshot(tenant_id, id, revision) do
    case SQL.query(
           Repo,
           """
           SELECT changes FROM api_definitions_versions
           WHERE tenant_id = $1 AND version_source_id = $2
             AND (changes ->> 'revision')::bigint = $3
             AND version_action_type <> 'destroy'
           ORDER BY version_inserted_at DESC
           LIMIT 1
           """,
           [Ecto.UUID.dump!(tenant_id), Ecto.UUID.dump!(id), revision]
         ) do
      {:ok, %{rows: [[%{} = changes]]}} ->
        {:ok, changes}

      {:ok, %{rows: _none}} ->
        Logger.error("No revision #{revision} of API definition #{id} of tenant #{tenant_id}")
        :error

      {:error, error} ->
        Logger.error(
          "Failed to read revision #{revision} of API definition #{id} of tenant " <>
            "#{tenant_id}: #{inspect(error)}"
        )

        :error
    end
  end

  # ---- Reads ------------------------------------------------------------------

  @doc """
  The tenant's definitions read as `actor`, by name: `{:ok, definitions}`
  or `{:error, error}` (logged).
  """
  @spec list(String.t(), term()) :: {:ok, [ApiDefinition.t()]} | {:error, term()}
  def list(tenant_id, actor) do
    case ApiDefinition.list_for_tenant(tenant_id, actor: actor, tenant: tenant_id) do
      {:ok, definitions} ->
        {:ok, definitions}

      {:error, error} ->
        Logger.error(
          "Failed to list the API definitions of tenant #{tenant_id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end
end
