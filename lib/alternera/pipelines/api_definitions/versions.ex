defmodule Alternera.Pipelines.ApiDefinitions.Versions do
  @moduledoc """
  Released versions of API definitions and schema libraries
  (`Pipelines.ApiDefinitionRelease`): making one (`release/4`), and
  picking the one a link's version range names (`resolve/4`).

  ## Making a release

  The definition is read as stored, under a lock on its row. The release
  holds its document and base path, and every registry schema it reaches
  with its body:

    * a schema of the definition's own namespace as it is stored; all of
      them, so a reference to one of them with a version reads it even when
      the document does not;
    * a schema of another namespace from that namespace's release: the
      document lists the releases it was written against under
      `x-alternera-dependencies` (`common: ^2.1`), each a range
      (`Pipelines.Semver`), and the highest release that matches is taken.
      A schema that release reached from a third namespace comes with it.

  It is refused when a dependency says `draft` or matches no release, when
  a schema it reaches is in no release it depends on, or when two of its
  dependencies hold different revisions of one schema.

  ## Picking a release

  A range picks the highest release of the definition it matches. Which
  releases count depends on the traffic, as for schemas (`SchemaRegistry`):
  every one for traffic in an environment that follows saves, pipeline tests, the save checks and live
  traffic without release control; with release control on, live traffic
  sees only the releases made before the active pipeline release went live
  (`cutoff/2`), so a new definition release reaches it with the next
  pipeline release, and a rollback goes back to what its release saw.
  """

  require Logger

  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Pipelines.ApiDefinitionRelease
  alias Alternera.Pipelines.ApiDefinitions
  alias Alternera.Pipelines.ApiExamples
  alias Alternera.Pipelines.ReadFailures
  alias Alternera.Pipelines.Releases
  alias Alternera.Pipelines.SchemaRegistry
  alias Alternera.Pipelines.SchemaRegistry.Closure
  alias Alternera.Pipelines.Semver
  alias Alternera.Repo
  alias Alternera.SystemActor
  alias Ecto.Adapters.SQL

  @dependencies_key "x-alternera-dependencies"
  @max_schemas 2_000

  @type entry :: %{
          id: String.t(),
          api_definition_id: String.t(),
          name: String.t(),
          namespace: String.t(),
          version: String.t(),
          inserted_at: DateTime.t()
        }

  @doc "The document key that lists a definition's dependencies."
  @spec dependencies_key() :: String.t()
  def dependencies_key, do: @dependencies_key

  @doc """
  The dependencies `document` lists (`x-alternera-dependencies`):
  `{:ok, %{namespace => range}}`, or `{:error, message}` when the key holds
  something other than a map of names to text.
  """
  @spec dependencies(term()) :: {:ok, %{String.t() => String.t()}} | {:error, String.t()}
  def dependencies(%{@dependencies_key => deps}) when is_map(deps) do
    if Enum.all?(deps, fn {key, value} -> is_binary(key) and is_binary(value) end),
      do: {:ok, deps},
      else: {:error, "#{@dependencies_key} maps a namespace to a version range (common: ^2.1)"}
  end

  def dependencies(%{@dependencies_key => nil}), do: {:ok, %{}}

  def dependencies(%{@dependencies_key => _other}),
    do: {:error, "#{@dependencies_key} maps a namespace to a version range (common: ^2.1)"}

  def dependencies(_document), do: {:ok, %{}}

  # ---- Making a release -------------------------------------------------------

  @doc """
  Releases the definition `definition_id` of `tenant_id` as stored, under
  `version` (`MAJOR.MINOR.PATCH`). `opts`: `:notes`, `:actor` (who
  releases; the system actor without one). `{:ok, release}` or `{:error,
  message}` (logged when it is not the user's to fix).
  """
  @spec release(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, ApiDefinitionRelease.t()} | {:error, String.t()}
  def release(tenant_id, definition_id, version, opts \\ []) do
    actor = Keyword.get(opts, :actor) || SystemActor.new()
    version = if is_binary(version), do: String.trim(version), else: version

    # The resource's own hook drops the prepared pipelines inside this
    # transaction, before the release is visible: a request in between
    # would prepare without it and keep that. Dropped again once committed.
    tenant_id
    |> release_in_transaction(definition_id, version, opts, actor)
    |> tap(fn
      {:ok, _release} -> saved(tenant_id)
      {:error, _message} -> :ok
    end)
  end

  defp release_in_transaction(tenant_id, definition_id, version, opts, actor) do
    Repo.transaction(fn ->
      with {:ok, _version} <- Semver.parse(version),
           {:ok, definition} <- locked_definition(tenant_id, definition_id),
           :ok <- new_version(tenant_id, definition, version),
           {:ok, attrs} <- contents(tenant_id, definition) do
        attrs
        |> Map.merge(%{
          tenant_id: tenant_id,
          api_definition_id: definition.id,
          version: version,
          notes: Keyword.get(opts, :notes),
          released_by_id: user_id(actor)
        })
        |> then(&Ash.Changeset.for_create(ApiDefinitionRelease, :create, &1, actor: actor))
        # Its `saved/3` hook drops the prepared pipelines here, inside the
        # transaction, on purpose (see `release/4`): no warning about it.
        |> Ash.Changeset.set_context(%{warn_on_transaction_hooks?: false})
        |> Ash.create(tenant: tenant_id)
        |> case do
          {:ok, release} ->
            release

          {:error, error} ->
            Logger.error(
              "Failed to release API definition #{definition.name} #{version} of tenant " <>
                "#{tenant_id}: #{inspect(error)}"
            )

            Repo.rollback(error_message(error))
        end
      else
        {:error, message} -> Repo.rollback(message)
      end
    end)
  end

  defp user_id(%{id: id, system: true}) when is_binary(id), do: nil
  defp user_id(%Alternera.Accounts.User{id: id}), do: id
  defp user_id(_actor), do: nil

  defp error_message(%{errors: [%{message: message} | _]}) when is_binary(message), do: message
  defp error_message(error), do: Exception.message(error)

  defp locked_definition(tenant_id, definition_id) do
    with {:ok, _locked} <-
           SQL.query(
             Repo,
             "SELECT 1 FROM api_definitions WHERE id = $1 AND tenant_id = $2 FOR UPDATE",
             [Ecto.UUID.dump!(definition_id), Ecto.UUID.dump!(tenant_id)]
           ),
         {:ok, %ApiDefinition{} = definition} <-
           Ash.get(ApiDefinition, definition_id,
             actor: SystemActor.new(),
             tenant: tenant_id,
             not_found_error?: false
           ) do
      {:ok, definition}
    else
      {:ok, nil} ->
        {:error, "there is no such API definition"}

      {:error, error} ->
        ReadFailures.note("API definition", error)

        Logger.error(
          "Failed to read API definition #{definition_id} of tenant #{tenant_id} to release " <>
            "it: #{inspect(error)}"
        )

        {:error, "the API definition could not be read"}
    end
  end

  defp new_version(tenant_id, definition, version) do
    case index(tenant_id) do
      {:ok, entries} ->
        if Enum.any?(entries, &(&1.api_definition_id == definition.id and &1.version == version)),
          do: {:error, "#{definition.name} #{version} is released already"},
          else: :ok

      :error ->
        {:error, "the releases could not be read"}
    end
  end

  @doc """
  What a release of `definition` holds as the tenant's registry and
  releases stand now (see the moduledoc): `{:ok, attrs}` with `name`,
  `namespace`, `revision`, `base_path`, `document`, `schemas`, `examples`
  (the definition's `ApiExample`s as stored, `%{"operation", "key",
  "revision", "body"}` by operation and key) and `dependencies`, or
  `{:error, message}`. Also the preview of a release.

  `shared`, for many definitions of one tenant read together
  (`shared/1`): the tenant-wide reads made once for all of them.
  """
  @spec contents(String.t(), ApiDefinition.t(), map()) :: {:ok, map()} | {:error, String.t()}
  def contents(tenant_id, definition, shared \\ %{}) do
    with {:ok, ranges} <- dependencies(definition.document),
         {:ok, deps} <- dependency_releases(tenant_id, definition.namespace, ranges, shared),
         {:ok, revisions} <- shared_or(shared, :revisions, fn -> current_revisions(tenant_id) end),
         {:ok, schemas} <- reach_all(tenant_id, definition, revisions, deps, shared),
         {:ok, examples} <- examples(tenant_id, definition) do
      {:ok,
       %{
         name: definition.name,
         namespace: definition.namespace,
         revision: definition.revision,
         base_path: definition.base_path,
         document: definition.document,
         schemas: schemas,
         examples: examples,
         dependencies: Map.new(deps, fn {namespace, release} -> {namespace, release.version} end)
       }}
    end
  end

  @typedoc """
  One way a release made now (`contents/2`) differs from an earlier one:
  its document (with the revisions of both sides), its namespace, its base
  path, a schema it holds (its revision on each side, `nil` on the side
  that lacks it), or a dependency's release.
  """
  @type change ::
          {:document, pos_integer(), pos_integer()}
          | {:namespace, String.t(), String.t()}
          | {:base_path, String.t() | nil, String.t() | nil}
          | {:schema, String.t(), pos_integer() | nil, pos_integer() | nil}
          | {:example, String.t(), pos_integer() | nil, pos_integer() | nil}
          | {:dependency, String.t(), String.t() | nil, String.t() | nil}

  @doc """
  How a release holding `attrs` (`contents/2`) would differ from `release`,
  document first, then namespace, base path, schemas and dependencies by
  name: `[]` when it would hold the same.

  Everything is compared by content, not by revision: a definition or a
  schema saved with a change and then saved back as it was takes new
  revisions, yet a release of it would hold what `release` holds. The
  definition's revision also counts saves of fields a release does not
  hold (its hosts). A schema is named with the revisions of both sides.
  """
  @spec changes_since(ApiDefinitionRelease.t(), map()) :: [change()]
  def changes_since(%ApiDefinitionRelease{} = release, attrs) do
    document =
      if release.document == attrs.document,
        do: [],
        else: [{:document, release.revision, attrs.revision}]

    namespace =
      if release.namespace == attrs.namespace,
        do: [],
        else: [{:namespace, release.namespace, attrs.namespace}]

    base_path =
      if release.base_path == attrs.base_path,
        do: [],
        else: [{:base_path, release.base_path, attrs.base_path}]

    document ++
      namespace ++
      base_path ++
      changed_schemas(release.schemas || %{}, attrs.schemas) ++
      changed_examples(release.examples || [], Map.get(attrs, :examples, [])) ++
      for {namespace, from, to} <- differing(release.dependencies || %{}, attrs.dependencies),
          do: {:dependency, namespace, from, to}
  end

  # A schema whose body differs, or that one side lacks, by name.
  defp changed_schemas(old, new) do
    old
    |> Map.keys()
    |> Enum.concat(Map.keys(new))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.flat_map(fn name ->
      from = Map.get(old, name)
      to = Map.get(new, name)

      if body(from) == body(to),
        do: [],
        else: [{:schema, name, revision(from), revision(to)}]
    end)
  end

  # An example whose body differs, or that one side lacks, by operation and key.
  defp changed_examples(old, new) do
    by_scenario = fn list -> Map.new(list, &{"#{&1["operation"]} #{&1["key"]}", &1}) end
    old = by_scenario.(old)
    new = by_scenario.(new)

    old
    |> Map.keys()
    |> Enum.concat(Map.keys(new))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.flat_map(fn label ->
      from = Map.get(old, label)
      to = Map.get(new, label)

      if body(from) == body(to),
        do: [],
        else: [{:example, label, revision(from), revision(to)}]
    end)
  end

  defp body(nil), do: nil
  defp body(entry), do: Map.get(entry, "body")

  defp revision(nil), do: nil
  defp revision(entry), do: Map.get(entry, "revision")

  # `{key, old value, new value}` for each key whose value differs, by key.
  defp differing(old, new) do
    old
    |> Map.keys()
    |> Enum.concat(Map.keys(new))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.flat_map(fn key ->
      from = Map.get(old, key)
      to = Map.get(new, key)
      if from == to, do: [], else: [{key, from, to}]
    end)
  end

  @doc "A change (`changes_since/2`) in words: `schema shop/Rates changed (revision 2 → 3)`."
  @spec describe_change(change()) :: String.t()
  def describe_change({:document, from, to}), do: "document changed (revision #{from} → #{to})"
  def describe_change({:namespace, from, to}), do: "namespace #{from} → #{to}"
  def describe_change({:base_path, from, to}), do: "base path #{path(from)} → #{path(to)}"
  def describe_change({:schema, name, nil, to}), do: "schema #{name} added (revision #{to})"

  def describe_change({:schema, name, from, nil}),
    do: "schema #{name} removed (was revision #{from})"

  def describe_change({:schema, name, from, to}),
    do: "schema #{name} changed (revision #{from} → #{to})"

  def describe_change({:example, label, nil, to}), do: "example #{label} added (revision #{to})"

  def describe_change({:example, label, from, nil}),
    do: "example #{label} removed (was revision #{from})"

  def describe_change({:example, label, from, to}),
    do: "example #{label} changed (revision #{from} → #{to})"

  def describe_change({:dependency, namespace, nil, to}), do: "takes #{namespace} #{to}"

  def describe_change({:dependency, namespace, from, nil}),
    do: "no longer takes #{namespace} #{from}"

  def describe_change({:dependency, namespace, from, to}),
    do: "takes #{namespace} #{to} instead of #{from}"

  defp path(nil), do: "none"
  defp path(path), do: path

  defp examples(tenant_id, definition) do
    case ApiExamples.rows(tenant_id, definition.id) do
      {:ok, rows} ->
        {:ok,
         for(
           row <- rows,
           do: %{
             "operation" => row.operation,
             "key" => row.key,
             "revision" => row.revision,
             "body" => row.body
           }
         )}

      # Logged by `rows/2`.
      {:error, _error} ->
        {:error, "the definition's examples could not be read"}
    end
  end

  @doc """
  The tenant-wide reads `contents/3` makes, made once to be shared by
  many calls: `{:ok, shared}` or `{:error, message}` (logged by the reads).
  """
  @spec shared(String.t()) :: {:ok, map()} | {:error, String.t()}
  def shared(tenant_id) do
    with {:ok, entries} <- index_or_message(tenant_id),
         {:ok, revisions} <- current_revisions(tenant_id) do
      {:ok,
       %{
         index: entries,
         revisions: revisions,
         stored: SchemaRegistry.snapshot(tenant_id, :newest)
       }}
    end
  end

  defp shared_or(shared, key, read) do
    case Map.fetch(shared, key) do
      {:ok, value} -> {:ok, value}
      :error -> read.()
    end
  end

  defp current_revisions(tenant_id) do
    case SchemaRegistry.current_revisions(tenant_id) do
      {:ok, revisions} -> {:ok, revisions}
      # Logged by `current_revisions/1`.
      {:error, _error} -> {:error, "the registry could not be read"}
    end
  end

  # `%{namespace => full release}` for each dependency.
  defp dependency_releases(tenant_id, own, ranges, shared) do
    with {:ok, entries} <- shared_or(shared, :index, fn -> index_or_message(tenant_id) end) do
      Enum.reduce_while(Enum.sort(ranges), {:ok, %{}}, fn {namespace, range}, {:ok, acc} ->
        with :ok <- not_own(namespace, own),
             :ok <- released_range(namespace, range),
             {:ok, entry} <- pick(entries, {:namespace, namespace}, range, nil),
             {:ok, release} <- fetch(tenant_id, entry.id) do
          {:cont, {:ok, Map.put(acc, namespace, release)}}
        else
          {:error, message} -> {:halt, {:error, "#{@dependencies_key}: #{message}"}}
        end
      end)
    end
  end

  defp not_own(namespace, namespace), do: {:error, "#{namespace} is this definition's own"}
  defp not_own(_namespace, _own), do: :ok

  defp released_range(namespace, range) do
    if Semver.draft?(range),
      do: {:error, "#{namespace} says draft: a release depends on released versions only"},
      else: :ok
  end

  # Every schema the release holds: its own namespace's, and through the
  # document and their bodies, the ones they reach.
  defp reach_all(tenant_id, definition, revisions, deps, shared) do
    own = ApiDefinitions.schema_names(tenant_id, definition.namespace)
    stored = Map.get_lazy(shared, :stored, fn -> SchemaRegistry.snapshot(tenant_id, :newest) end)
    start = Enum.uniq(own ++ ApiDefinitions.document_references(definition.document))
    reach(start, %{definition: definition, revisions: revisions, deps: deps, stored: stored}, %{})
  end

  defp reach([], _context, found), do: {:ok, found}

  defp reach([name | rest], context, found) when is_map_key(found, name),
    do: reach(rest, context, found)

  defp reach(_names, _context, found) when map_size(found) >= @max_schemas,
    do: {:error, "the release reaches more than #{@max_schemas} schemas"}

  defp reach([name | rest], context, found) do
    case schema_for(name, context) do
      {:ok, revision, body} ->
        entry = %{"revision" => revision, "body" => body}
        reach(Closure.references(body) ++ rest, context, Map.put(found, name, entry))

      {:error, message} ->
        {:error, message}
    end
  end

  defp schema_for(name, %{definition: definition} = context) do
    namespace = ApiDefinitions.namespace_of(name)

    cond do
      namespace == definition.namespace ->
        with {:ok, body} <- context.stored.(name),
             {:ok, revision} <- Map.fetch(context.revisions, name) do
          {:ok, revision, body}
        else
          _missing -> {:error, "no schema named #{name} in the registry"}
        end

      Map.has_key?(context.deps, namespace) ->
        release = Map.fetch!(context.deps, namespace)

        case Map.fetch(release.schemas, name) do
          {:ok, %{"revision" => revision, "body" => body}} -> {:ok, revision, body}
          :error -> {:error, "#{namespace} #{release.version} has no schema #{name}"}
        end

      true ->
        through_dependencies(name, namespace, context.deps)
    end
  end

  # A schema of a namespace the definition does not list: one a dependency
  # brought with it.
  defp through_dependencies(name, namespace, deps) do
    holders =
      for {_namespace, release} <- Enum.sort(deps),
          %{"revision" => revision, "body" => body} <- [Map.get(release.schemas, name)],
          do: {release, revision, body}

    case Enum.uniq_by(holders, fn {_release, revision, _body} -> revision end) do
      [] ->
        {:error,
         "it refers to #{name}: list #{namespace || name} under #{@dependencies_key} " <>
           "with the version it was written against"}

      [{_release, revision, body}] ->
        {:ok, revision, body}

      several ->
        shown =
          Enum.map_join(several, ", ", fn {release, revision, _body} ->
            "#{release.namespace} #{release.version} has revision #{revision}"
          end)

        {:error,
         "its dependencies hold different revisions of #{name} (#{shown}): list " <>
           "#{namespace} under #{@dependencies_key}"}
    end
  end

  # ---- Picking a release --------------------------------------------------------

  @doc """
  Every release of the tenant, without its document and schemas, newest
  first: `{:ok, entries}` or `:error` (logged).
  """
  @spec index(String.t()) :: {:ok, [entry()]} | :error
  def index(tenant_id) do
    case SQL.query(
           Repo,
           """
           SELECT id, api_definition_id, name, namespace, version, inserted_at
           FROM api_definition_releases WHERE tenant_id = $1
           ORDER BY inserted_at DESC
           """,
           [Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: rows}} ->
        {:ok,
         Enum.map(rows, fn [id, definition_id, name, namespace, version, inserted_at] ->
           %{
             id: Ecto.UUID.load!(id),
             api_definition_id: Ecto.UUID.load!(definition_id),
             name: name,
             namespace: namespace,
             version: version,
             inserted_at: utc(inserted_at)
           }
         end)}

      {:error, error} ->
        ReadFailures.note("the API definition releases", error)

        Logger.error(
          "Failed to read the API definition releases of tenant #{tenant_id}: " <>
            inspect(error)
        )

        :error
    end
  end

  defp utc(%NaiveDateTime{} = at), do: DateTime.from_naive!(at, "Etc/UTC")
  defp utc(at), do: at

  defp index_or_message(tenant_id) do
    case index(tenant_id) do
      {:ok, entries} -> {:ok, entries}
      :error -> {:error, "the releases could not be read"}
    end
  end

  @doc """
  The release of `entries` that `range` picks among those of a definition
  (`{:definition, id}`) or a namespace (`{:namespace, namespace}`), made at
  or before `cutoff` (nil: every one). `range` may also be `ns=version`,
  the exact release of namespace `ns` that a released schema's own
  references are read from (`SchemaRegistry`). `{:ok, entry}` or `{:error,
  message}`.
  """
  @spec pick(
          [entry()],
          {:definition, String.t()} | {:namespace, String.t()},
          String.t(),
          DateTime.t() | nil
        ) :: {:ok, entry()} | {:error, String.t()}
  def pick(entries, owner, range, cutoff) do
    case String.split(range, "=", parts: 2) do
      [namespace, version] ->
        entries
        |> Enum.find(&(&1.namespace == namespace and &1.version == version))
        |> case do
          nil -> {:error, "#{namespace} has no release #{version}"}
          entry -> {:ok, entry}
        end

      [_range] ->
        candidates =
          Enum.filter(entries, &(owned?(&1, owner) and made_by?(&1, cutoff)))

        case Semver.best(Enum.map(candidates, & &1.version), range) do
          {:ok, version} -> {:ok, Enum.find(candidates, &(&1.version == version))}
          :none -> {:error, no_release(entries, owner, range, cutoff)}
          {:error, message} -> {:error, message}
        end
    end
  end

  defp owned?(entry, {:definition, id}), do: entry.api_definition_id == id
  defp owned?(entry, {:namespace, namespace}), do: entry.namespace == namespace

  defp made_by?(_entry, nil), do: true
  defp made_by?(entry, cutoff), do: DateTime.compare(entry.inserted_at, cutoff) != :gt

  defp no_release(entries, owner, range, cutoff) do
    named =
      case owner do
        {:namespace, namespace} ->
          namespace

        {:definition, id} ->
          Enum.find_value(entries, "the API definition", &(&1.api_definition_id == id && &1.name))
      end

    if cutoff != nil and Enum.any?(entries, &owned?(&1, owner)),
      do: "no release of #{named} that the active pipeline release saw matches #{range}",
      else: "no release of #{named} matches #{range}"
  end

  @doc """
  The newest time a release may have been made to count for `source`
  traffic of `tenant_id` (see the moduledoc): `{:ok, nil}` when every
  release counts, `{:ok, time}`, or `:error` (logged).
  """
  @spec cutoff(String.t(), :newest | :live | {:release, map()}) ::
          {:ok, DateTime.t() | nil} | :error
  def cutoff(_tenant_id, :newest), do: {:ok, nil}

  # An environment's release (`Pipelines.EnvironmentReleases`): the time
  # it saw the API releases, as for the active release.
  def cutoff(_tenant_id, {:release, release}),
    do: {:ok, release.api_releases_as_of || release.inserted_at}

  def cutoff(tenant_id, :live) do
    if Releases.control?(tenant_id), do: active_cutoff(tenant_id), else: {:ok, nil}
  end

  defp active_cutoff(tenant_id) do
    case SQL.query(
           Repo,
           """
           SELECT coalesce(api_releases_as_of, inserted_at) FROM pipeline_releases
           WHERE tenant_id = $1 AND activated_at IS NOT NULL
           ORDER BY activated_at DESC LIMIT 1
           """,
           [Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: [[%DateTime{} = at]]}} ->
        {:ok, at}

      {:ok, %{rows: [[%NaiveDateTime{} = at]]}} ->
        {:ok, DateTime.from_naive!(at, "Etc/UTC")}

      {:ok, %{rows: []}} ->
        {:ok, nil}

      {:error, error} ->
        ReadFailures.note("the active release", error)

        Logger.error(
          "Failed to read the active release of tenant #{tenant_id}: #{inspect(error)}"
        )

        :error
    end
  end

  @doc """
  The release `range` picks for the definition `definition_id` of
  `tenant_id`, for `source` traffic, read whole: `{:ok, release}` or
  `{:error, message}`.
  """
  @spec resolve(String.t(), String.t(), String.t(), :newest | :live) ::
          {:ok, ApiDefinitionRelease.t()} | {:error, String.t()}
  def resolve(tenant_id, definition_id, range, source) do
    with {:ok, entries} <- index_or_message(tenant_id),
         {:ok, cutoff} <- cutoff_or_message(tenant_id, source),
         {:ok, entry} <- pick(entries, {:definition, definition_id}, range, cutoff) do
      fetch(tenant_id, entry.id)
    end
  end

  defp cutoff_or_message(tenant_id, source) do
    case cutoff(tenant_id, source) do
      {:ok, cutoff} -> {:ok, cutoff}
      :error -> {:error, "the active release could not be read"}
    end
  end

  @doc "Release `id` of `tenant_id`, whole: `{:ok, release}` or `{:error, message}` (logged)."
  @spec fetch(String.t(), String.t()) :: {:ok, ApiDefinitionRelease.t()} | {:error, String.t()}
  def fetch(tenant_id, id) do
    case Ash.get(ApiDefinitionRelease, id,
           actor: SystemActor.new(),
           tenant: tenant_id,
           not_found_error?: false
         ) do
      {:ok, %ApiDefinitionRelease{} = release} ->
        {:ok, release}

      {:ok, nil} ->
        {:error, "the release is gone"}

      {:error, error} ->
        ReadFailures.note("API definition release", error)

        Logger.error(
          "Failed to read API definition release #{id} of tenant #{tenant_id}: #{inspect(error)}"
        )

        {:error, "the release could not be read"}
    end
  end

  @doc """
  The body of `name` as release `release_id` holds it: `{:ok, body}` or
  `:error` (a failed read logged). Reads that one schema, not the release.
  """
  @spec schema_body(String.t(), String.t(), String.t()) :: {:ok, map()} | :error
  def schema_body(tenant_id, release_id, name) do
    case SQL.query(
           Repo,
           "SELECT schemas -> $3 -> 'body' FROM api_definition_releases " <>
             "WHERE tenant_id = $1 AND id = $2",
           [Ecto.UUID.dump!(tenant_id), Ecto.UUID.dump!(release_id), name]
         ) do
      {:ok, %{rows: [[%{} = body]]}} ->
        {:ok, body}

      {:ok, _none} ->
        :error

      {:error, error} ->
        ReadFailures.note("schema", error)

        Logger.error(
          "Failed to read schema #{name} of release #{release_id} of tenant #{tenant_id}: " <>
            inspect(error)
        )

        :error
    end
  end

  @doc "A lookup (`Closure.lookup()`) of the schemas `release` holds."
  @spec lookup(ApiDefinitionRelease.t()) :: Closure.lookup()
  def lookup(%ApiDefinitionRelease{schemas: schemas}) do
    fn name ->
      case Map.fetch(schemas, name) do
        {:ok, %{"body" => %{} = body}} -> {:ok, body}
        _missing -> :error
      end
    end
  end

  @doc """
  The releases of the definition `definition_id`, newest version first:
  `{:ok, releases}` (whole) or `{:error, error}` (logged).
  """
  @spec list_for_definition(String.t(), String.t(), term()) ::
          {:ok, [ApiDefinitionRelease.t()]} | {:error, term()}
  def list_for_definition(tenant_id, definition_id, actor) do
    case ApiDefinitionRelease.list_for_definition(tenant_id, definition_id,
           actor: actor,
           tenant: tenant_id
         ) do
      {:ok, releases} ->
        {:ok, Enum.sort_by(releases, &Semver.sort_key(&1.version), :desc)}

      {:error, error} ->
        ReadFailures.note("the releases of API definition", error)

        Logger.error(
          "Failed to list the releases of API definition #{definition_id} of tenant " <>
            "#{tenant_id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  @doc """
  After a release is written: the tenant's prepared pipelines are dropped,
  so a range picks it up, and the pages listing definitions told
  (`ApiDefinitions.saved/1`).
  """
  @spec saved(String.t()) :: :ok
  def saved(tenant_id), do: ApiDefinitions.saved(tenant_id)
end
