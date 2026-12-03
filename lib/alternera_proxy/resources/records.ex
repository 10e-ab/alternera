defmodule AlterneraProxy.Resources.Records do
  @moduledoc """
  The records of a hosted resource, read and written the same way for every
  surface (spec 069): the Resources UI now, the REST API, the MCP tools and
  export/import later. Every call takes a registry entry
  (`AlterneraProxy.Resources.Registry`) and a context `%{tenant_id, actor}`,
  and goes through the resource's primary actions with that tenant and
  actor, so the resource's policies decide: any role in the tenant reads,
  `tenant_admin` writes, and nothing but a destroy works without the
  `:resources` licence.

  Every `{:error, _}` is logged here before it is returned.

  Every write that succeeds (a create, update, delete or restore, each row
  of an import) is broadcast on the resource's topic in the tenant
  (`subscribe/2`) as `{:resource_records_changed, name}`, whichever surface
  made it, so an open Resources page shows an MCP or API write too.

  ## CSV

  `export_csv/2` writes a header of the public attributes, the primary key
  first, then a row per record. A `belongs_to` column holds the target's
  lookup key, not its id, so a file reads the way a person writes it. A
  text that a spreadsheet would run as a formula (one starting with `=`,
  `+`, `-`, `@`, a tab or a carriage return) is written with a leading `'`,
  and a file read back takes it off, so the round trip keeps every value.
  `preview_csv/3` reads a file without saving it: what each row would do
  (create, or update the record with the same lookup key) and the errors the
  row's changeset already has. `import_csv/3` saves every valid row, each in
  its own action, and reports each failing row with its line number and
  errors; a failing row changes nothing, and a row that names a record the
  same file failed to create fails with a reference error. Errors only the
  database finds (a uniqueness clash) show in the import's report, not in
  the preview.
  """

  import Ash.Expr, only: [ref: 1, ref: 2]

  require Ash.Query
  require Ash.Sort
  require Logger

  alias AlterneraProxy.Resource.Verifiers.Expose
  alias AlterneraProxy.Resources.Registry
  alias Ash.Resource.Info, as: ResourceInfo

  NimbleCSV.define(__MODULE__.CSV, separator: ",", escape: "\"")

  @max_limit 200
  @system %{system: true}
  @default_limit 50
  @filter_ops ~w(eq not_eq contains gt gte lt lte)

  # The short operator names the surfaces take, as Ash's filter input names them.
  @ash_ops %{
    "eq" => "eq",
    "not_eq" => "not_eq",
    "gt" => "greater_than",
    "gte" => "greater_than_or_equal",
    "lt" => "less_than",
    "lte" => "less_than_or_equal"
  }

  @typedoc "Who is asking, and in which tenant."
  @type ctx :: %{tenant_id: String.t(), actor: term()}

  @typedoc "A row of a CSV preview or import report."
  @type row :: %{
          line: pos_integer(),
          action: :create | :update,
          key: term(),
          label: term(),
          errors: [%{field: String.t() | nil, message: String.t()}]
        }

  @doc """
  A page of records. Options:

  - `:filter`: a map of public attribute to a value (equality) or
    `%{"op" => op, "value" => value}`, op one of #{Enum.join(@filter_ops, ", ")}
    (`contains` is case-insensitive);
  - `:where`: an Ash filter expression on top of `:filter`, as
    `Resources.Query` builds one for a simple or an advanced search;
  - `:sort`: `[{attribute, :asc | :desc}]`, by default the lookup key or the
    first list field; a `belongs_to` attribute sorts by the lookup key of
    the record it names;
  - `:limit` (at most #{@max_limit}, default #{@default_limit}) and `:offset`.

  Returns `{:ok, %{records: [...], count: total}}`.
  """
  @spec list(Registry.entry(), ctx(), keyword()) ::
          {:ok, %{records: list(), count: non_neg_integer()}} | {:error, term()}
  def list(entry, ctx, opts \\ []) do
    limit = opts |> Keyword.get(:limit, @default_limit) |> min(@max_limit) |> max(1)
    offset = opts |> Keyword.get(:offset, 0) |> max(0)

    with {:ok, query} <- base_query(entry, ctx, Keyword.get(opts, :filter, %{})),
         query = where(query, Keyword.get(opts, :where)),
         {:ok, count} <- Ash.count(query, ash_opts(ctx)),
         {:ok, records} <-
           query
           |> Ash.Query.sort(sort(entry, Keyword.get(opts, :sort)))
           |> Ash.Query.limit(limit)
           |> Ash.Query.offset(offset)
           |> Ash.read(ash_opts(ctx)) do
      {:ok, %{records: records, count: count}}
    else
      {:error, error} -> logged(entry, "list", error)
    end
  end

  @doc "A record by `{:id, id}` or `{:key, lookup_key_value}`; `{:error, :not_found}` when there is none."
  @spec get(Registry.entry(), ctx(), {:id, term()} | {:key, term()}) ::
          {:ok, struct()} | {:error, term()}
  def get(entry, ctx, {:key, value}) do
    case entry.lookup_key do
      nil -> {:error, :no_lookup_key}
      key -> fetch_one(entry, ctx, %{to_string(key) => value})
    end
  end

  def get(entry, ctx, {:id, id}) do
    pk = primary_key(entry)

    # An id that is not one of the primary key's type names no record: it is
    # not an error to log (a forged or stale id from a client).
    case Ash.Type.cast_input(ResourceInfo.attribute(entry.module, pk).type, id, []) do
      {:ok, nil} -> {:error, :not_found}
      {:ok, id} -> fetch_one(entry, ctx, %{to_string(pk) => id})
      {:error, _} -> {:error, :not_found}
    end
  end

  @doc """
  The lookup key of each record of `ids`, `%{id => key}` (the id itself for a
  resource without a lookup key); ids that name no record are left out.
  """
  @spec keys(Registry.entry(), ctx(), [term()]) :: {:ok, %{term() => term()}} | {:error, term()}
  def keys(_entry, _ctx, []), do: {:ok, %{}}

  def keys(entry, ctx, ids) do
    pk = primary_key(entry)

    entry.module
    |> Ash.Query.for_read(action(entry, :read).name, %{}, ash_opts(ctx))
    |> Ash.Query.filter(^ref(pk) in ^ids)
    |> Ash.read(ash_opts(ctx))
    |> case do
      {:ok, records} -> {:ok, Map.new(records, &{Map.get(&1, pk), record_key(entry, &1)})}
      {:error, error} -> logged(entry, "keys", error)
    end
  end

  @doc "Creates a record from `params` (attribute name to value, string keys welcome)."
  @spec create(Registry.entry(), ctx(), map()) :: {:ok, struct()} | {:error, term()}
  def create(entry, ctx, params) do
    entry.module
    |> Ash.Changeset.for_create(action(entry, :create).name, params, ash_opts(ctx))
    |> Ash.create()
    |> log_error(entry, "create")
    |> changed(entry, ctx)
  end

  @doc "Updates `record` with `params`."
  @spec update(Registry.entry(), ctx(), struct(), map()) :: {:ok, struct()} | {:error, term()}
  def update(entry, ctx, record, params) do
    record
    |> Ash.Changeset.for_update(action(entry, :update).name, params, ash_opts(ctx))
    |> Ash.update()
    |> log_error(entry, "update")
    |> changed(entry, ctx)
  end

  @doc """
  Deletes `record`. When other records still reference it the delete is
  refused with `{:error, {:referenced, [%{name, label, keys, more?}]}}`,
  naming them (by lookup key, else id) per resource, at most 20 each;
  `more?` says there are more than the 20.
  """
  @spec delete(Registry.entry(), ctx(), struct()) :: :ok | {:error, term()}
  def delete(entry, ctx, record) do
    id = Map.fetch!(record, primary_key(entry))

    case referrers(entry, ctx, id) do
      [] ->
        record
        |> Ash.Changeset.for_destroy(action(entry, :destroy).name, %{}, ash_opts(ctx))
        |> Ash.destroy()
        |> case do
          :ok -> changed(:ok, entry, ctx)
          {:error, error} -> logged(entry, "delete", error)
        end

      referenced ->
        Logger.warning(
          "Refused to delete #{entry.name} #{inspect(id)} in tenant #{ctx.tenant_id}: referenced by " <>
            inspect(Enum.map(referenced, & &1.name))
        )

        {:error, {:referenced, referenced}}
    end
  end

  @doc """
  Runs the generic action `name` of `entry` (`action :name, type` in the
  resource) with `input`, an argument name to value map (string keys
  welcome), and answers what the action returns. An action outside the
  resource's `read_only_actions` counts as a write: it needs the role that
  writes and, when it succeeds, is broadcast like one.
  """
  @spec run_action(Registry.entry(), ctx(), atom(), map()) :: {:ok, term()} | {:error, term()}
  def run_action(entry, ctx, name, input) do
    entry.module
    |> Ash.ActionInput.for_action(name, input, ash_opts(ctx))
    |> Ash.run_action()
    |> case do
      :ok -> {:ok, nil}
      {:ok, _} = ok -> ok
      {:error, _} = error -> error
    end
    |> log_error(entry, "run #{name}")
    |> then(fn result ->
      if name in AlterneraProxy.Resource.Info.read_only_actions(entry.module),
        do: result,
        else: changed(result, entry, ctx)
    end)
  end

  @doc """
  Subscribes the calling process to the writes to `entry`'s records in
  `tenant_id`: it receives `{:resource_records_changed, entry.name}` after
  each one, on every node.
  """
  @spec subscribe(Registry.entry(), String.t()) :: :ok | {:error, term()}
  def subscribe(entry, tenant_id),
    do: Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, topic(entry, tenant_id))

  @doc "Undoes `subscribe/2`."
  @spec unsubscribe(Registry.entry(), String.t()) :: :ok
  def unsubscribe(entry, tenant_id),
    do: Phoenix.PubSub.unsubscribe(AlterneraProxy.PubSub, topic(entry, tenant_id))

  defp topic(entry, tenant_id), do: "resource_records:#{tenant_id}:#{entry.name}"

  # A write that succeeded is told to whoever shows the resource.
  defp changed({:error, _} = error, _entry, _ctx), do: error

  defp changed(result, entry, ctx) do
    Phoenix.PubSub.broadcast(
      AlterneraProxy.PubSub,
      topic(entry, ctx.tenant_id),
      {:resource_records_changed, entry.name}
    )

    result
  end

  @doc "A record's versions, newest first."
  @spec versions(Registry.entry(), ctx(), term()) :: {:ok, list()} | {:error, term()}
  def versions(entry, ctx, record_id) do
    entry.version_module
    |> Ash.Query.filter(version_source_id == ^record_id)
    |> Ash.Query.sort(version_inserted_at: :desc)
    |> Ash.read(system_opts(ctx))
    |> log_error(entry, "versions")
  end

  @doc """
  The versions of a resource's records, newest first, at most `:limit`
  (default 50): of the records `:record_ids` names (all when nil), written
  at or after `:since` (a `DateTime`, all when nil). `{:ok, versions,
  count}`, `count` the versions that match before the limit.
  """
  @spec changes(Registry.entry(), ctx(), keyword()) ::
          {:ok, list(), non_neg_integer()} | {:error, term()}
  def changes(entry, ctx, opts \\ []) do
    query =
      entry.version_module
      |> filter_ids(opts[:record_ids])
      |> filter_since(opts[:since])

    with {:ok, count} <- Ash.count(query, system_opts(ctx)),
         {:ok, versions} <-
           query
           |> Ash.Query.sort(version_inserted_at: :desc)
           |> Ash.Query.limit(Keyword.get(opts, :limit, 50))
           |> Ash.read(system_opts(ctx)) do
      {:ok, versions, count}
    else
      {:error, error} -> logged(entry, "changes", error)
    end
  end

  @doc """
  The version of `record_id` written just before `version`, or nil when
  `version` is its first.
  """
  @spec version_before(Registry.entry(), ctx(), term(), struct()) ::
          {:ok, struct() | nil} | {:error, term()}
  def version_before(entry, ctx, record_id, version) do
    at = version.version_inserted_at
    id = version.id

    entry.version_module
    |> Ash.Query.filter(
      version_source_id == ^record_id and id != ^id and version_inserted_at <= ^at
    )
    |> Ash.Query.sort(version_inserted_at: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read(system_opts(ctx))
    |> case do
      {:ok, [before]} -> {:ok, before}
      {:ok, []} -> {:ok, nil}
      {:error, error} -> logged(entry, "version_before", error)
    end
  end

  defp filter_ids(query, nil), do: query
  defp filter_ids(query, ids), do: Ash.Query.filter(query, version_source_id in ^ids)

  defp filter_since(query, nil), do: query
  defp filter_since(query, since), do: Ash.Query.filter(query, version_inserted_at >= ^since)

  @doc """
  The records deleted and not restored: for each, the version its delete
  wrote (holding the whole record), newest first. Restoring that version
  brings the record back (`restore/3`).
  """
  @spec deleted(Registry.entry(), ctx()) :: {:ok, list()} | {:error, term()}
  def deleted(entry, ctx) do
    with {:ok, destroys} <-
           entry.version_module
           |> Ash.Query.filter(version_action_type == :destroy)
           |> Ash.Query.sort(version_inserted_at: :desc)
           |> Ash.read(system_opts(ctx)),
         ids = destroys |> Enum.map(& &1.version_source_id) |> Enum.uniq(),
         {:ok, live} <- existing_ids(entry, ctx, ids) do
      {:ok,
       destroys
       |> Enum.uniq_by(& &1.version_source_id)
       |> Enum.reject(&MapSet.member?(live, &1.version_source_id))}
    else
      {:error, error} -> logged(entry, "deleted", error)
    end
  end

  defp existing_ids(_entry, _ctx, []), do: {:ok, MapSet.new()}

  defp existing_ids(entry, ctx, ids) do
    pk = primary_key(entry)

    entry.module
    |> Ash.Query.filter(^ref(pk) in ^ids)
    |> Ash.read(system_opts(ctx))
    |> case do
      {:ok, records} -> {:ok, MapSet.new(records, &Map.get(&1, pk))}
      error -> error
    end
  end

  @doc """
  Restores the record a version holds (FR-013): an update to the version's
  values, or, when the record has been deleted, a create with its old id.
  The restore is validated like any edit, so a uniqueness or reference clash
  is refused with the field's error, and it writes a version of its own.
  """
  @spec restore(Registry.entry(), ctx(), struct()) :: {:ok, struct()} | {:error, term()}
  def restore(entry, ctx, version) do
    id = version.version_source_id
    values = restorable(entry, version.changes || %{})

    case get(entry, ctx, {:id, id}) do
      {:ok, record} ->
        update(entry, ctx, record, values)

      {:error, :not_found} ->
        # The old id, which the create action does not accept, is forced
        # onto the changeset after it is built.
        entry.module
        |> Ash.Changeset.for_create(action(entry, :create).name, values, ash_opts(ctx))
        |> Ash.Changeset.force_change_attribute(primary_key(entry), id)
        |> Ash.create()
        |> log_error(entry, "restore")
        |> changed(entry, ctx)

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Field errors of an Ash error, as `%{field, message}`; `field` nil for a
  record-wide one. Given the `resource` module, a value that does not fit
  its attribute's format says what the format is (the attribute's
  description); without it, as in the record form, which shows the
  description under the field, it says only that it does not fit.
  """
  @spec field_errors(term(), module() | nil) :: [
          %{field: String.t() | nil, message: String.t()}
        ]
  def field_errors(error, resource \\ nil)

  def field_errors(%{errors: errors}, resource) when is_list(errors),
    do: errors |> Enum.flat_map(&field_errors(&1, resource)) |> drop_shadowed(resource)

  def field_errors({:referenced, referenced}, _resource) do
    [
      %{
        field: nil,
        message: "still referenced by " <> Enum.map_join(referenced, "; ", &referenced_text/1)
      }
    ]
  end

  def field_errors(error, resource) when is_exception(error) do
    field =
      case error do
        %{field: field} when not is_nil(field) -> field
        %{fields: [field | _]} -> field
        _ -> nil
      end

    [%{field: field && to_string(field), message: error_message(error, resource, field)}]
  end

  def field_errors(error, _resource), do: [%{field: nil, message: inspect(error)}]

  # A reference given by its key (`quote_currency_code: "XXX"`) that names
  # no record leaves its id attribute unset, and Ash then says the id is
  # required too: an attribute the caller never saw. The key's error says
  # it all, so the id's is dropped.
  defp drop_shadowed(errors, nil), do: errors

  defp drop_shadowed(errors, resource) do
    failed = MapSet.new(errors, & &1.field)

    shadowed =
      for %{attribute: attribute, field: field} <-
            AlterneraProxy.Resource.Info.reference_keys(resource),
          MapSet.member?(failed, to_string(field)),
          into: MapSet.new(),
          do: to_string(attribute)

    Enum.reject(errors, &MapSet.member?(shadowed, &1.field))
  end

  @doc "The records of the tenant as CSV (see the moduledoc)."
  @spec export_csv(Registry.entry(), ctx()) :: {:ok, iodata()} | {:error, term()}
  def export_csv(entry, ctx) do
    columns = csv_columns(entry)

    with {:ok, records} <- all_records(entry, ctx) do
      keys = reference_keys(entry, ctx, records, :id_to_key)
      header = Enum.map(columns, &to_string/1)

      rows =
        Enum.map(records, fn record -> Enum.map(columns, &csv_value(entry, keys, record, &1)) end)

      {:ok, __MODULE__.CSV.dump_to_iodata([header | rows])}
    end
  end

  @doc """
  What importing `csv` would do, without saving: `{:ok, %{columns, rows}}`
  with a `row` per line, or `{:error, reason}` for a file that cannot be read
  (no header, an unknown column, a broken quote).
  """
  @spec preview_csv(Registry.entry(), ctx(), binary()) ::
          {:ok, %{columns: [String.t()], rows: [row()]}} | {:error, term()}
  def preview_csv(entry, ctx, csv) do
    with {:ok, columns, lines} <- parse_csv(entry, csv) do
      # A row may name a record an earlier row of the file creates: its key
      # resolves to a stand-in id here, as the import will resolve it to the
      # created record's.
      {rows, _created} =
        Enum.map_reduce(lines, %{}, fn line, created ->
          [row] = plan_rows([line], entry, ctx, columns, created)
          row = Map.update!(row, :errors, &(&1 ++ changeset_errors(entry, ctx, row)))

          created =
            if row.action == :create and row.errors == [] and row.key,
              do: Map.put(created, to_string(row.key), Ecto.UUID.generate()),
              else: created

          {public_row(row), created}
        end)

      {:ok, %{columns: columns, rows: rows}}
    end
  end

  @doc """
  Imports `csv`: every valid row is saved, each in its own action; returns
  `{:ok, %{created, updated, failed: [row]}}`, the failing rows with their
  line numbers and errors.
  """
  @spec import_csv(Registry.entry(), ctx(), binary()) ::
          {:ok, %{created: non_neg_integer(), updated: non_neg_integer(), failed: [row()]}}
          | {:error, term()}
  def import_csv(entry, ctx, csv) do
    with {:ok, columns, lines} <- parse_csv(entry, csv) do
      report =
        lines
        |> Enum.reduce(%{created: 0, updated: 0, failed: []}, fn {line, values}, report ->
          [row] = plan_rows([{line, values}], entry, ctx, columns)
          save_row(entry, ctx, row, report)
        end)
        |> Map.update!(:failed, &Enum.reverse/1)

      if report.failed != [] do
        Logger.warning(
          "CSV import into #{entry.name} for tenant #{ctx.tenant_id}: #{length(report.failed)} row(s) " <>
            "failed, lines #{Enum.map_join(report.failed, ", ", & &1.line)}"
        )
      end

      {:ok, report}
    end
  end

  @doc """
  The fields a record shows outside the proxy (the API, MCP, pipelines),
  in order: the public attributes, with each reference whose destination
  has a lookup key named by that key (`base_currency_code`) in place of
  the id attribute it is stored in
  (`AlterneraProxy.Resource.Info.reference_keys/1`).
  """
  @spec external_fields(Registry.entry()) :: [
          %{
            name: atom(),
            type: term(),
            allow_nil?: boolean(),
            default: term(),
            constraints: keyword()
          }
        ]
  def external_fields(entry) do
    by_attribute =
      Map.new(AlterneraProxy.Resource.Info.reference_keys(entry.module), &{&1.attribute, &1})

    for attribute <- ResourceInfo.public_attributes(entry.module) do
      case Map.get(by_attribute, attribute.name) do
        nil ->
          Map.take(attribute, [:name, :type, :allow_nil?, :default, :constraints])

        reference ->
          %{
            name: reference.field,
            type: reference.type,
            allow_nil?: attribute.allow_nil?,
            default: nil,
            constraints: reference.constraints
          }
      end
    end
  end

  @doc """
  Loads the reference keys `external_fields/1` names onto `record`, anew:
  after a write the keys loaded before it are stale.
  """
  @spec load_reference_keys(Registry.entry(), ctx(), struct()) ::
          {:ok, struct()} | {:error, term()}
  def load_reference_keys(entry, ctx, record) do
    case reference_fields(entry) do
      [] -> {:ok, record}
      fields -> Ash.load(record, fields, ash_opts(ctx))
    end
  end

  defp reference_fields(entry),
    do: entry.module |> AlterneraProxy.Resource.Info.reference_keys() |> Enum.map(& &1.field)

  # -- reading ---------------------------------------------------------------

  defp base_query(entry, ctx, filter) do
    query =
      entry.module
      |> Ash.Query.for_read(action(entry, :read).name, %{}, ash_opts(ctx))
      |> Ash.Query.load(reference_fields(entry))

    # The public attributes, and the references by their key, filter as
    # Ash's filter input names them.
    public =
      entry.module
      |> ResourceInfo.public_attributes()
      |> Enum.concat(external_fields(entry))
      |> Map.new(&{to_string(&1.name), &1})

    # Only public attributes, and only the known operators, reach the query.
    Enum.reduce_while(filter || %{}, {:ok, query}, fn {field, condition}, {:ok, query} ->
      field = to_string(field)

      with %{} = attr <- Map.get(public, field),
           {:ok, op, value} <- condition(condition),
           {:ok, query} <- apply_filter(query, attr, op, value) do
        {:cont, {:ok, query}}
      else
        nil -> {:halt, {:error, {:unknown_field, field}}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp where(query, nil), do: query
  defp where(query, expression), do: Ash.Query.filter(query, ^expression)

  # `contains` on a string ignores case; the other operators go through Ash's
  # filter input, which casts the value to the attribute's type.
  defp apply_filter(query, %{name: name, type: type}, "contains", value)
       when type in [Ash.Type.String, Ash.Type.CiString] do
    needle = value |> to_string() |> String.downcase()
    {:ok, Ash.Query.filter(query, contains(string_downcase(^ref(name)), ^needle))}
  end

  defp apply_filter(_query, _attr, "contains", _value),
    do: {:error, {:unsupported_operator, "contains"}}

  defp apply_filter(query, %{name: name}, op, value),
    do:
      {:ok,
       Ash.Query.filter_input(query, %{to_string(name) => %{Map.fetch!(@ash_ops, op) => value}})}

  defp condition(%{"op" => op, "value" => value}) when op in @filter_ops, do: {:ok, op, value}

  defp condition(%{op: op, value: value}),
    do: condition(%{"op" => to_string(op), "value" => value})

  defp condition(%{"op" => op}), do: {:error, {:unknown_operator, op}}
  defp condition(value) when is_map(value), do: {:error, {:invalid_filter, value}}
  defp condition(value), do: {:ok, "eq", value}

  defp sort(entry, nil), do: [{entry.lookup_key || hd(entry.list_fields), :asc}]
  defp sort(_entry, []), do: []

  defp sort(entry, sort) do
    public =
      entry.module
      |> ResourceInfo.public_attributes()
      |> Enum.concat(external_fields(entry))
      |> Enum.map(& &1.name)
      |> Enum.uniq()

    for {field, dir} <- sort,
        field = to_existing_attribute(field, public),
        field != nil,
        dir in [:asc, :desc],
        do: {sort_key(entry, field), dir}
  end

  # A `belongs_to` column sorts by the lookup key of the record it names,
  # the text the list shows, not by the id it stores; any other column by
  # its value.
  defp sort_key(entry, field) do
    with %{} = rel <-
           Enum.find(ResourceInfo.relationships(entry.module), fn rel ->
             rel.type == :belongs_to and rel.source_attribute == field
           end),
         %{lookup_key: key} when not is_nil(key) <-
           Enum.find(Registry.all(), &(&1.module == rel.destination)) do
      Ash.Sort.expr_sort(^ref([rel.name], key))
    else
      _ -> field
    end
  end

  defp to_existing_attribute(field, public) when is_atom(field),
    do: if(field in public, do: field)

  defp to_existing_attribute(field, public), do: Enum.find(public, &(to_string(&1) == field))

  defp fetch_one(entry, ctx, filter) do
    with {:ok, query} <- base_query(entry, ctx, filter),
         {:ok, records} <- query |> Ash.Query.limit(1) |> Ash.read(ash_opts(ctx)) do
      case records do
        [record] -> {:ok, record}
        [] -> {:error, :not_found}
      end
    else
      {:error, error} -> logged(entry, "get", error)
    end
  end

  defp all_records(entry, ctx) do
    entry.module
    |> Ash.Query.for_read(action(entry, :read).name, %{}, ash_opts(ctx))
    |> Ash.Query.sort(sort(entry, nil))
    |> Ash.read(ash_opts(ctx))
    |> log_error(entry, "export")
  end

  # How many referrers of each resource a refused delete names, and how many
  # of those its message to a person shows.
  @referrers_named 20
  @referrers_shown 5

  # The records of other resources (the resource itself included) that
  # reference `id` through a belongs_to, per resource: a resource that
  # refers to it through two relationships (an exchange rate's base and
  # quote currency) is one entry, each record in it once.
  defp referrers(entry, ctx, id) do
    for other <- Registry.all(),
        rels =
          other.module
          |> ResourceInfo.relationships()
          |> Enum.filter(&(&1.type == :belongs_to and &1.destination == entry.module)),
        rels != [],
        records = referencing_any(other, rels, ctx, id),
        records != [],
        do: %{
          name: other.name,
          label: other.label,
          keys: records |> Enum.take(@referrers_named) |> Enum.map(&record_key(other, &1)),
          more?: length(records) > @referrers_named
        }
  end

  # Each relationship's referrers, one list in key order, each record once.
  defp referencing_any(other, rels, ctx, id) do
    key = primary_key(other)

    rels
    |> Enum.flat_map(&referencing(other, &1, ctx, id))
    |> Enum.uniq_by(&Map.get(&1, key))
    |> Enum.sort_by(&record_key(other, &1))
  end

  # In key order, so a refusal names the same records each time.
  defp referencing(other, rel, ctx, id) do
    other.module
    |> Ash.Query.filter(^ref(rel.source_attribute) == ^id)
    |> Ash.Query.sort([{other.lookup_key || primary_key(other), :asc}])
    |> Ash.Query.limit(@referrers_named + 1)
    |> Ash.read!(system_opts(ctx))
  end

  defp record_key(entry, record),
    do: Map.get(record, entry.lookup_key || primary_key(entry))

  # A refusal shown to a person names a few referrers: twenty ids make a
  # wall of text that says no more than a count does.
  defp referenced_text(%{label: label, keys: keys} = referenced) do
    {shown, rest} = Enum.split(keys, @referrers_shown)
    names = Enum.map_join(shown, ", ", &to_string/1)

    case {length(rest), Map.get(referenced, :more?, false)} do
      {0, false} -> "#{label}: #{names}"
      {0, true} -> "#{label}: #{names} and more"
      {n, false} -> "#{label}: #{names} and #{n} more"
      {n, true} -> "#{label}: #{names} and #{n}+ more"
    end
  end

  # -- restore ---------------------------------------------------------------

  # The version's values the create action accepts, by attribute name.
  defp restorable(entry, changes) do
    accept = action(entry, :create).accept |> Map.new(&{to_string(&1), &1})

    for {key, value} <- changes, Map.has_key?(accept, key), into: %{} do
      {Map.fetch!(accept, key), value}
    end
  end

  # -- CSV -------------------------------------------------------------------

  defp csv_columns(entry) do
    pk = primary_key(entry)
    public = entry.module |> ResourceInfo.public_attributes() |> Enum.map(& &1.name)
    [pk | List.delete(public, pk)]
  end

  defp csv_value(entry, keys, record, column) do
    value = Map.get(record, column)

    case belongs_to(entry, column) do
      nil -> csv_text(value)
      rel -> keys |> Map.get(rel.name, %{}) |> Map.get(value, value) |> csv_text()
    end
  end

  defp csv_text(nil), do: ""
  defp csv_text(%Decimal{} = value), do: Decimal.to_string(value, :normal)
  defp csv_text(value) when is_binary(value), do: neutralise_formula(value)
  defp csv_text(value) when is_atom(value), do: Atom.to_string(value)
  defp csv_text(value) when is_number(value), do: to_string(value)
  defp csv_text(%Date{} = value), do: Date.to_iso8601(value)
  defp csv_text(%DateTime{} = value), do: DateTime.to_iso8601(value)
  defp csv_text(%Time{} = value), do: Time.to_iso8601(value)
  defp csv_text(value), do: Jason.encode!(value)

  # A spreadsheet runs a cell that starts with `=`, `+`, `-`, `@`, a tab or a
  # carriage return as a formula, so a text that a tenant member wrote could
  # run in the spreadsheet of whoever exports it. Such a text is written with
  # a leading `'`, which the spreadsheet shows as text, and an import takes
  # the `'` off again (`restore_formula/1`). A text already starting with
  # `'`s before such a character gets one more, so the round trip gives back
  # every value exactly. Numbers, dates and the like are never prefixed.
  @formula_like ~r/\A'*[=+\-@\t\r]/

  defp neutralise_formula(text) do
    if Regex.match?(@formula_like, text), do: "'" <> text, else: text
  end

  defp restore_formula("'" <> rest = text) do
    if Regex.match?(@formula_like, rest), do: rest, else: text
  end

  defp restore_formula(text), do: text

  defp belongs_to(entry, attribute) do
    Enum.find(ResourceInfo.relationships(entry.module), fn rel ->
      rel.type == :belongs_to and rel.source_attribute == attribute
    end)
  end

  # For each belongs_to of the entry: id → target lookup key (`:id_to_key`,
  # for the records' ids) or lookup key → id (`:key_to_id`, for every target
  # record of the tenant).
  defp reference_keys(entry, ctx, records, :id_to_key) do
    for rel <- ResourceInfo.relationships(entry.module),
        rel.type == :belongs_to,
        target = Registry.all() |> Enum.find(&(&1.module == rel.destination)),
        target && target.lookup_key,
        into: %{} do
      ids =
        records
        |> Enum.map(&Map.get(&1, rel.source_attribute))
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq()

      pairs =
        if ids == [],
          do: [],
          else:
            target.module
            |> Ash.Query.filter(^ref(rel.destination_attribute) in ^ids)
            |> Ash.read!(system_opts(ctx))
            |> Enum.map(&{Map.get(&1, rel.destination_attribute), Map.get(&1, target.lookup_key)})

      {rel.name, Map.new(pairs)}
    end
  end

  defp parse_csv(entry, csv) do
    case __MODULE__.CSV.parse_string(csv, skip_headers: false) do
      [] ->
        {:error, :empty}

      [header | lines] ->
        columns = Enum.map(header, &String.trim/1)
        known = entry |> csv_columns() |> Enum.map(&to_string/1)

        case columns -- known do
          [] ->
            lines =
              lines
              |> Enum.with_index(2)
              |> Enum.reject(fn {values, _line} ->
                Enum.all?(values, &(String.trim(&1) == ""))
              end)
              |> Enum.map(fn {values, line} ->
                {line, Enum.map(values, &restore_formula/1)}
              end)

            {:ok, columns, lines}

          unknown ->
            Logger.warning("CSV for #{entry.name} has unknown columns #{inspect(unknown)}")
            {:error, {:unknown_columns, unknown}}
        end
    end
  rescue
    error in NimbleCSV.ParseError ->
      Logger.warning("CSV for #{entry.name} could not be read: #{Exception.message(error)}")
      {:error, {:unreadable, Exception.message(error)}}
  end

  # Each line as a row: its params (references resolved to ids), the record
  # with the same lookup key when there is one, and the errors found so far.
  defp plan_rows(lines, entry, ctx, columns, created \\ %{}) do
    pk = to_string(primary_key(entry))
    keys = reference_lookup(entry, ctx, created)

    Enum.map(lines, fn {line, values} ->
      raw = columns |> Enum.zip(values) |> Map.new() |> Map.delete(pk)
      {params, ref_errors} = resolve_references(entry, keys, raw)
      key_value = entry.lookup_key && Map.get(raw, to_string(entry.lookup_key))

      record =
        case key_value && get(entry, ctx, {:key, key_value}) do
          {:ok, record} -> record
          _ -> nil
        end

      %{
        line: line,
        key: key_value,
        label: key_value || row_label(entry, raw),
        action: if(record, do: :update, else: :create),
        record: record,
        params: params,
        errors: ref_errors
      }
    end)
  end

  # What names a row of a resource without a lookup key (an exchange rate),
  # for the preview and the report: its first three list fields as the
  # file writes them (a reference by its target's key, as the column holds
  # it). `nil` when the row states none of them.
  defp row_label(entry, raw) do
    entry.list_fields
    |> Enum.take(3)
    |> Enum.map(&Map.get(raw, to_string(&1)))
    |> Enum.reject(&(&1 in [nil, ""]))
    |> case do
      [] -> nil
      values -> Enum.join(values, " · ")
    end
  end

  # Lookup key → id for each belongs_to target, read now so a row sees the
  # records the rows before it created.
  # `created` (preview only) adds the keys earlier rows of the file create, for
  # a reference of the resource to itself.
  defp reference_lookup(entry, ctx, created) do
    for rel <- ResourceInfo.relationships(entry.module),
        rel.type == :belongs_to,
        target = Registry.all() |> Enum.find(&(&1.module == rel.destination)),
        target && target.lookup_key,
        into: %{} do
      pairs =
        target.module
        |> Ash.read!(system_opts(ctx))
        |> Map.new(
          &{to_string(Map.get(&1, target.lookup_key)), Map.get(&1, rel.destination_attribute)}
        )

      pairs = if target.module == entry.module, do: Map.merge(created, pairs), else: pairs
      {rel.source_attribute, pairs}
    end
  end

  defp resolve_references(_entry, keys, raw) do
    Enum.reduce(raw, {%{}, []}, fn {column, value}, {params, errors} ->
      value = if String.trim(value) == "", do: nil, else: value
      lookup = Enum.find_value(keys, fn {attr, map} -> if to_string(attr) == column, do: map end)

      cond do
        is_nil(lookup) or is_nil(value) ->
          {Map.put(params, column, value), errors}

        Map.has_key?(lookup, value) ->
          {Map.put(params, column, Map.fetch!(lookup, value)), errors}

        true ->
          {params, [%{field: column, message: "no record with key #{inspect(value)}"} | errors]}
      end
    end)
    |> then(fn {params, errors} -> {params, Enum.reverse(errors)} end)
  end

  defp changeset_errors(_entry, _ctx, %{errors: [_ | _]}), do: []

  defp changeset_errors(entry, ctx, %{record: nil, params: params}) do
    entry.module
    |> Ash.Changeset.for_create(action(entry, :create).name, params, ash_opts(ctx))
    |> changeset_field_errors()
  end

  defp changeset_errors(entry, ctx, %{record: record, params: params}) do
    record
    |> Ash.Changeset.for_update(action(entry, :update).name, params, ash_opts(ctx))
    |> changeset_field_errors()
  end

  defp changeset_field_errors(%{valid?: true}), do: []
  defp changeset_field_errors(changeset), do: field_errors(changeset, changeset.resource)

  defp save_row(_entry, _ctx, %{errors: [_ | _]} = row, report),
    do: %{report | failed: [public_row(row) | report.failed]}

  defp save_row(entry, ctx, row, report) do
    result =
      case row.record do
        nil -> create(entry, ctx, row.params)
        record -> update(entry, ctx, record, row.params)
      end

    case {result, row.action} do
      {{:ok, _}, :create} ->
        %{report | created: report.created + 1}

      {{:ok, _}, :update} ->
        %{report | updated: report.updated + 1}

      {{:error, error}, _} ->
        %{
          report
          | failed: [
              public_row(%{row | errors: field_errors(error, entry.module)}) | report.failed
            ]
        }
    end
  end

  defp public_row(row), do: Map.drop(row, [:params, :record])

  # -- helpers ---------------------------------------------------------------

  defp action(entry, type) do
    Expose.primary_action(entry.module, type) ||
      raise ArgumentError, "#{entry.name} has no primary #{type} action"
  end

  defp primary_key(entry), do: hd(ResourceInfo.primary_key(entry.module))

  defp ash_opts(ctx), do: [tenant: ctx.tenant_id, actor: ctx.actor]

  # What the page reads beside the records the viewer asked for (versions,
  # deleted records, the records that refer to one, reference keys), as the
  # system: a package domain authorises every call (`authorize: :always`),
  # so `authorize?: false` would be refused.
  defp system_opts(ctx), do: [tenant: ctx.tenant_id, actor: @system]

  # A `match` constraint's message holds the regex's source, which says
  # nothing to a person; the attribute's description says what the format
  # is, when the caller names the resource (see `field_errors/2`).
  defp error_message(%{message: "must match the pattern %{regex}"}, resource, field) do
    case resource && field && Ash.Resource.Info.attribute(resource, field) do
      %{description: description} when is_binary(description) and description != "" ->
        "is not in the expected format: " <> description

      _ ->
        "is not in the expected format"
    end
  end

  defp error_message(error, _resource, _field), do: error_message(error)

  # An Ash error's `message` is a template (`must match the pattern
  # %{regex}`) whose values are in `vars`.
  defp error_message(%{message: message} = error) when is_binary(message) and message != "" do
    error |> Map.get(:vars, []) |> Enum.reduce(message, &interpolate/2)
  end

  # Splode prefixes the message with the error's breadcrumbs ("Bread
  # Crumbs: > Error returned from: …"), which say nothing to a user.
  defp error_message(%{bread_crumbs: [_ | _]} = error),
    do: Exception.message(%{error | bread_crumbs: []})

  defp error_message(error), do: Exception.message(error)

  defp interpolate({key, value}, message),
    do: String.replace(message, "%{#{key}}", var_text(value))

  defp var_text(%Regex{} = regex), do: Regex.source(regex)
  defp var_text(value) when is_binary(value), do: value
  defp var_text(values) when is_list(values), do: Enum.map_join(values, ", ", &var_text/1)

  defp var_text(value) do
    if String.Chars.impl_for(value), do: to_string(value), else: inspect(value)
  end

  defp log_error({:error, error}, entry, what), do: logged(entry, what, error)
  defp log_error(result, _entry, _what), do: result

  defp logged(entry, what, error) do
    Logger.error("Resource #{entry.name} #{what} failed: #{inspect(error)}")
    {:error, error}
  end
end
