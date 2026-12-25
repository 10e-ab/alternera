defmodule Alternera.Pipelines.ApiDefinitions do
  @moduledoc """
  The tenant's API definitions (`Pipelines.ApiDefinition`) as the rest of
  the proxy reads them: the hosts each covers (`hosts/2`), the revision a
  release pins (`current_revisions/1`, `pinned/1`, `revision_snapshot/3`),
  the registry schemas a definition owns (`schema_names/2`,
  `ensure_for_namespace/2`, `create/2`),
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

  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Pipelines.ApiDefinitions.BasePath
  alias Alternera.Pipelines.ApiDefinitions.DocumentRefs
  alias Alternera.Pipelines.ApiDefinitions.Examples
  alias Alternera.Pipelines.ApiDefinitions.OpenApi
  alias Alternera.Pipelines.ApiDefinitions.SourceText
  alias Alternera.Pipelines.ApiExamples
  alias Alternera.Pipelines.Changes.ClearCacheAfterChange
  alias Alternera.Pipelines.PipelineRelease
  alias Alternera.Pipelines.ReadFailures
  alias Alternera.Pipelines.Releases
  alias Alternera.Pipelines.Schema
  alias Alternera.Pipelines.SchemaRegistry
  alias Alternera.Pipelines.SchemaRegistry.Closure
  alias Alternera.Pipelines.SchemaRegistry.UsedBy
  alias Alternera.Pipelines.SchemaRegistry.Validate.NotInUse
  alias Alternera.Pipelines.SiteUpstream
  alias Alternera.Pipelines.YamlSource
  alias Alternera.Repo
  alias Alternera.SystemActor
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
           Alternera.PubSub,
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

  @doc """
  After definition `id` of `tenant_id` was saved (`:changed`) or deleted
  (`:deleted`): `{:api_definition_changed, tenant_id, id, meta}` or
  `{:api_definitions_deleted, tenant_id, [id], meta}` on `change_topic/1`,
  which an editing session of that definition hears
  (`Editing.Kinds.ApiDefinition`). Apart from `topic/1`, whose listeners
  read the whole list again and need no id.
  """
  @spec changed(String.t(), String.t(), :changed | :deleted) :: :ok
  def changed(tenant_id, id, what) do
    message =
      case what do
        :changed -> {:api_definition_changed, tenant_id, to_string(id), %{}}
        :deleted -> {:api_definitions_deleted, tenant_id, [to_string(id)], %{}}
      end

    case Phoenix.PubSub.broadcast(Alternera.PubSub, change_topic(tenant_id), message) do
      :ok ->
        :ok

      {:error, error} ->
        Logger.error(
          "Failed to announce a change of API definition #{id} in tenant #{tenant_id}: " <>
            inspect(error)
        )

        :ok
    end
  end

  @doc "The topic of `changed/3`'s messages, one definition at a time."
  @spec change_topic(String.t()) :: String.t()
  def change_topic(tenant_id), do: "api_definition_changes:" <> tenant_id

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
  The registry names an OpenAPI `document` refers to, read at its schema
  positions (`responses.default` included, media-type `examples` not):
  `DocumentRefs.references/1`. A whole document goes through this, never
  through `Closure.references/1`, which reads one schema and skips
  `default` and `examples` as data.
  """
  @spec document_references(term()) :: [String.t()]
  defdelegate document_references(document), to: DocumentRefs, as: :references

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
      names = reach(document_references(document), lookup, MapSet.new())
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
          _missing -> []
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
  (`SourceText.merge/4`), its examples (`ApiExample`) as Example Objects
  under their keys (`with_examples/2`), and its base path as `servers` when the document
  names none (`SourceText.put_servers/3`). `{:ok, {text, missing}}`,
  `missing` the names not found (left as `registry:` references); `:error`
  when the schemas could not be read (logged).
  """
  @spec whole_source(ApiDefinition.t()) :: {:ok, {String.t(), [String.t()]}} | :error
  def whole_source(definition) do
    with {:ok, schemas} <- SchemaRegistry.newest_sources(definition.tenant_id),
         {:ok, examples} <- ApiExamples.stored(definition.tenant_id, definition.id) do
      {text, missing} =
        SourceText.merge(definition.source, definition.document, definition.namespace, schemas)

      {:ok,
       {text
        |> with_examples(examples)
        |> SourceText.put_servers(definition.document, definition.base_path), missing}}
    end
  end

  # The examples written in as Example Objects (`Examples.expand/2`), the
  # rest of the text as it was (`SourceText.put_examples/4`), an
  # operation's in the order the examples have (`Examples.order/2`). A
  # detached example is left out.
  defp with_examples(text, []), do: text

  defp with_examples(text, examples) do
    case YamlSource.read(text) do
      {:ok, document, text} ->
        {expanded, _detached} = Examples.expand(document, examples)
        order = Examples.order(expanded, examples)
        {text, _rewritten?} = SourceText.put_examples(text, document, expanded, order)
        text

      {:error, message} ->
        Logger.error("A definition's merged text did not read back: #{message}")
        text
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

  # ---- Owned schemas -----------------------------------------------------------

  @doc """
  The namespace a registry schema name is under: everything before its
  last `/` (`orders` for `orders/Order`, `shop/orders` for
  `shop/orders/Line`), or nil for a name without one. A definition owns
  the schemas directly under its namespace.
  """
  @spec namespace_of(String.t()) :: String.t() | nil
  def namespace_of(name) when is_binary(name) do
    case String.split(name, "/") do
      [_alone] -> nil
      parts -> parts |> Enum.drop(-1) |> Enum.join("/")
    end
  end

  @doc "Whether a document has an operation: a `paths` object that is not empty."
  @spec operations?(term()) :: boolean()
  def operations?(%{"paths" => %{} = paths}), do: map_size(paths) > 0
  def operations?(_document), do: false

  @doc """
  The names of the tenant's registry schemas directly under `namespace`
  (`namespace_of/1`), sorted: the ones a definition with that namespace
  owns. A failed read is logged and gives none.
  """
  @spec schema_names(String.t(), String.t() | nil) :: [String.t()]
  def schema_names(_tenant_id, nil), do: []

  def schema_names(tenant_id, namespace) do
    case SQL.query(
           Repo,
           "SELECT name FROM pipeline_schemas WHERE tenant_id = $1 AND starts_with(name, $2)",
           [Ecto.UUID.dump!(tenant_id), namespace <> "/"]
         ) do
      {:ok, %{rows: rows}} ->
        rows
        |> Enum.map(fn [name] -> name end)
        |> Enum.filter(&(namespace_of(&1) == namespace))
        |> Enum.sort()

      {:error, error} ->
        ReadFailures.note("the schemas", error)

        Logger.error(
          "Failed to read the schemas under #{namespace} in tenant #{tenant_id}: " <>
            inspect(error)
        )

        []
    end
  end

  @doc """
  The document of a definition that only holds schemas: OpenAPI 3.1 with
  `namespace` as its title and no paths.
  """
  @spec schemas_document(String.t()) :: map()
  def schemas_document(namespace),
    do: %{
      "openapi" => "3.1.0",
      "info" => %{"title" => namespace, "version" => "1"},
      "paths" => %{}
    }

  @doc """
  Whether `definition` is a schema library: no operations
  (`operations?/1`), no hosts and no reverse site. It answers no requests;
  it holds the schemas under its namespace.
  """
  @spec library?(map()) :: boolean()
  def library?(definition),
    do:
      is_nil(Map.get(definition, :reverse_site_id)) and (Map.get(definition, :hosts) || []) == [] and
        not operations?(Map.get(definition, :document))

  @doc """
  Makes sure `namespace` has a definition: when the tenant has none with
  it, creates a schema library for it (`schemas_document/1`, no hosts;
  `library_name/2`). It is made in the transaction of the write that needs
  it, as the system actor, under the namespace's lock (`lock_namespace/2`),
  so two writes of a new namespace's first schemas do not both make one.
  `:ok`, or `{:error, error}` (logged).
  """
  @spec ensure_for_namespace(String.t(), String.t()) :: :ok | {:error, term()}
  def ensure_for_namespace(tenant_id, namespace) do
    with :ok <- lock_namespace(tenant_id, namespace),
         {:ok, nil} <- holder(tenant_id, namespace) do
      create_for_namespace(tenant_id, namespace)
    else
      {:ok, _definition} -> :ok
      # Logged by `lock_namespace/2` or `holder/2`.
      {:error, error} -> {:error, error}
    end
  end

  @doc """
  Creates a definition from `attrs` (atom or string keys, as
  `ApiDefinition.create/2` takes them) with `opts`. When a schema library
  holds its namespace (`library?/1`) and the new definition is an API (it
  has hosts, a reverse site or operations), the library becomes that API:
  its row is updated with `attrs`, keeping its id, its history and the
  release pins that name it, and a description it was given when it was
  made for its first schema is dropped. Schemas are often written before
  the API that uses them. Any other holder is left, and the unique
  namespace refuses the create. Under the namespace's lock, in one
  transaction, written with `announce: :after_commit` and announced
  (`saved/1`, `changed/3`) once that transaction committed, so a page or
  a cache never reloads the definition before it is there.
  `{:ok, definition}` or `{:error, error}` (logged by the caller, as
  `ApiDefinition.create/2`'s).
  """
  @spec create(map(), keyword()) :: {:ok, Ash.Resource.record()} | {:error, term()}
  def create(attrs, opts) do
    attrs = Map.new(attrs, fn {key, value} -> {attr_key(key), value} end)
    tenant_id = attrs[:tenant_id]
    namespace = attrs[:namespace]

    opts =
      Keyword.update(
        opts,
        :context,
        in_transaction_context(),
        &Map.merge(&1, in_transaction_context())
      )

    Repo.transaction(fn ->
      with :ok <- lock_namespace(tenant_id, namespace),
           {:ok, holder} <- holder(tenant_id, namespace),
           {:ok, definition} <- create_or_adopt(holder, attrs, opts) do
        definition
      else
        {:error, error} -> Repo.rollback(error)
      end
    end)
    |> case do
      {:ok, definition} ->
        saved(definition.tenant_id)
        changed(definition.tenant_id, definition.id, :changed)
        {:ok, definition}

      # A refused write inside the transaction rolls it back with its
      # changeset: the caller gets the error class, as from a plain create.
      {:error, %Ash.Changeset{} = changeset} ->
        {:error, Ash.Error.to_error_class(changeset.errors, changeset: changeset)}

      {:error, error} ->
        {:error, error}
    end
  end

  # `ApiDefinition.saved/3` leaves the announcement to `create/2`; the
  # warning about a hook inside a surrounding transaction is moot then.
  defp in_transaction_context, do: %{announce: :after_commit, warn_on_transaction_hooks?: false}

  @known_attrs ~w(tenant_id name description labels namespace hosts reverse_site_id base_path source document)a
  @attr_keys Map.new(@known_attrs, &{Atom.to_string(&1), &1})

  defp attr_key(key) when is_atom(key), do: key
  defp attr_key(key) when is_binary(key), do: Map.get(@attr_keys, key, key)

  defp create_or_adopt(holder, attrs, opts) do
    if holder != nil and library?(holder) and api?(attrs) do
      changes =
        attrs
        |> Map.drop([:tenant_id, :namespace])
        |> Map.put_new(:description, adopted_description(holder))

      ApiDefinition.update(holder, changes, opts)
    else
      ApiDefinition.insert(attrs, opts)
    end
  end

  # An API, not another library: it answers requests somewhere, or its
  # document has an operation (the document, or the text it is read from).
  defp api?(attrs) do
    attrs[:reverse_site_id] not in [nil, ""] or (attrs[:hosts] || []) != [] or
      operations?(attrs[:document]) or source_operations?(attrs[:source])
  end

  defp source_operations?(source) when is_binary(source) do
    case OpenApi.parse(source) do
      {:ok, document} -> operations?(document)
      {:error, _message} -> false
    end
  end

  defp source_operations?(_source), do: false

  # The description `create_for_namespace/1` gave the library is not the
  # API's; one the user wrote is kept.
  defp adopted_description(holder) do
    if holder.description == generated_description(holder.namespace),
      do: nil,
      else: holder.description
  end

  defp generated_description(namespace), do: "The schemas under #{namespace}"

  # The tenant's definition with `namespace`, read as the system.
  defp holder(tenant_id, namespace) do
    case ApiDefinition
         |> Ash.Query.filter(tenant_id == ^tenant_id and namespace == ^namespace)
         |> Ash.read_one(actor: SystemActor.new(), tenant: tenant_id) do
      {:ok, definition} ->
        {:ok, definition}

      {:error, error} ->
        ReadFailures.note("the definition of namespace", error)

        Logger.error(
          "Failed to read the definition of namespace #{namespace} in tenant #{tenant_id}: " <>
            inspect(error)
        )

        {:error, error}
    end
  end

  @doc """
  Takes the namespace's transaction-scoped advisory lock: who checks
  whether a namespace has a definition and then makes one holds it until
  the transaction ends. `:ok`, or `{:error, error}` (logged).
  """
  @spec lock_namespace(String.t(), String.t()) :: :ok | {:error, term()}
  def lock_namespace(tenant_id, namespace) do
    case SQL.query(Repo, "SELECT pg_advisory_xact_lock(hashtext($1))", [
           "api_definition_namespace:#{tenant_id}:#{namespace}"
         ]) do
      {:ok, _result} ->
        :ok

      {:error, error} ->
        Logger.error(
          "Failed to lock namespace #{namespace} in tenant #{tenant_id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  @doc """
  Before a definition is deleted: the registry schemas under its namespace
  (`schema_names/2`) go with it, deleted in the same transaction after the
  definition (as the system actor, context `with_definition: true`, which
  `SchemaRegistry.Validate.NotInUse` takes as checked here). Uses by the
  definition's own document and by those schemas themselves do not count;
  any other use (a pipeline's step or parameter, another definition, a
  schema elsewhere; `SchemaRegistry.UsedBy`) refuses the delete, naming
  the schemas and what uses them.
  """
  @spec delete_held_schemas(Ash.Changeset.t(), term()) :: Ash.Changeset.t()
  def delete_held_schemas(changeset, _context) do
    %{id: id, tenant_id: tenant_id, namespace: namespace, name: name} = changeset.data

    case schema_names(tenant_id, namespace) do
      [] -> changeset
      names -> delete_with(changeset, {id, tenant_id, name}, names)
    end
  end

  defp delete_with(changeset, {id, tenant_id, name}, names) do
    case UsedBy.all(tenant_id) do
      {:ok, all} ->
        outside =
          for held <- names,
              use <- Map.get(all, held, []),
              not inside?(use, id, names),
              do: {held, use}

        if outside == [] do
          Ash.Changeset.after_action(changeset, fn _changeset, definition ->
            destroy_schemas(tenant_id, names, definition)
          end)
        else
          Ash.Changeset.add_error(changeset, field: :name, message: outside_text(name, outside))
        end

      # Logged by `UsedBy`.
      {:error, _error} ->
        Ash.Changeset.add_error(changeset,
          field: :name,
          message: "the uses of its schemas could not be read; try again"
        )
    end
  end

  defp inside?(%{kind: :definition, definition_id: id}, id, _names), do: true
  defp inside?(%{kind: :schema, name: schema}, _id, names), do: schema in names
  defp inside?(_use, _id, _names), do: false

  defp outside_text(name, outside) do
    uses =
      outside
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.map_join("; ", fn {held, uses} -> "#{held} is in use by #{NotInUse.text(uses)}" end)

    "#{name} cannot be deleted with its schemas: #{uses}"
  end

  defp destroy_schemas(tenant_id, names, definition) do
    Schema
    |> Ash.Query.filter(tenant_id == ^tenant_id and name in ^names)
    |> Ash.read(actor: SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, schemas} ->
        Enum.reduce_while(schemas, {:ok, definition}, fn schema, ok ->
          case Ash.destroy(schema,
                 actor: SystemActor.new(),
                 tenant: tenant_id,
                 context: %{with_definition: true}
               ) do
            :ok ->
              {:cont, ok}

            {:error, error} ->
              Logger.error(
                "Failed to delete schema #{schema.name} with definition #{definition.name}: " <>
                  inspect(error)
              )

              {:halt, {:error, error}}
          end
        end)

      {:error, error} ->
        ReadFailures.note("the schemas of definition", error)

        Logger.error(
          "Failed to read the schemas of definition #{definition.name} to delete: " <>
            inspect(error)
        )

        {:error, error}
    end
  end

  # The library's name: the namespace, else `<namespace> schemas`, else
  # that with a short tag of the namespace, whichever no definition has.
  defp create_for_namespace(tenant_id, namespace) do
    %{
      tenant_id: tenant_id,
      name: library_name(tenant_id, namespace),
      namespace: namespace,
      description: generated_description(namespace),
      document: schemas_document(namespace)
    }
    # As the system: the schema write that needs it was authorized, and a
    # role that may save schemas need not be one that creates definitions.
    |> ApiDefinition.insert(actor: SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, _definition} ->
        :ok

      {:error, error} ->
        Logger.error(
          "Failed to create the definition of namespace #{namespace} in tenant #{tenant_id}: " <>
            inspect(error)
        )

        {:error, error}
    end
  end

  @doc false
  def library_name(tenant_id, namespace) do
    tag = :crypto.hash(:md5, namespace) |> Base.encode16(case: :lower) |> binary_part(0, 6)
    candidates = [namespace, namespace <> " schemas", "#{namespace} schemas #{tag}"]

    Enum.find(candidates, List.last(candidates), fn name ->
      match?(
        {:ok, nil},
        ApiDefinition.get_by_name(tenant_id, name, actor: SystemActor.new(), tenant: tenant_id)
      )
    end)
  end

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
        ReadFailures.note("the API definitions", error)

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
        ReadFailures.note("the active release", error)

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
        ReadFailures.note("revision", error)

        Logger.error(
          "Failed to read revision #{revision} of API definition #{id} of tenant " <>
            "#{tenant_id}: #{inspect(error)}"
        )

        :error
    end
  end

  @doc """
  The names the definitions had at the revisions asked for, read from
  their versions (kept after a definition is deleted) in one query:
  `{:ok, %{{id, revision} => name}}`, a pair not found left out, or
  `:error` (logged).
  """
  @spec revision_names(String.t(), [{String.t(), pos_integer()}]) ::
          {:ok, %{{String.t(), pos_integer()} => String.t()}} | :error
  def revision_names(tenant_id, pairs),
    do: revision_column(tenant_id, pairs, "v.changes ->> 'name'", &is_binary/1)

  @doc """
  The definitions as they were at the revisions asked for, read from their
  versions (kept after a definition is deleted) in one query: `{:ok,
  %{{id, revision} => snapshot}}` with string keys, a pair not found left
  out, or `:error` (logged).
  """
  @spec revision_snapshots(String.t(), [{String.t(), pos_integer()}]) ::
          {:ok, %{{String.t(), pos_integer()} => map()}} | :error
  def revision_snapshots(tenant_id, pairs),
    do: revision_column(tenant_id, pairs, "v.changes", &is_map/1)

  @doc """
  The name and namespace each definition had at the revision asked for,
  as `revision_snapshots/2` reads them but without the documents: `{:ok,
  %{{id, revision} => %{"name" => name, "namespace" => namespace}}}` or
  `:error` (logged).
  """
  @spec revision_heads(String.t(), [{String.t(), pos_integer()}]) ::
          {:ok, %{{String.t(), pos_integer()} => map()}} | :error
  def revision_heads(tenant_id, pairs) do
    revision_column(
      tenant_id,
      pairs,
      "jsonb_build_object('name', v.changes -> 'name', 'namespace', v.changes -> 'namespace')",
      &is_map/1
    )
  end

  # One query whose join keeps only the version rows of the pairs asked
  # for: the other revisions' documents are never read.
  defp revision_column(_tenant_id, [], _column, _keep?), do: {:ok, %{}}

  defp revision_column(tenant_id, pairs, column, keep?) do
    pairs = Enum.uniq(pairs)
    ids = Enum.map(pairs, fn {id, _revision} -> Ecto.UUID.dump!(id) end)
    revisions = Enum.map(pairs, fn {_id, revision} -> revision end)

    case SQL.query(
           Repo,
           """
           SELECT DISTINCT ON (v.version_source_id, p.revision)
                  v.version_source_id, p.revision, #{column}
           FROM unnest($2::uuid[], $3::bigint[]) AS p(id, revision)
           JOIN api_definitions_versions v
             ON v.version_source_id = p.id AND (v.changes ->> 'revision')::bigint = p.revision
           WHERE v.tenant_id = $1 AND v.version_action_type <> 'destroy'
           ORDER BY v.version_source_id, p.revision, v.version_inserted_at DESC
           """,
           [Ecto.UUID.dump!(tenant_id), ids, revisions]
         ) do
      {:ok, %{rows: rows}} ->
        values =
          for [id, revision, value] <- rows,
              keep?.(value),
              into: %{},
              do: {{Ecto.UUID.load!(id), revision}, value}

        {:ok, values}

      {:error, error} ->
        ReadFailures.note("API definition revisions", error)

        Logger.error(
          "Failed to read API definition revisions of tenant #{tenant_id}: #{inspect(error)}"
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
        ReadFailures.note("the API definitions", error)

        Logger.error(
          "Failed to list the API definitions of tenant #{tenant_id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end
end
