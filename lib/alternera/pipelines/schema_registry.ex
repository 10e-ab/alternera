defmodule Alternera.Pipelines.SchemaRegistry do
  @moduledoc """
  The tenant's stored schemas (`Pipelines.Schema`) as a pipeline reads
  them: a step field marked `json_schema:` in its plugin's
  `settings_schema/0` has its `{"$ref": "registry:<name>"}` references
  resolved here, when the pipeline is prepared (`Runner.Prepare`), so the
  plugin sees one self-contained schema (`SchemaRegistry.Closure`) and the
  request path looks nothing up.

  Which body a name stands for depends on who the pipeline is prepared
  for (`lookup/2`):

  * `:newest`: the stored row. Traffic in an environment that follows
    saves, pipeline tests and the save checks read it, and so does live traffic without release control.
  * `:live`: with release control on, the revision the active release
    pinned (`PipelineRelease.pinned_schemas`, every schema of the tenant at
    the moment the release was made), read from the schema's versions, so
    a schema edit reaches live traffic only with a release, and a rollback
    brings back the bodies its release was made with. A release made
    before schemas were pinned pins none; the stored rows stand in.

  A reference may carry a version: `registry:orders/Order@^1.4` reads
  `orders/Order` from the release of `orders` that the range picks
  (`ApiDefinitions.Versions`), with the bodies it reaches as that release
  holds them; `@draft` reads the name as above. With release control on,
  live traffic picks among the releases the active pipeline release saw
  (`Versions.cutoff/2`).

  A save drops the tenant's prepared pipelines on every node (`saved/1`),
  so the next request prepares them with the new body.
  """

  require Logger

  alias Alternera.Pipelines.ApiDefinitions
  alias Alternera.Pipelines.ApiDefinitions.Versions
  alias Alternera.Pipelines.Changes.ClearCacheAfterChange
  alias Alternera.Pipelines.PipelineRelease
  alias Alternera.Pipelines.ReadFailures
  alias Alternera.Pipelines.Releases
  alias Alternera.Pipelines.Schema
  alias Alternera.Pipelines.SchemaRegistry.Closure
  alias Alternera.Pipelines.SchemaRegistry.UsedBy
  alias Alternera.Pipelines.Semver
  alias Alternera.Plugin.Provisional.JsonSchema
  alias Alternera.Repo
  alias Alternera.SystemActor
  alias Ecto.Adapters.SQL

  require Ash.Query

  @typedoc """
  Whose schemas: `:newest` the stored rows, `:live` what live traffic
  reads (the active release's pins under release control), `{:release,
  release}` what the traffic of an environment that release is active in
  reads (`Pipelines.EnvironmentReleases`): its pins, or the stored rows
  when it pinned none.
  """
  @type source :: :newest | :live | {:release, PipelineRelease.t()}

  @doc """
  A lookup from a name to its body for `Closure.resolve/2`, for a pipeline
  prepared for `source` traffic of `tenant_id`. Without a tenant every name
  is missing.
  """
  @spec lookup(String.t() | nil, source()) :: Closure.lookup()
  def lookup(nil, _source), do: fn _name -> :error end

  def lookup(tenant_id, source),
    do: versioned(tenant_id, source, stored_lookup(tenant_id, source), :lazy)

  defp stored_lookup(tenant_id, :newest), do: &newest_body(tenant_id, &1)

  # The active release's pins are read when a name is asked for, not when
  # the lookup is made: most lookups are asked for no name. A lookup asked
  # for several names reads the pins for each, so a caller that resolves
  # many reads ahead with `snapshot/2` or `with_snapshot/3`, as
  # `Runner.Prepare` does for each pipeline it prepares.
  defp stored_lookup(tenant_id, :live), do: &live_body(tenant_id, &1)

  defp stored_lookup(tenant_id, {:release, %{pinned_schemas: nil}}),
    do: &newest_body(tenant_id, &1)

  defp stored_lookup(tenant_id, {:release, %{pinned_schemas: pins}}),
    do: &pinned_body(tenant_id, pins, &1)

  defp live_body(tenant_id, name) do
    case pinned(tenant_id) do
      {:ok, nil} -> newest_body(tenant_id, name)
      {:ok, by_name} -> pinned_body(tenant_id, by_name, name)
      # Logged by `pinned/1`. Every name is missing: the steps that refer to
      # the registry do not run, rather than run a body nobody released.
      :error -> :error
    end
  end

  # ---- References with a version ---------------------------------------------

  # `base` with the names that carry a version (`Closure.split_version/1`)
  # read from a release (`ApiDefinitions.Versions`): `@draft` is the name
  # alone; a range picks the release of the name's namespace, for `source`
  # traffic. A released body's own references are pinned to that release
  # (`ns=version`), so its closure is the release's. The releases are listed
  # at once for a list's read-ahead (`:eager`). A lookup (`:lazy`) lists
  # them for each versioned name it is asked for, and for none when it is
  # asked for none: it cannot keep what it read between calls, and it is
  # made for each pipeline prepared, most of which name no version.
  defp versioned(tenant_id, source, base, mode) do
    releases =
      case mode do
        :eager -> constant(release_index(tenant_id, source))
        :lazy -> fn -> release_index(tenant_id, source) end
        {:once, table} -> fn -> release_index_once(table, tenant_id, source) end
      end

    fn name ->
      case Closure.split_version(name) do
        {_plain, nil} ->
          base.(name)

        {plain, version} ->
          if Semver.draft?(version),
            do: base.(plain),
            else: released_body(tenant_id, plain, version, releases.())
      end
    end
  end

  defp constant(value), do: fn -> value end

  defp release_index_once(table, tenant_id, source) do
    case row(table, :releases) do
      {:ok, index} ->
        index

      :error ->
        index = release_index(tenant_id, source)
        :ets.insert(table, {:releases, index})
        index
    end
  end

  defp release_index(tenant_id, source) do
    with {:ok, entries} <- Versions.index(tenant_id),
         {:ok, cutoff} <- Versions.cutoff(tenant_id, source) do
      {:ok, entries, cutoff}
    else
      # Logged by `index/1` or `cutoff/2`.
      :error -> {:error, "the releases could not be read"}
    end
  end

  defp released_body(_tenant_id, _plain, _version, {:error, message}), do: {:error, message}

  defp released_body(tenant_id, plain, version, {:ok, entries, cutoff}) do
    case ApiDefinitions.namespace_of(plain) do
      nil ->
        {:error, "a name without a namespace has no releases"}

      namespace ->
        with {:ok, entry} <- Versions.pick(entries, {:namespace, namespace}, version, cutoff),
             {:ok, body} <- release_schema(tenant_id, entry, plain) do
          {:ok, pin_references(body, "@#{entry.namespace}=#{entry.version}")}
        end
    end
  end

  defp release_schema(tenant_id, entry, name) do
    case Versions.schema_body(tenant_id, entry.id, name) do
      {:ok, body} -> {:ok, body}
      :error -> {:error, "#{entry.namespace} #{entry.version} has no schema #{name}"}
    end
  end

  @data_keywords ~w(const enum default examples)
  @named_keywords ~w(properties patternProperties $defs definitions dependentSchemas dependencies)

  @doc false
  # Every registry reference without a version in `schema` with `suffix`
  # after it; data keywords are left alone, as `Closure.references/1`
  # reads them.
  @spec pin_references(term(), String.t()) :: term()
  def pin_references(%{"$ref" => "registry:" <> name} = schema, suffix) do
    ref = if String.contains?(name, "@"), do: name, else: name <> suffix

    schema
    |> Map.delete("$ref")
    |> pin_references(suffix)
    |> Map.put("$ref", Closure.ref(ref))
  end

  def pin_references(schema, suffix) when is_map(schema) do
    Map.new(schema, fn
      {key, value} when key in @data_keywords ->
        {key, value}

      {key, named} when key in @named_keywords and is_map(named) ->
        {key, Map.new(named, fn {sub, value} -> {sub, pin_references(value, suffix)} end)}

      {key, value} ->
        {key, pin_references(value, suffix)}
    end)
  end

  def pin_references(list, suffix) when is_list(list),
    do: Enum.map(list, &pin_references(&1, suffix))

  def pin_references(other, _suffix), do: other

  @doc """
  `lookup/2` read ahead: every body a name may stand for, read at once (one
  query, and one for the active release's pins under release control), so
  a lookup is a map read, for a caller that walks many references. A
  tenant's whole list is prepared with `with_snapshot/3`, which reads the
  same only when a name is asked for. A failed read is logged and every
  name is missing, as in `lookup/2`.
  """
  @spec snapshot(String.t() | nil, source()) :: Closure.lookup()
  def snapshot(nil, _source), do: fn _name -> :error end

  def snapshot(tenant_id, source) do
    base =
      case stored_bodies(tenant_id, source) do
        {:ok, bodies, pins} ->
          read = {:read, pins != nil}
          pins = pins || %{}
          body = &Map.fetch(bodies, &1)
          pin = &Map.fetch(pins, &1)
          &stored_body(tenant_id, &1, read, body, pin)

        :error ->
          fn _name -> :error end
      end

    versioned(tenant_id, source, base, :eager)
  end

  @doc """
  `fun` given `snapshot/2`'s lookup, read on the first name it is asked
  for rather than up front: a whole list prepared with it reads no schema
  when none of its steps, parameters or definitions names one, and every
  body once when any does. What it read is kept for the length of `fun` in
  a table the caller owns, one row per name, so a lookup copies only the
  body it asks for, and the read is the caller's (its transaction, its
  sandbox). The table is deleted when `fun` returns; the lookup is not
  meant to be kept, and one called after answers every name missing, with
  an error logged. Returns what `fun` returns.
  """
  @spec with_snapshot(String.t() | nil, source(), (Closure.lookup() -> result)) :: result
        when result: term()
  def with_snapshot(nil, source, fun), do: fun.(snapshot(nil, source))

  def with_snapshot(tenant_id, source, fun) do
    table = :ets.new(__MODULE__, [:set, :public, read_concurrency: true])

    base = fn name ->
      stored_body(
        tenant_id,
        name,
        read_once(table, tenant_id, source),
        &row(table, {:body, &1}),
        &row(table, {:pin, &1})
      )
    end

    lookup = versioned(tenant_id, source, base, {:once, table})

    try do
      fun.(&kept_lookup(lookup, table, tenant_id, &1))
    after
      :ets.delete(table)
    end
  end

  # `lookup` of `name`, or missing (logged) once `with_snapshot/3`'s table
  # is gone: the lookup was kept past the list it was made for.
  defp kept_lookup(lookup, table, tenant_id, name) do
    if :ets.info(table, :id) == :undefined do
      Logger.error(
        "A schema lookup of tenant #{tenant_id} was called after its list was prepared; " <>
          "#{name} is missing"
      )

      :error
    else
      lookup.(name)
    end
  end

  defp read_once(table, tenant_id, source) do
    case :ets.lookup(table, :stored) do
      [{:stored, read}] ->
        read

      [] ->
        read =
          case stored_bodies(tenant_id, source) do
            {:ok, bodies, pins} ->
              :ets.insert(table, Enum.map(bodies, fn {name, body} -> {{:body, name}, body} end))
              :ets.insert(table, Enum.map(pins || %{}, fn {name, rev} -> {{:pin, name}, rev} end))
              {:read, pins != nil}

            :error ->
              :error
          end

        :ets.insert(table, {:stored, read})
        read
    end
  end

  defp row(table, key) do
    case :ets.lookup(table, key) do
      [{^key, value}] -> {:ok, value}
      [] -> :error
    end
  end

  # The bodies `source` traffic reads, by name, and the release's pins
  # under release control (nil without it): `{:ok, bodies, pins}`, or
  # `:error` (logged) when a read fails.
  defp stored_bodies(tenant_id, :newest) do
    case newest_bodies(tenant_id) do
      {:ok, bodies} -> {:ok, bodies, nil}
      :error -> :error
    end
  end

  defp stored_bodies(tenant_id, {:release, %{pinned_schemas: nil}}),
    do: stored_bodies(tenant_id, :newest)

  defp stored_bodies(tenant_id, {:release, %{pinned_schemas: pins}}),
    do: pinned_bodies(tenant_id, pins)

  defp stored_bodies(tenant_id, :live) do
    case pinned(tenant_id) do
      {:ok, nil} -> stored_bodies(tenant_id, :newest)
      {:ok, pins} -> pinned_bodies(tenant_id, pins)
      :error -> :error
    end
  end

  @doc """
  Every schema of the tenant as it is now, by name: its body and its text
  (`Schema.source`), for writing a document out with its schemas
  (`ApiDefinitions.SourceText.merge/4`). A failed read is logged.
  """
  @spec newest_sources(String.t()) ::
          {:ok, %{String.t() => %{body: map(), source: String.t()}}} | :error
  def newest_sources(tenant_id) do
    case SQL.query(
           Repo,
           "SELECT name, body, source FROM pipeline_schemas WHERE tenant_id = $1",
           [Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: rows}} ->
        {:ok, Map.new(rows, fn [name, body, source] -> {name, %{body: body, source: source}} end)}

      {:error, error} ->
        ReadFailures.note("the schemas", error)
        Logger.error("Failed to read the schemas of tenant #{tenant_id}: #{inspect(error)}")
        :error
    end
  end

  defp newest_bodies(tenant_id) do
    case SQL.query(
           Repo,
           "SELECT name, body FROM pipeline_schemas WHERE tenant_id = $1",
           [Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: rows}} ->
        {:ok, Map.new(rows, fn [name, body] -> {name, body} end)}

      {:error, error} ->
        ReadFailures.note("the schemas", error)
        Logger.error("Failed to read the schemas of tenant #{tenant_id}: #{inspect(error)}")
        :error
    end
  end

  defp pinned_bodies(_tenant_id, pins) when map_size(pins) == 0, do: {:ok, %{}, pins}

  defp pinned_bodies(tenant_id, pins) do
    {names, revisions} = pins |> Enum.to_list() |> Enum.unzip()

    case SQL.query(
           Repo,
           """
           SELECT DISTINCT ON (p.name) p.name, v.changes -> 'body'
           FROM unnest($2::text[], $3::bigint[]) AS p(name, revision)
           JOIN pipeline_schemas_versions v
             ON v.tenant_id = $1 AND v.changes ->> 'name' = p.name
            AND (v.changes ->> 'revision')::bigint = p.revision
            AND v.version_action_type <> 'destroy'
           ORDER BY p.name, v.version_inserted_at DESC
           """,
           [Ecto.UUID.dump!(tenant_id), names, revisions]
         ) do
      {:ok, %{rows: rows}} ->
        {:ok, Map.new(rows, fn [name, body] -> {name, body} end), pins}

      {:error, error} ->
        ReadFailures.note("the released schema revisions", error)

        Logger.error(
          "Failed to read the released schema revisions of tenant #{tenant_id}: " <>
            inspect(error)
        )

        :error
    end
  end

  # `name`'s body from what `snapshot/2` or `with_snapshot/3` read
  # (`{:read, pinned?}`, or `:error` when the read failed): `body` and `pin`
  # fetch one name. Without release control the stored row answers. Under
  # it, a name the release did not pin is missing, and one it pinned whose
  # revision has no version is an error worth a log line.
  defp stored_body(_tenant_id, _name, :error, _body, _pin), do: :error
  defp stored_body(_tenant_id, name, {:read, false}, body, _pin), do: body.(name)

  defp stored_body(tenant_id, name, {:read, true}, body, pin) do
    case {body.(name), pin.(name)} do
      {{:ok, %{} = found}, _pinned} ->
        {:ok, found}

      {_none, {:ok, revision}} ->
        Logger.error("No revision #{revision} of schema #{name} of tenant #{tenant_id}")
        :error

      {_none, :error} ->
        :error
    end
  end

  @doc """
  The stored body of `name` in `tenant_id`: `{:ok, body}` or `:error`.
  """
  @spec newest_body(String.t(), String.t()) :: {:ok, map()} | :error
  def newest_body(tenant_id, name) do
    case Schema.get_by_name(tenant_id, name, actor: SystemActor.new(), tenant: tenant_id) do
      {:ok, %Schema{body: body}} ->
        {:ok, body}

      {:ok, nil} ->
        :error

      {:error, error} ->
        ReadFailures.note("schema", error)
        Logger.error("Failed to read schema #{name} of tenant #{tenant_id}: #{inspect(error)}")
        :error
    end
  end

  @doc """
  What live traffic reads with release control on: `{:ok, %{name =>
  revision}}` from the active release, `{:ok, nil}` without release control
  or with an active release that pinned no schemas, or `:error` (logged).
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
    |> Ash.Query.select([:pinned_schemas])
    |> Ash.read_one(actor: SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, nil} ->
        {:ok, nil}

      {:ok, %PipelineRelease{pinned_schemas: pins}} ->
        {:ok, pins}

      {:error, error} ->
        ReadFailures.note("the active release", error)

        Logger.error(
          "Failed to read the active release of tenant #{tenant_id}: #{inspect(error)}"
        )

        :error
    end
  end

  defp pinned_body(tenant_id, by_name, name) do
    case Map.fetch(by_name, name) do
      {:ok, revision} -> revision_body(tenant_id, name, revision)
      :error -> :error
    end
  end

  @doc """
  The body `name` had at `revision`, from the schema's versions (kept after
  the schema is deleted): `{:ok, body}` or `:error`.
  """
  @spec revision_body(String.t(), String.t(), pos_integer()) :: {:ok, map()} | :error
  def revision_body(tenant_id, name, revision),
    do: revision_field(tenant_id, name, revision, "body")

  @doc """
  The text (`Schema.source`) `name` had at `revision`, as `revision_body/3`
  reads its body: `{:ok, source}` or `:error`.
  """
  @spec revision_source(String.t(), String.t(), pos_integer()) :: {:ok, String.t()} | :error
  def revision_source(tenant_id, name, revision),
    do: revision_field(tenant_id, name, revision, "source")

  @doc """
  The schemas as they were at the revisions asked for (`%{name =>
  revision}`), read from their versions (kept after a schema is deleted) in
  one query: `{:ok, %{name => snapshot}}` with string keys, a name not
  found at its revision left out, or `:error` (logged).

  Pins name a schema, not a row: a schema deleted and made again under the
  same name counts its revisions from the start. `as_of`, when the pins
  were taken, keeps the row that held the name then, not a later one with
  the same name and revision.
  """
  @spec revision_snapshots(String.t(), %{String.t() => pos_integer()}, DateTime.t() | nil) ::
          {:ok, %{String.t() => map()}} | :error
  def revision_snapshots(tenant_id, pins, as_of \\ nil)

  def revision_snapshots(_tenant_id, pins, _as_of) when map_size(pins) == 0, do: {:ok, %{}}

  def revision_snapshots(tenant_id, pins, as_of) do
    {names, revisions} = Enum.unzip(pins)

    case SQL.query(
           Repo,
           """
           SELECT DISTINCT ON (p.name) p.name, v.changes
           FROM unnest($2::text[], $3::bigint[]) AS p(name, revision)
           JOIN pipeline_schemas_versions v
             ON v.changes ->> 'name' = p.name AND (v.changes ->> 'revision')::bigint = p.revision
           WHERE v.tenant_id = $1 AND v.version_action_type <> 'destroy'
             AND ($4::timestamp IS NULL OR v.version_inserted_at <= $4::timestamp)
           ORDER BY p.name, v.version_inserted_at DESC
           """,
           [Ecto.UUID.dump!(tenant_id), names, revisions, naive(as_of)]
         ) do
      {:ok, %{rows: rows}} ->
        {:ok, for([name, %{} = changes] <- rows, into: %{}, do: {name, changes})}

      {:error, error} ->
        ReadFailures.note("schema revisions", error)
        Logger.error("Failed to read schema revisions of tenant #{tenant_id}: #{inspect(error)}")
        :error
    end
  end

  defp naive(nil), do: nil
  defp naive(%DateTime{} = at), do: DateTime.to_naive(at)
  defp naive(%NaiveDateTime{} = at), do: at

  defp revision_field(tenant_id, name, revision, field) do
    case SQL.query(
           Repo,
           """
           SELECT changes -> $4 FROM pipeline_schemas_versions
           WHERE tenant_id = $1 AND changes ->> 'name' = $2
             AND (changes ->> 'revision')::bigint = $3
             AND version_action_type <> 'destroy'
           ORDER BY version_inserted_at DESC
           LIMIT 1
           """,
           [Ecto.UUID.dump!(tenant_id), name, revision, field]
         ) do
      {:ok, %{rows: [[value]]}} when is_map(value) or is_binary(value) ->
        {:ok, value}

      {:ok, %{rows: _none}} ->
        Logger.error(
          "No #{field} at revision #{revision} of schema #{name} of tenant #{tenant_id}"
        )

        :error

      {:error, error} ->
        ReadFailures.note("revision", error)

        Logger.error(
          "Failed to read revision #{revision} of schema #{name} of tenant #{tenant_id}: " <>
            inspect(error)
        )

        :error
    end
  end

  @doc """
  Every schema of the tenant at its revision now, `%{name => revision}`:
  what a release pins. `{:ok, pins}` or `{:error, error}` (logged).
  """
  @spec current_revisions(String.t()) :: {:ok, %{String.t() => pos_integer()}} | {:error, term()}
  def current_revisions(tenant_id) do
    case SQL.query(
           Repo,
           "SELECT name, revision FROM pipeline_schemas WHERE tenant_id = $1",
           [Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: rows}} ->
        {:ok, Map.new(rows, fn [name, revision] -> {name, revision} end)}

      {:error, error} ->
        ReadFailures.note("the schemas", error)
        Logger.error("Failed to read the schemas of tenant #{tenant_id}: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc """
  The revision a new schema called `name` starts at: one past the highest
  any earlier schema of that name reached, so a name deleted and created
  again never repeats a revision a release pinned.
  """
  @spec first_revision(String.t(), String.t()) :: pos_integer()
  def first_revision(tenant_id, name) do
    case SQL.query(
           Repo,
           """
           SELECT max((changes ->> 'revision')::bigint) FROM pipeline_schemas_versions
           WHERE tenant_id = $1 AND changes ->> 'name' = $2
           """,
           [Ecto.UUID.dump!(tenant_id), name]
         ) do
      {:ok, %{rows: [[nil]]}} ->
        1

      {:ok, %{rows: [[max]]}} ->
        max + 1

      {:error, error} ->
        ReadFailures.note("the revisions of schema", error)

        Logger.error(
          "Failed to read the revisions of schema #{name} of tenant #{tenant_id}: " <>
            inspect(error)
        )

        raise "the revisions of schema #{name} could not be read"
    end
  end

  @doc """
  `settings` with every schema in a field `module` marks `json_schema:`
  resolved through `lookup`: `{:ok, settings}`, or `{:error, messages}`
  naming the field and why, as a plugin's `init/1` refuses.
  """
  @spec resolve_settings(module(), map(), Closure.lookup()) ::
          {:ok, map()} | {:error, [String.t()]}
  def resolve_settings(module, settings, lookup) when is_map(settings) do
    module
    |> schema_fields()
    |> Enum.reduce_while({:ok, settings}, fn {key, kind}, {:ok, acc} ->
      case resolve_field(Map.get(acc, key), kind, lookup) do
        {:ok, nil} -> {:cont, {:ok, acc}}
        {:ok, value} -> {:cont, {:ok, Map.put(acc, key, value)}}
        {:error, reason} -> {:halt, {:error, ["#{key}: #{reason}"]}}
      end
    end)
  end

  def resolve_settings(_module, settings, _lookup), do: {:ok, settings}

  @doc """
  The fields of `module` that hold JSON Schemas: `[{key, :one | :by_key}]`.
  """
  @spec schema_fields(module()) :: [{String.t(), :one | :by_key}]
  def schema_fields(module) do
    if function_exported?(module, :settings_schema, 0) do
      for %{key: key, json_schema: kind} <- module.settings_schema(),
          kind in [:one, :by_key],
          do: {key, kind}
    else
      []
    end
  end

  @doc """
  The registry names the settings' schema fields refer to directly.
  """
  @spec settings_references(module(), map()) :: [String.t()]
  def settings_references(module, settings) when is_map(settings) do
    module
    |> schema_fields()
    |> Enum.flat_map(fn
      {key, :one} -> Closure.references(Map.get(settings, key))
      {key, :by_key} -> by_key_references(Map.get(settings, key))
    end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  def settings_references(_module, _settings), do: []

  defp by_key_references(schemas) when is_map(schemas),
    do: schemas |> Map.values() |> Enum.flat_map(&Closure.references/1)

  defp by_key_references(_other), do: []

  defp resolve_field(schema, :one, lookup) when is_map(schema),
    do: Closure.resolve(schema, lookup)

  defp resolve_field(schemas, :by_key, lookup) when is_map(schemas) do
    Enum.reduce_while(schemas, {:ok, %{}}, fn
      {key, schema}, {:ok, acc} when is_map(schema) ->
        case Closure.resolve(schema, lookup) do
          {:ok, resolved} -> {:cont, {:ok, Map.put(acc, key, resolved)}}
          {:error, reason} -> {:halt, {:error, "#{key}: #{reason}"}}
        end

      {key, other}, {:ok, acc} ->
        {:cont, {:ok, Map.put(acc, key, other)}}
    end)
  end

  # Not a schema: left for the plugin to refuse.
  defp resolve_field(_other, _kind, _lookup), do: {:ok, nil}

  @doc """
  The save check of a pipeline's steps that refer to the registry: each
  such schema resolves against the tenant's stored schemas and builds.
  `[{section, message}]`, empty when all do.

  `lent` (`%{name => body}`) answers for those names before the stored
  schemas: an import's preview checks its pipelines against the schemas
  the same file brings.
  """
  @spec step_errors(map(), String.t() | nil, %{String.t() => map()}) :: [{atom(), String.t()}]
  def step_errors(lists, tenant_id, lent \\ %{}) do
    lookup = lent_lookup(tenant_id, lent)

    for {entry, module, settings} <- UsedBy.schema_steps(lists),
        message <- step_error(module, settings, lookup),
        do: {entry.section, "step #{entry.label}: #{message}"}
  end

  @doc """
  The newest stored bodies of `tenant_id`, with `lent` (`%{name =>
  body}`, the schemas an import brings) answering first.
  """
  @spec lent_lookup(String.t() | nil, %{String.t() => map()}) :: Closure.lookup()
  def lent_lookup(tenant_id, lent) do
    stored = lookup(tenant_id, :newest)

    fn name ->
      case Map.fetch(lent, name) do
        {:ok, body} -> {:ok, body}
        :error -> stored.(name)
      end
    end
  end

  defp step_error(module, settings, lookup) do
    with {:ok, resolved} <- resolve_settings(module, settings, lookup),
         [] <- build_errors(module, resolved) do
      []
    else
      {:error, messages} -> messages
      messages when is_list(messages) -> messages
    end
  end

  defp build_errors(module, settings) do
    Enum.flat_map(schema_fields(module), fn
      {key, :one} -> schema_error(key, Map.get(settings, key))
      {key, :by_key} -> by_key_errors(key, Map.get(settings, key))
    end)
  end

  defp by_key_errors(key, schemas) when is_map(schemas),
    do: Enum.flat_map(schemas, fn {sub, schema} -> schema_error("#{key}: #{sub}", schema) end)

  defp by_key_errors(_key, _other), do: []

  defp schema_error(key, schema) when is_map(schema) do
    case JsonSchema.check(schema) do
      :ok -> []
      {:error, reason} -> ["#{key}: #{reason}"]
    end
  end

  defp schema_error(_key, _other), do: []

  @doc """
  After a schema is saved or deleted, by any writer (a page, the MCP tools,
  the JSON:API, an import): the tenant's pipelines are prepared again on
  every node, and the pages listing its schemas told (`topic/1`).
  """
  @spec saved(String.t()) :: :ok
  def saved(tenant_id) do
    ClearCacheAfterChange.announce(tenant_id)
    broadcast_changed(tenant_id)
  end

  @doc """
  The PubSub topic of `tenant_id`'s schema changes:
  `{:pipeline_schemas_changed, tenant_id}` after every write (`saved/1`).
  """
  @spec topic(String.t()) :: String.t()
  def topic(tenant_id), do: "pipeline_schemas:" <> tenant_id

  @doc "Tells the pages listing `tenant_id`'s schemas that one changed."
  @spec broadcast_changed(String.t()) :: :ok
  def broadcast_changed(tenant_id) do
    case Phoenix.PubSub.broadcast(
           Alternera.PubSub,
           topic(tenant_id),
           {:pipeline_schemas_changed, tenant_id}
         ) do
      :ok ->
        :ok

      {:error, error} ->
        Logger.error(
          "Failed to announce a schema change in tenant #{tenant_id}: #{inspect(error)}"
        )

        :ok
    end
  end
end
