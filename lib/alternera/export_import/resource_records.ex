defmodule Alternera.ExportImport.ResourceRecords do
  @moduledoc """
  The records of the resource packages (spec 069) in an export, format
  version 18: the `resources` group, one archive file per hosted resource,
  `resources/<package_id>.<resource_id>.json`:

      {"format_version": 18, "resource_type": "resource_records",
       "resource": "finance.currency", "records": [{"id": "…", "code": "SEK", …}]}

  A record is its public attributes and its primary key, as `Jason` writes
  them (a decimal and a date as text). The tenant it belongs to does not
  travel. `export/1` reads with the system actor.

  An import (`apply/5`) takes the resources referenced by others first (the
  reverse of `Resources.TenantCleanup.tables/1`) and, within a resource that
  refers to itself, a parent before its children. A record is matched in
  the target tenant by its primary key, then by its lookup key: created
  when the tenant has neither, skipped under Create only when it has one,
  Unchanged when the record holds the values the file states, updated
  otherwise; a field the file leaves out keeps its value. A new record
  keeps its id unless another record of the install holds it (the source
  tenant does, on a copy within one install): it then gets a new one, and
  every reference to it in the file follows. A reference that names a
  record neither in the tenant nor in the file fails its record with that
  reason; the rest go on. Each resource's cached lookups are dropped once
  after its import (`Resources.Host.changed/3`).

  A file whose resource this build does not host is skipped, every record
  counted, with the refusal "package `x` is not in this build". Without the
  `:resources` licence the resource repo does not run, so an export carries
  no `resources/` files and an import skips each file with the reason that
  the feature is not licensed: the records stay out until an install with
  the licence imports the file.
  """

  require Logger

  alias Alternera.ExportImport.{Format, Refusals}
  alias Alternera.Resource.Repo, as: ResourceRepo
  alias Alternera.Resource.Verifiers.Expose
  alias Alternera.Resources.{Host, Registry, TenantCleanup}
  alias Ash.Resource.Info, as: ResourceInfo

  @resource_type "resource_records"
  @directory "resources"
  @system %{system: true}
  @empty_group %{created: 0, updated: 0, unchanged: 0, skipped: 0, failed: 0, errors: []}
  @unlicensed "the resources feature is not licensed on this install"

  @doc "The `resource_type` of a file."
  @spec resource_type() :: String.t()
  def resource_type, do: @resource_type

  @doc "The archive directory of the files."
  @spec directory() :: String.t()
  def directory, do: @directory

  @doc "The archive entry name of a file's document, without directory or extension."
  @spec entry_name(map()) :: String.t()
  def entry_name(doc), do: to_string(doc["resource"])

  # Resource records can be read and written: the licence is on and the
  # resource repo runs (it starts only with the licence).
  defp available? do
    cond do
      not Host.available?() -> {:error, @unlicensed}
      not TenantCleanup.repo_running?() -> {:error, "the resource database is not running"}
      true -> :ok
    end
  end

  # ---- Export ------------------------------------------------------------------

  @doc """
  Whether an export can carry resource records: the build hosts a
  resource, the licence is on and the resource database runs. The Export
  page offers the tick only then.
  """
  @spec exportable?() :: boolean()
  def exportable?, do: available?() == :ok and Registry.all() != []

  @doc """
  `{:ok, [document]}`, one per hosted resource in registry order, or
  `{:error, message}` (logged). None without the licence.
  """
  @spec export(String.t()) :: {:ok, [map()]} | {:error, String.t()}
  def export(tenant_id) do
    case available?() do
      {:error, reason} ->
        Logger.info("Export of tenant #{tenant_id} leaves the resource records out: #{reason}")
        {:ok, []}

      :ok ->
        Registry.all()
        |> Enum.reduce_while({:ok, []}, fn entry, {:ok, docs} ->
          case read_all(entry, tenant_id) do
            {:ok, records} -> {:cont, {:ok, [document(entry, records) | docs]}}
            {:error, message} -> {:halt, {:error, message}}
          end
        end)
        |> case do
          {:ok, docs} -> {:ok, Enum.reverse(docs)}
          error -> error
        end
    end
  end

  defp document(entry, records) do
    sort = entry.lookup_key || primary_key(entry)

    %{
      "format_version" => Format.current_version(),
      "resource_type" => @resource_type,
      "resource" => entry.name,
      "records" =>
        records
        |> Enum.sort_by(&to_string(Map.get(&1, sort)))
        |> Enum.map(&record_doc(entry, &1))
    }
  end

  defp record_doc(entry, record) do
    entry
    |> fields()
    |> Map.new(&{to_string(&1), Map.get(record, &1)})
    |> Jason.encode!()
    |> Jason.decode!()
  end

  # The primary key, then the public attributes; never the tenant.
  defp fields(entry) do
    pk = primary_key(entry)
    public = entry.module |> ResourceInfo.public_attributes() |> Enum.map(& &1.name)
    [pk | List.delete(public, pk)] -- [:tenant_id]
  end

  # ---- Preview -----------------------------------------------------------------

  @doc """
  What importing `docs` under `mode` would do: `{summary, changes,
  warnings}`, the summary `%{resource name => %{create, update, skip}}`,
  the changes a `:refused` entry per file that is skipped
  (`ExportImport.Refusals`), each with its reasons.
  """
  @spec preview([map()], String.t(), atom()) :: {map(), [map()], [String.t()]}
  def preview([], _tenant_id, _mode), do: {%{}, [], []}

  def preview(docs, tenant_id, mode) do
    {summary, refusals} =
      Enum.reduce(docs, {%{}, []}, fn doc, {summary, refusals} ->
        name = name(doc)
        count = length(records_of(doc))

        case target(doc) do
          {:ok, entry} ->
            {Map.put(summary, name, preview_resource(entry, records_of(doc), tenant_id, mode)),
             refusals}

          {:error, reason} ->
            {Map.put(summary, name, %{create: 0, update: 0, skip: count}),
             [{name, reason} | refusals]}
        end
      end)

    refusals = Enum.reverse(refusals)

    warnings =
      Enum.map(refusals, fn {name, reason} ->
        "resource #{name}: #{reason}; its records are skipped"
      end)

    {summary, Refusals.attach([], refusals, @resource_type), warnings}
  end

  defp preview_resource(entry, records, tenant_id, mode) do
    case read_all(entry, tenant_id) do
      {:ok, stored} ->
        index = index(entry, stored)

        Enum.reduce(records, %{create: 0, update: 0, skip: 0}, fn record, acc ->
          case {existing(entry, index, record), mode} do
            {nil, _} -> Map.update!(acc, :create, &(&1 + 1))
            {_, :create_only} -> Map.update!(acc, :skip, &(&1 + 1))
            {existing, _} -> count_update(acc, entry, existing, record)
          end
        end)

      # Logged by `read_all/2`.
      {:error, _message} ->
        %{create: 0, update: 0, skip: length(records)}
    end
  end

  # References are not resolved in the preview: a changed one counts as an
  # update.
  defp count_update(acc, entry, existing, record) do
    if unchanged?(entry, existing, writable(entry, :update, record)),
      do: Map.update!(acc, :skip, &(&1 + 1)),
      else: Map.update!(acc, :update, &(&1 + 1))
  end

  # ---- Apply -------------------------------------------------------------------

  @doc """
  Imports `docs` into `tenant_id` under `mode` as `actor` (the system actor
  when nil), putting a group result per resource under `results.resources`
  (`%{name => %{created, updated, unchanged, skipped, failed, errors}}`).
  """
  @spec apply(map(), [map()], String.t(), atom(), term()) :: map()
  def apply(results, [], _tenant_id, _mode, _actor), do: results

  def apply(results, docs, tenant_id, mode, actor) do
    ctx = %{tenant_id: tenant_id, actor: actor || @system, mode: mode}

    {hosted, refused} =
      Enum.reduce(docs, {%{}, %{}}, fn doc, {hosted, refused} ->
        case target(doc) do
          # A resource named twice: the last file wins, as in the other groups.
          {:ok, entry} -> {Map.put(hosted, entry.name, records_of(doc)), refused}
          {:error, reason} -> {hosted, Map.put(refused, name(doc), {reason, records_of(doc)})}
        end
      end)

    groups =
      Map.new(refused, fn {name, {reason, records}} ->
        Logger.warning(
          "Import into tenant #{tenant_id}: skipped #{length(records)} record(s) of " <>
            "#{name}: #{reason}"
        )

        {name, %{@empty_group | skipped: length(records), errors: [reason]}}
      end)

    {groups, _id_maps} =
      insert_order()
      |> Enum.filter(&Map.has_key?(hosted, &1.name))
      |> Enum.reduce({groups, %{}}, fn entry, {groups, id_maps} ->
        {group, id_map} = apply_resource(entry, Map.fetch!(hosted, entry.name), ctx, id_maps)
        Host.changed(tenant_id, entry.name, :all)
        {Map.put(groups, entry.name, group), Map.put(id_maps, entry.module, id_map)}
      end)

    Map.update(results, :resources, groups, &Map.merge(&1, groups))
  end

  # Referenced resources before the ones that reference them.
  defp insert_order do
    entries = Registry.all()

    by_table =
      Map.new(entries, fn entry ->
        %{schema: schema, table: table} = Alternera.Resource.Info.identity(entry.module)
        {{schema, table}, entry}
      end)

    entries
    |> TenantCleanup.tables()
    |> Enum.reverse()
    |> Enum.flat_map(&List.wrap(Map.get(by_table, &1)))
  end

  # `{group, %{file id => id in the tenant}}`.
  defp apply_resource(entry, records, ctx, id_maps) do
    with {:ok, stored} <- read_all(entry, ctx.tenant_id),
         {:ok, refs} <- references(entry, ctx.tenant_id, id_maps) do
      index = index(entry, stored)
      taken = taken_ids(entry, records, index)
      state = %{group: @empty_group, ids: %{}, index: index, taken: taken, refs: refs}

      state =
        entry
        |> parents_first(records)
        |> Enum.reduce(state, &import_record(entry, &1, ctx, &2))

      if state.group.errors != [] do
        Logger.warning(
          "Import of #{entry.name} into tenant #{ctx.tenant_id}: " <>
            Enum.join(state.group.errors, "; ")
        )
      end

      {state.group, state.ids}
    else
      {:error, message} ->
        {%{@empty_group | failed: length(records), errors: [message]}, %{}}
    end
  end

  defp import_record(entry, record, ctx, state) do
    file_id = record[to_string(primary_key(entry))]
    existing = existing(entry, state.index, record)

    case resolve(entry, record, state) do
      # Create only leaves a record the tenant has as it is, whatever the
      # file's says: one of its references resolving to nothing changes
      # nothing here, so it is skipped, not failed.
      {:error, _reason} when not is_nil(existing) and ctx.mode == :create_only ->
        state |> count(:skipped) |> map_id(file_id, existing, entry)

      {:error, reason} ->
        fail(state, label(entry, record), reason)

      {:ok, record} ->
        import_resolved(state, entry, record, file_id, existing, ctx)
    end
  end

  # A record whose references resolved: skipped, left as it is, updated
  # or created.
  defp import_resolved(state, entry, record, file_id, existing, ctx) do
    cond do
      existing && ctx.mode == :create_only ->
        state |> count(:skipped) |> map_id(file_id, existing, entry)

      existing && unchanged?(entry, existing, writable(entry, :update, record)) ->
        state |> count(:unchanged) |> map_id(file_id, existing, entry)

      existing ->
        write(state, entry, record, file_id, :updated, fn ->
          existing
          |> Ash.Changeset.for_update(
            action(entry, :update),
            writable(entry, :update, record),
            ash_opts(ctx)
          )
          |> Ash.update()
        end)

      true ->
        create(state, entry, record, file_id, ctx)
    end
  end

  defp create(state, entry, record, file_id, ctx) do
    write(state, entry, record, file_id, :created, fn ->
      changeset =
        Ash.Changeset.for_create(
          entry.module,
          action(entry, :create),
          writable(entry, :create, record),
          ash_opts(ctx)
        )

      # The file's id when no record of the install holds it; the create
      # action does not accept it, so it is forced after the changeset is
      # built (as `Resources.Records.restore/3` does).
      changeset =
        if keep_id?(file_id, state.taken),
          do: Ash.Changeset.force_change_attribute(changeset, primary_key(entry), file_id),
          else: changeset

      Ash.create(changeset)
    end)
  end

  defp write(state, entry, record, file_id, counter, fun) do
    case fun.() do
      {:ok, saved} ->
        state |> count(counter) |> map_id(file_id, saved, entry)

      {:error, error} ->
        Logger.error(
          "Import: could not write #{entry.name} #{label(entry, record)}: #{inspect(error)}"
        )

        fail(state, label(entry, record), message(error))
    end
  end

  defp keep_id?(nil, _taken), do: false
  defp keep_id?(id, taken), do: not MapSet.member?(taken, id)

  defp count(state, counter), do: update_in(state, [:group, counter], &(&1 + 1))

  defp fail(%{group: g} = state, label, reason),
    do: %{state | group: %{g | failed: g.failed + 1, errors: g.errors ++ ["#{label}: #{reason}"]}}

  # Records what a file id became, so that later records, of this resource
  # and of the ones that reference it, follow it.
  defp map_id(state, nil, _record, _entry), do: state

  defp map_id(state, file_id, record, entry) do
    id = to_string(Map.get(record, primary_key(entry)))
    module = entry.module

    refs =
      case state.refs do
        %{^module => %{ids: ids} = ref} ->
          Map.put(state.refs, module, %{ref | ids: MapSet.put(ids, id)})

        refs ->
          refs
      end

    %{state | ids: Map.put(state.ids, file_id, id), refs: refs}
  end

  defp message(error) when is_exception(error), do: Exception.message(error)
  defp message(error), do: inspect(error)

  defp label(entry, record) do
    key = entry.lookup_key && record[to_string(entry.lookup_key)]
    to_string(key || record[to_string(primary_key(entry))] || "(no key)")
  end

  # ---- References --------------------------------------------------------------

  # `%{destination module => %{ids: MapSet of the tenant's ids, map: file id
  # => tenant id}}` for each resource `entry` refers to (itself included,
  # whose map is filled as records land).
  defp references(entry, tenant_id, id_maps) do
    entry
    |> belongs_to()
    |> Enum.map(& &1.destination)
    |> Enum.uniq()
    |> Enum.reduce_while({:ok, %{}}, fn destination, {:ok, acc} ->
      target = Enum.find(Registry.all(), &(&1.module == destination))

      case target && read_all(target, tenant_id) do
        nil ->
          {:cont, {:ok, acc}}

        {:ok, records} ->
          ids = MapSet.new(records, &to_string(Map.get(&1, primary_key(target))))
          {:cont, {:ok, Map.put(acc, destination, %{ids: ids, map: id_maps[destination] || %{}})}}

        {:error, message} ->
          {:halt, {:error, message}}
      end
    end)
  end

  # The record with each reference it states pointed at the tenant's record:
  # the one a file id became, or an id the tenant holds.
  defp resolve(entry, record, state) do
    Enum.reduce_while(belongs_to(entry), {:ok, record}, fn rel, {:ok, acc} ->
      field = to_string(rel.source_attribute)

      case {Map.get(acc, field), Map.get(state.refs, rel.destination)} do
        {nil, _} ->
          {:cont, {:ok, acc}}

        {_value, nil} ->
          {:cont, {:ok, acc}}

        {value, ref} ->
          id = Map.get(state.ids, value) || Map.get(ref.map, value) || value

          if MapSet.member?(ref.ids, to_string(id)),
            do: {:cont, {:ok, Map.put(acc, field, id)}},
            else:
              {:halt,
               {:error,
                "its #{field} #{value} names a record neither in this tenant nor imported"}}
      end
    end)
  end

  # A parent before its children: records whose reference to their own
  # resource is unset, or names no record still waiting, go first; a cycle
  # goes in file order.
  defp parents_first(entry, records) do
    case entry |> belongs_to() |> Enum.filter(&(&1.destination == entry.module)) do
      [] -> records
      rels -> order(records, Enum.map(rels, &to_string(&1.source_attribute)), entry, [])
    end
  end

  defp order([], _fields, _entry, done), do: Enum.reverse(done)

  defp order(pending, fields, entry, done) do
    pk = to_string(primary_key(entry))
    waiting = MapSet.new(pending, & &1[pk])

    {ready, rest} =
      Enum.split_with(pending, fn record ->
        Enum.all?(fields, fn field ->
          value = record[field]
          is_nil(value) or value == record[pk] or not MapSet.member?(waiting, value)
        end)
      end)

    case ready do
      [] -> Enum.reverse(done) ++ rest
      _ -> order(rest, fields, entry, Enum.reverse(ready, done))
    end
  end

  defp belongs_to(entry),
    do: entry.module |> ResourceInfo.relationships() |> Enum.filter(&(&1.type == :belongs_to))

  # ---- Matching ----------------------------------------------------------------

  defp index(entry, stored) do
    pk = primary_key(entry)
    key = entry.lookup_key

    %{
      by_id: Map.new(stored, &{to_string(Map.get(&1, pk)), &1}),
      by_key: if(key, do: Map.new(stored, &{to_string(Map.get(&1, key)), &1}), else: %{})
    }
  end

  defp existing(entry, index, record) do
    id = record[to_string(primary_key(entry))]
    key = entry.lookup_key && record[to_string(entry.lookup_key)]

    (id && Map.get(index.by_id, to_string(id))) || (key && Map.get(index.by_key, to_string(key)))
  end

  # Every value the file states equals the record's, compared as the
  # attribute's type compares them (`"25.0"` and `25` are one decimal).
  defp unchanged?(entry, existing, params) do
    Enum.all?(params, fn {name, value} ->
      attr = ResourceInfo.attribute(entry.module, name)

      case Ash.Type.cast_input(attr.type, value, attr.constraints) do
        {:ok, cast} -> Ash.Type.equal?(attr.type, cast, Map.get(existing, name))
        _ -> false
      end
    end)
  end

  # The fields of `record` the action accepts, by attribute name: the
  # primary key and anything else the file holds are left out.
  defp writable(entry, type, record) do
    accept =
      entry.module
      |> Expose.primary_action(type)
      |> Map.fetch!(:accept)
      |> Map.new(&{to_string(&1), &1})

    for {field, value} <- record, Map.has_key?(accept, field), into: %{} do
      {Map.fetch!(accept, field), value}
    end
  end

  # The file ids of new records some record of the install already holds,
  # in any tenant: those records get a new id here. Read below the tenant
  # scope, from the resource's table.
  defp taken_ids(entry, records, index) do
    pk = primary_key(entry)

    ids =
      for record <- records,
          id = record[to_string(pk)],
          is_binary(id),
          existing(entry, index, record) == nil,
          {:ok, _} <- [Ecto.UUID.cast(id)],
          uniq: true,
          do: id

    case {ids, ResourceInfo.attribute(entry.module, pk)} do
      {[], _attr} -> MapSet.new()
      {ids, %{type: Ash.Type.UUID} = attr} -> query_taken(entry, attr, ids)
      # Another key type: kept as the file has it, its create fails on a clash.
      {_ids, _attr} -> MapSet.new()
    end
  end

  defp query_taken(entry, attr, ids) do
    %{schema: schema, table: table} = Alternera.Resource.Info.identity(entry.module)
    column = to_string(attr.source || attr.name)

    sql =
      "SELECT #{column} FROM #{TenantCleanup.quoted({schema, table})} WHERE #{column} = ANY($1)"

    if Regex.match?(~r/^[a-z][a-z0-9_]{0,62}$/, column) do
      case ResourceRepo.query(sql, [Enum.map(ids, &Ecto.UUID.dump!/1)]) do
        {:ok, %{rows: rows}} ->
          MapSet.new(rows, fn [id] -> Ecto.UUID.load!(id) end)

        {:error, error} ->
          Logger.error(
            "Import of #{entry.name}: could not check which ids are taken, new records get " <>
              "new ids: #{inspect(error)}"
          )

          MapSet.new(ids)
      end
    else
      MapSet.new(ids)
    end
  end

  # ---- Documents ---------------------------------------------------------------

  defp name(%{"resource" => name}) when is_binary(name), do: name
  defp name(_doc), do: "(unnamed)"

  defp records_of(%{"records" => records}) when is_list(records),
    do: Enum.filter(records, &is_map/1)

  defp records_of(_doc), do: []

  defp target(%{"resource" => name}) when is_binary(name) do
    with :ok <- available?() do
      case Registry.get(name) do
        nil ->
          package = name |> String.split(".", parts: 2) |> hd()
          {:error, "package `#{package}` is not in this build"}

        entry ->
          {:ok, entry}
      end
    end
  end

  defp target(_doc), do: {:error, "it names no resource"}

  # ---- Reading -----------------------------------------------------------------

  defp read_all(entry, tenant_id) do
    entry.module
    |> Ash.Query.for_read(action(entry, :read), %{}, ash_opts(%{tenant_id: tenant_id}))
    |> Ash.read(ash_opts(%{tenant_id: tenant_id}))
    |> case do
      {:ok, records} ->
        {:ok, records}

      {:error, error} ->
        Logger.error(
          "Export/import: could not read #{entry.name} of tenant #{tenant_id}: #{inspect(error)}"
        )

        {:error, "could not read this tenant's #{entry.name} records"}
    end
  end

  defp ash_opts(ctx), do: [tenant: ctx.tenant_id, actor: Map.get(ctx, :actor, @system)]

  defp action(entry, type), do: Expose.primary_action(entry.module, type).name

  defp primary_key(entry), do: hd(ResourceInfo.primary_key(entry.module))
end
