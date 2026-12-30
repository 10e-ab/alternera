defmodule Alternera.Mcp.ResourceTools do
  @moduledoc """
  Eight generic MCP tools over the hosted resources (spec 069, R9): list what
  exists, then query, get, create, update and delete records of any resource
  by its name `"<package>.<resource>"`, read what changed in them
  (`list_resource_changes`, from the resource's paper trail) and run a
  resource's calculations (`run_resource_calculation`: a generic action the
  resource lists in `read_only_actions`, such as a currency conversion).

  The tools are generic on purpose: a tool per resource would change the tool
  list, and every assistant's prompt, with each package. Every call runs
  through `Alternera.Resources.Records` with the MCP session's tenant and
  actor, so the resource's own policies apply on top of the tool's.

  A call is refused with `not_exposed` when the resource's `expose mcp:` does
  not list the action the tool runs (query and get: the primary read action,
  create, update and delete: the primary create, update and destroy action;
  a calculation: the action itself). A generic action that writes is never
  run here, exposed or not: a calculation changes nothing, so the tool
  needs no permission card.
  The errors are strings that start with a code: `unknown_resource`,
  `not_exposed`, `not_found`, `invalid`, `restricted`, `forbidden`.
  """

  use Ash.Resource,
    domain: Alternera.Mcp,
    authorizers: [Ash.Policy.Authorizer],
    fragments: [Alternera.Mcp.ApiRoutes]

  alias Alternera.Accounts.MemberName
  alias Alternera.Mcp.ErrorLog
  alias Alternera.Resource.Info, as: ResourceSdkInfo
  alias Alternera.Resource.Verifiers.Expose
  alias Alternera.Resources.Query
  alias Alternera.Resources.Records
  alias Alternera.Resources.Registry
  alias Ash.Resource.Info, as: ResourceInfo

  require Ash.Query
  require Logger

  @max_limit 200

  @tools [
    :list_resources,
    :query_resource_records,
    :get_resource_record,
    :create_resource_record,
    :update_resource_record,
    :delete_resource_record,
    :list_resource_changes,
    :run_resource_calculation
  ]

  # Snapshot keys that are not the record's own fields.
  @ignored_fields ~w(id tenant_id inserted_at updated_at)

  @doc "The names of the eight tools."
  @spec tools() :: [atom()]
  def tools, do: @tools

  json_api do
    type "resource-operation"

    routes do
      base "/tenants/:tenant_id"
      route :get, "/resources", :list_resources
      route :get, "/resources/changes", :list_resource_changes
    end
  end

  actions do
    action :list_resources, {:array, :map} do
      description """
      List the resources this proxy hosts for the current tenant: business data such as
      currencies, units of measure and VAT codes. Each entry has `name` (the
      "<package>.<resource>" you pass as `resource` to the other resource tools), `label`,
      `description`, `lookup_key` (the field that identifies a record in words, or null),
      `fields` (each with `name`, `type`, `required` and, for a fixed set of values, `one_of`)
      `mcp_actions` (the actions the resource exposes over MCP: `read` allows query and
      get, `create`, `update` and `destroy` the matching tools) and `calculations` (each with
      `name`, `description` and `arguments`, run with run_resource_calculation). Start here.
      """

      run fn _input, context -> list_resources(context) end
    end

    action :query_resource_records, :map do
      description """
      List the records of one resource in the current tenant, one page at a time. Returns
      `records` (each with its `id` and public fields) and `count` (the total that match,
      not the page size). `resource` is the name from list_resources. `filter` is a map of
      field to a value (equality) or to `{"op": op, "value": value}` with op one of
      eq, not_eq, contains (case-insensitive text), gt, gte, lt, lte; its conditions are all
      AND-ed. For and/or/not, give `query` instead: the Resources page's advanced search, a
      group `{"combinator": "and"|"or", "not": bool, "conditions": [{"field", "operator",
      "value"}], "groups": [group]}` whose fields and operators describe_resource_search_fields
      lists; a condition the resource cannot use is refused with `invalid`, naming it. Or give
      `search`, the page's simple search: a text looked for in the fields `search_in` names
      (by default the lookup key and the text list fields). `filter` applies on top of either;
      `query` and `search` together are refused. `sort` is a list of
      field names, a leading "-" for descending (["-decimals", "code"]); by default the lookup
      key. A reference sorts by the lookup key of the record it names, under either of its
      names; a name that is not a field is refused with `invalid`. `limit` is 1 to 200 (default 50, larger values are capped at 200), `offset` skips
      records. Needs the resource to expose `read` over MCP.
      """

      argument :resource, :string do
        allow_nil? false
        description ~s|The resource name, "<package>.<resource>" (see list_resources)|
      end

      argument :filter, :map do
        description ~s|Field to value, or field to {"op": "gt", "value": 1}|
      end

      argument :query, :map do
        description ~s|An advanced search: {"combinator": "or", "conditions": [{"field": "code", "operator": "eq", "value": "SEK"}], "groups": []}|
      end

      argument :search, :string do
        description "A simple search: text looked for in the search_in fields"
      end

      argument :search_in, {:array, :string} do
        description "The fields a simple search looks in (default: the lookup key and text list fields)"
      end

      argument :sort, {:array, :string} do
        description ~s|Field names, "-field" for descending, e.g. ["-name"]|
      end

      argument :limit, :integer do
        description "Records per page, 1 to 200 (default 50)"
        constraints min: 1
      end

      argument :offset, :integer do
        description "Records to skip (default 0)"
        constraints min: 0
      end

      run fn input, context -> query_records(input.arguments, context) end
    end

    action :get_resource_record, :map do
      description """
      One record of a resource, found by `id` (the record's uuid) or by `key` (the value of the
      resource's lookup key, e.g. the currency code "SEK"; see lookup_key in list_resources).
      Give one of them. Fails with `not_found` when no record in the current tenant matches.
      Needs the resource to expose `read` over MCP.
      """

      argument :resource, :string do
        allow_nil? false
        description ~s|The resource name, "<package>.<resource>"|
      end

      argument :id, :string, description: "The record's id"
      argument :key, :string, description: "The record's lookup key value"

      run fn input, context -> get_record(input.arguments, context) end
    end

    action :create_resource_record, :map do
      description """
      Create a record. `fields` is a map of field name to value, using the fields and types
      from list_resources (decimals and dates as strings, a reference to another record by its
      id). Returns the record, or `invalid` with a message per field that is wrong. Needs the
      tenant_admin role and the resource to expose `create` over MCP.
      """

      argument :resource, :string do
        allow_nil? false
        description ~s|The resource name, "<package>.<resource>"|
      end

      argument :fields, :map do
        allow_nil? false
        description ~s|Field name to value, e.g. {"code": "SEK", "name": "Krona"}|
      end

      run fn input, context -> create_record(input.arguments, context) end
    end

    action :update_resource_record, :map do
      description """
      Change fields of a record found by `id` or by `key` (the lookup key value). `fields` holds
      only the fields to change. Returns the record, or `invalid` with a message per field that
      is wrong, or `not_found`. Needs the tenant_admin role and the resource to expose
      `update` over MCP.
      """

      argument :resource, :string do
        allow_nil? false
        description ~s|The resource name, "<package>.<resource>"|
      end

      argument :id, :string, description: "The record's id"
      argument :key, :string, description: "The record's lookup key value"

      argument :fields, :map do
        allow_nil? false
        description "Field name to new value, only the fields to change"
      end

      run fn input, context -> update_record(input.arguments, context) end
    end

    action :delete_resource_record, :map do
      description """
      Delete a record found by `id` or by `key` (the lookup key value). Returns
      `{"deleted": true}`. When other records still reference it, nothing is deleted and the
      `restricted` error names the records that do. Needs the tenant_admin role and the
      resource to expose `destroy` over MCP; most resources do not.
      """

      argument :resource, :string do
        allow_nil? false
        description ~s|The resource name, "<package>.<resource>"|
      end

      argument :id, :string, description: "The record's id"
      argument :key, :string, description: "The record's lookup key value"

      run fn input, context -> delete_record(input.arguments, context) end
    end

    action :run_resource_calculation, :map do
      description """
      Run a resource's calculation, one of the `calculations` list_resources names (a currency
      conversion, a unit conversion), with `input`, argument name to value (decimals and dates
      as strings). It reads the tenant's records and changes nothing. Returns `{"result": …}`,
      what the calculation answers, or `invalid` with what is wrong.
      """

      argument :resource, :string do
        allow_nil? false
        description ~s|The resource name, "<package>.<resource>"|
      end

      argument :calculation, :string do
        allow_nil? false
        description "The calculation's name, from list_resources"
      end

      argument :input, :map do
        description ~s|Argument name to value, e.g. {"amount": "100", "from": "SEK", "to": "EUR"}|
      end

      run fn input, context -> run_calculation(input.arguments, context) end
    end

    action :list_resource_changes, :map do
      description """
      What changed in a resource's records, newest first, from its history: each change has
      `record_id`, `key` (the record's lookup key value), `action` (create, update or destroy),
      `at` (ISO 8601), `by` (the user, or "system") and `changes` (field to `{"from", "to"}`;
      a reference as the target's id). Give `id` or `key` for one record (a deleted record by
      `id`), none for every record. `since` (ISO 8601) keeps changes at or after it. `limit` is
      1 to 200 (default 50); `count` is how many match. Needs the resource to expose `read`.
      """

      argument :resource, :string do
        allow_nil? false
        description ~s|The resource name, "<package>.<resource>"|
      end

      argument :id, :string, description: "One record's id"
      argument :key, :string, description: "One record's lookup key value"
      argument :since, :string, description: ~s|Changes at or after, ISO 8601 ("2026-11-01")|

      argument :limit, :integer do
        description "Changes per call, 1 to 200 (default 50)"
        constraints min: 1
      end

      run fn input, context -> list_changes(input.arguments, context) end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Reads and writes need the :resources feature; a delete does not, so a
    # tenant whose licence lapsed can still remove its records.
    policy action([
             :list_resources,
             :query_resource_records,
             :get_resource_record,
             :list_resource_changes,
             :run_resource_calculation
           ]) do
      forbid_unless {Alternera.Policies.FeatureEnabled, feature: :resources}

      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}
    end

    policy action([:create_resource_record, :update_resource_record]) do
      forbid_unless {Alternera.Policies.FeatureEnabled, feature: :resources}

      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin]}
    end

    policy action(:delete_resource_record) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin]}
    end
  end

  # -- list -------------------------------------------------------------------

  defp list_resources(_context) do
    {:ok, Enum.map(Registry.all(), &describe/1)}
  end

  defp describe(entry) do
    %{
      name: entry.name,
      label: entry.label,
      description: entry.description,
      lookup_key: entry.lookup_key && to_string(entry.lookup_key),
      fields: entry |> Records.external_fields() |> Enum.map(&field/1),
      mcp_actions: entry.expose.mcp |> Enum.map(&to_string/1),
      calculations: Enum.map(calculation_actions(entry), &calculation/1)
    }
  end

  # The read-only generic actions the resource exposes over MCP.
  defp calculation_actions(entry) do
    read_only = ResourceSdkInfo.read_only_actions(entry.module)

    for name <- entry.expose.mcp,
        name in read_only,
        %{type: :action} = action <- [ResourceInfo.action(entry.module, name)],
        do: action
  end

  defp calculation(action) do
    %{
      name: to_string(action.name),
      description: action.description,
      arguments:
        for argument <- action.arguments,
            argument.public?,
            argument.name != :tenant_id do
          %{
            name: to_string(argument.name),
            type: type_name(argument.type),
            required: not argument.allow_nil? and is_nil(argument.default),
            description: argument.description
          }
        end
    }
  end

  defp field(attr) do
    base = %{
      name: to_string(attr.name),
      type: type_name(attr.type),
      required: not attr.allow_nil? and is_nil(attr.default)
    }

    case attr.constraints[:one_of] do
      values when is_list(values) -> Map.put(base, :one_of, Enum.map(values, &to_string/1))
      _ -> base
    end
  end

  defp type_name({:array, type}), do: "array of " <> type_name(type)

  defp type_name(type) do
    case Enum.find(Ash.Type.short_names(), fn {_short, module} -> module == type end) do
      {short, _} -> to_string(short)
      nil -> type |> inspect() |> String.split(".") |> List.last() |> String.downcase()
    end
  end

  # -- reads ------------------------------------------------------------------

  defp query_records(args, context) do
    with {:ok, ctx} <- ctx(context),
         {:ok, entry} <- exposed(args.resource, :read),
         {:ok, sort} <- parse_sort(entry, args[:sort]),
         {:ok, where} <- search_where(entry, ctx, args),
         opts = query_opts(args, sort) ++ [where: where],
         {:ok, page} <- page(entry, ctx, opts) do
      {:ok, page}
    else
      {:error, error} -> failure("query", args, error)
    end
  end

  # The `:where` of an advanced `query` or a simple `search`, as the
  # Resources page compiles them (`Resources.Query`); nil for neither.
  defp search_where(entry, ctx, args) do
    query = args[:query]
    search = if is_binary(args[:search]) and String.trim(args[:search]) != "", do: args[:search]
    search_in = args[:search_in]

    cond do
      is_map(query) and search ->
        {:error, :query_and_search}

      search_in not in [nil, []] and is_nil(search) ->
        {:error, :search_in_without_search}

      is_map(query) ->
        compile_query(entry, ctx, query)

      true ->
        with {:ok, fields} <- search_in_fields(entry, search_in) do
          Query.simple(entry, ctx, search, fields)
        end
    end
  end

  @doc """
  The fields a simple search of `entry` looks in: `fields` when each is a
  field the search may name (`Resources.Query.fields/1`), the default
  (`Query.default_search_in/1`) for nil or `[]`, else
  `{:error, {:unknown_search_in, names}}`. An unknown name would otherwise
  be dropped, and a search in no field matches nothing.
  """
  @spec search_in_fields(Registry.entry(), [String.t()] | nil) ::
          {:ok, [String.t()]} | {:error, {:unknown_search_in, [String.t()]}}
  def search_in_fields(entry, fields) when fields in [nil, []],
    do: {:ok, Query.default_search_in(entry)}

  def search_in_fields(entry, fields) do
    known = Query.fields(entry)

    case Enum.reject(fields, &Map.has_key?(known, &1)) do
      [] -> {:ok, Enum.uniq(fields)}
      unknown -> {:error, {:unknown_search_in, unknown}}
    end
  end

  @doc """
  The filter the advanced query tree `query` compiles to for `entry`
  (`Resources.Query.compile/3`, its keys made strings first), or
  `{:error, {:query_invalid, messages}}` naming each condition that cannot
  be used.
  """
  @spec compile_query(Registry.entry(), Records.ctx(), map()) ::
          {:ok, Ash.Expr.t() | nil} | {:error, {:query_invalid, [String.t()]}}
  def compile_query(entry, ctx, query) do
    case Query.compile(entry, ctx, deep_stringify(query)) do
      {:ok, where} -> {:ok, where}
      {:error, messages} -> {:error, {:query_invalid, messages}}
    end
  end

  @doc """
  A page of `entry`'s records for the `Records.list/3` options `opts`, each
  record as the query tool returns it, and the `count` that match.
  """
  @spec page(Registry.entry(), Records.ctx(), keyword()) ::
          {:ok, %{records: [map()], count: non_neg_integer()}} | {:error, term()}
  def page(entry, ctx, opts) do
    with {:ok, %{records: records, count: count}} <- Records.list(entry, ctx, opts) do
      {:ok, %{records: Enum.map(records, &record(entry, &1)), count: count}}
    end
  end

  defp query_opts(args, sort) do
    [
      filter: stringify_keys(args[:filter] || %{}),
      limit: min(args[:limit] || 50, @max_limit),
      offset: args[:offset] || 0
    ] ++ if(sort == :default, do: [], else: [sort: sort])
  end

  defp deep_stringify(%{} = map) when not is_struct(map),
    do: Map.new(map, fn {k, v} -> {to_string(k), deep_stringify(v)} end)

  defp deep_stringify(list) when is_list(list), do: Enum.map(list, &deep_stringify/1)
  defp deep_stringify(value), do: value

  defp get_record(args, context) do
    with {:ok, ctx} <- ctx(context),
         {:ok, entry} <- exposed(args.resource, :read),
         {:ok, ref} <- record_ref(args),
         {:ok, record} <- Records.get(entry, ctx, ref) do
      {:ok, record(entry, record)}
    else
      {:error, error} -> failure("get", args, error)
    end
  end

  # -- calculations -----------------------------------------------------------

  defp run_calculation(args, context) do
    with {:ok, ctx} <- ctx(context),
         {:ok, entry} <- Registry.get(args.resource) |> known(args.resource),
         {:ok, action} <- find_calculation(entry, args.calculation),
         {:ok, result} <-
           Records.run_action(entry, ctx, action.name, stringify_keys(args[:input] || %{})) do
      {:ok, %{result: json(result)}}
    else
      {:error, error} -> failure("calculation", args, error)
    end
  end

  defp known(nil, name), do: {:error, {:unknown_resource, name}}
  defp known(entry, _name), do: {:ok, entry}

  defp find_calculation(entry, name) do
    case Enum.find(calculation_actions(entry), &(to_string(&1.name) == name)) do
      nil -> {:error, {:no_calculation, entry.name, name, calculation_actions(entry)}}
      action -> {:ok, action}
    end
  end

  # -- history ----------------------------------------------------------------

  defp list_changes(args, context) do
    with {:ok, ctx} <- ctx(context),
         {:ok, entry} <- exposed(args.resource, :read),
         {:ok, ids} <- change_ids(entry, ctx, args),
         {:ok, since} <- parse_since(args[:since]),
         limit = min(args[:limit] || 50, @max_limit),
         {:ok, versions, count} <-
           Records.changes(entry, ctx, record_ids: ids, since: since, limit: limit),
         {:ok, history} <- predecessors(entry, ctx, versions),
         {:ok, references} <- reference_names(entry, ctx, Enum.concat(Map.values(history))) do
      labels = actor_labels(versions)
      fields = entry.module |> ResourceInfo.public_attributes() |> Enum.map(&to_string(&1.name))
      fields = {fields, references}

      {:ok,
       %{
         changes: Enum.map(versions, &change(entry, &1, history, labels, fields)),
         count: count
       }}
    else
      {:error, error} -> failure("changes", args, error)
    end
  end

  # One record's id (a deleted one's too, by id), or nil for all of them.
  defp change_ids(_entry, _ctx, %{id: id}) when is_binary(id) and id != "" do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> {:ok, [uuid]}
      :error -> {:error, {:bad_id, id}}
    end
  end

  defp change_ids(entry, ctx, %{key: key} = args) when is_binary(key) and key != "" do
    with {:ok, ref} <- record_ref(args),
         {:ok, record} <- Records.get(entry, ctx, ref) do
      {:ok, [Map.fetch!(record, hd(ResourceInfo.primary_key(entry.module)))]}
    end
  end

  defp change_ids(_entry, _ctx, _args), do: {:ok, nil}

  defp parse_since(nil), do: {:ok, nil}
  defp parse_since(""), do: {:ok, nil}

  defp parse_since(text) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} ->
        {:ok, at}

      {:error, _not_a_datetime} ->
        # Without an offset (what a model often writes) or a date alone: UTC.
        with {:error, _no_naive} <- naive_since(text),
             {:error, _not_a_date} <- Date.from_iso8601(text) do
          {:error, {:bad_since, text}}
        else
          {:ok, %NaiveDateTime{} = at} -> {:ok, DateTime.from_naive!(at, "Etc/UTC")}
          {:ok, %Date{} = date} -> {:ok, DateTime.new!(date, ~T[00:00:00], "Etc/UTC")}
        end
    end
  end

  defp naive_since(text), do: NaiveDateTime.from_iso8601(text)

  # For each record the listed versions belong to, its versions in the
  # order to diff them: the listed ones, newest first, and the one before
  # the oldest of them. A record's versions newer than one listed are all
  # listed too (the page is the newest that match), so one more version
  # per record is all a diff needs.
  defp predecessors(entry, ctx, versions) do
    versions
    |> Enum.group_by(& &1.version_source_id)
    |> Enum.reduce_while({:ok, %{}}, fn {id, listed}, {:ok, acc} ->
      oldest = List.last(listed)

      case Records.version_before(entry, ctx, id, oldest) do
        {:ok, nil} -> {:cont, {:ok, Map.put(acc, id, listed)}}
        {:ok, before} -> {:cont, {:ok, Map.put(acc, id, listed ++ [before])}}
        {:error, _logged} = error -> {:halt, error}
      end
    end)
  end

  defp change(entry, version, history, labels, fields) do
    previous =
      history
      |> Map.get(version.version_source_id, [])
      |> Enum.drop_while(&(&1.id != version.id))
      |> Enum.at(1)

    after_ = snapshot(version, fields)

    %{
      record_id: version.version_source_id,
      key: entry.lookup_key && json(Map.get(after_, to_string(entry.lookup_key))),
      action: to_string(version.version_action_type),
      at: json(version.version_inserted_at),
      by: Map.get(labels, version.actor_id, "system"),
      changes:
        if(version.version_action_type == :destroy,
          do: %{},
          else: diff(snapshot(previous, fields), after_)
        )
    }
  end

  defp snapshot(nil, _fields), do: %{}

  defp snapshot(version, {fields, references}) do
    for {key, value} <- version.changes || %{},
        key = to_string(key),
        key in fields,
        key not in @ignored_fields,
        into: %{},
        do: named(references, key, value)
  end

  # A reference stored as an id is shown, as everywhere outside the proxy,
  # by its field (`base_currency_code`) and the key of the record it names;
  # an id whose record is gone stays an id.
  defp named(references, key, value) do
    case Map.get(references, key) do
      nil -> {key, value}
      {field, keys} -> {field, Map.get(keys, value, value)}
    end
  end

  # For each reference by key: its attribute → `{field, %{id => key}}` over
  # the ids the versions name.
  defp reference_names(entry, ctx, versions) do
    entry.module
    |> Alternera.Resource.Info.reference_keys()
    |> Enum.reduce_while({:ok, %{}}, fn reference, {:ok, acc} ->
      attribute = to_string(reference.attribute)

      ids =
        versions
        |> Enum.map(&Map.get(&1.changes || %{}, attribute))
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq()

      destination = Enum.find(Registry.all(), &(&1.module == reference.destination))

      case destination && Records.keys(destination, ctx, ids) do
        nil -> {:cont, {:ok, acc}}
        {:ok, keys} -> {:cont, {:ok, Map.put(acc, attribute, {to_string(reference.field), keys})}}
        {:error, _logged} = error -> {:halt, error}
      end
    end)
  end

  defp diff(from, to) do
    for key <- Enum.uniq(Map.keys(from) ++ Map.keys(to)),
        Map.get(from, key) != Map.get(to, key),
        into: %{},
        do: {key, %{from: json(Map.get(from, key)), to: json(Map.get(to, key))}}
  end

  # The users who made the versions, by id: their email.
  defp actor_labels(versions) do
    case versions |> Enum.map(& &1.actor_id) |> Enum.reject(&is_nil/1) |> Enum.uniq() do
      [] ->
        %{}

      ids ->
        Alternera.Accounts.User
        |> Ash.Query.filter(id in ^ids)
        |> Ash.Query.select([:id, :name])
        |> Ash.read(authorize?: false)
        |> case do
          {:ok, users} ->
            Map.new(users, &{&1.id, MemberName.shown(&1)})

          {:error, error} ->
            Logger.error(
              "Resource tool changes: could not read the versions' users: #{inspect(error)}"
            )

            %{}
        end
    end
  end

  # -- writes -----------------------------------------------------------------

  defp create_record(args, context) do
    with {:ok, ctx} <- ctx(context),
         {:ok, entry} <- exposed(args.resource, :create),
         {:ok, record} <- Records.create(entry, ctx, stringify_keys(args.fields)),
         {:ok, record} <- Records.load_reference_keys(entry, ctx, record) do
      {:ok, record(entry, record)}
    else
      {:error, error} -> failure("create", args, error)
    end
  end

  defp update_record(args, context) do
    with {:ok, ctx} <- ctx(context),
         {:ok, entry} <- exposed(args.resource, :update),
         {:ok, ref} <- record_ref(args),
         {:ok, record} <- Records.get(entry, ctx, ref),
         {:ok, updated} <- Records.update(entry, ctx, record, stringify_keys(args.fields)),
         {:ok, updated} <- Records.load_reference_keys(entry, ctx, updated) do
      {:ok, record(entry, updated)}
    else
      {:error, error} -> failure("update", args, error)
    end
  end

  defp delete_record(args, context) do
    with {:ok, ctx} <- ctx(context),
         {:ok, entry} <- exposed(args.resource, :destroy),
         {:ok, ref} <- record_ref(args) do
      delete(entry, ctx, ref)
    else
      {:error, error} -> failure("delete", args, error)
    end
  end

  @doc """
  Deletes the record `ref` (`{:id, id}` or `{:key, value}`) of `entry`. The
  exposure check is the caller's; this is the part after it, public so the
  `restricted` mapping can be tested with an entry that exposes `:destroy`.
  """
  @spec delete(Registry.entry(), Records.ctx(), {:id | :key, term()}) ::
          {:ok, %{deleted: true}} | {:error, String.t()}
  def delete(entry, ctx, ref) do
    with {:ok, record} <- Records.get(entry, ctx, ref),
         :ok <- Records.delete(entry, ctx, record) do
      {:ok, %{deleted: true}}
    else
      {:error, error} -> failure("delete", %{resource: entry.name}, error)
    end
  end

  # -- shared -----------------------------------------------------------------

  defp ctx(context) do
    case Map.get(context, :tenant) do
      tenant when is_binary(tenant) ->
        {:ok, %{tenant_id: tenant, actor: Map.get(context, :actor)}}

      _none ->
        {:error, :no_tenant}
    end
  end

  @doc """
  The registry entry of the resource `name` if it exposes its primary read
  action over MCP: what query and get need, and what the resource saved-search
  tools (`Mcp.ResourceSearchTools`) check before they read records.
  """
  @spec readable(String.t()) :: {:ok, Registry.entry()} | {:error, term()}
  def readable(name), do: exposed(name, :read)

  # The entry of `name`, if it exposes the primary action of `type` over MCP.
  defp exposed(name, type) do
    case Registry.get(name) do
      nil ->
        {:error, {:unknown_resource, name}}

      entry ->
        action = Expose.primary_action(entry.module, type)

        if action && action.name in entry.expose.mcp do
          {:ok, entry}
        else
          {:error, {:not_exposed, name, action && action.name, type, entry.expose.mcp}}
        end
    end
  end

  defp record_ref(%{id: id}) when is_binary(id) and id != "", do: {:ok, {:id, id}}
  defp record_ref(%{key: key}) when is_binary(key) and key != "", do: {:ok, {:key, key}}
  defp record_ref(_args), do: {:error, :no_reference}

  defp parse_sort(_entry, nil), do: {:ok, :default}
  defp parse_sort(_entry, []), do: {:ok, :default}

  defp parse_sort(entry, sort) when is_list(sort) do
    parsed =
      Enum.map(sort, fn text ->
        {name, dir} = sort_direction(text)
        {name, dir, sort_field(entry, name)}
      end)

    case for({name, _dir, :error} <- parsed, do: name) do
      [] -> {:ok, for({_name, dir, {:ok, field}} <- parsed, do: {field, dir})}
      unknown -> {:error, {:unknown_sort, unknown}}
    end
  end

  @doc """
  The field and direction a sort text names: `"-field"` descending,
  `"field"` (or `"+field"`) ascending.
  """
  @spec sort_direction(String.t()) :: {String.t(), :asc | :desc}
  def sort_direction(text) do
    case String.trim(text) do
      "-" <> field -> {field, :desc}
      field -> {String.trim_leading(field, "+"), :asc}
    end
  end

  @doc """
  The attribute a sort names for `entry`, as `Records.list/3` sorts by it:
  a public attribute by its own name, or a reference by the name it has
  outside the proxy (`currency_code`) as the attribute that holds it
  (`currency_id`), which sorts by the lookup key of the record it names.
  `:error` for any other name: a sort is never dropped unseen. The query
  tool and a saved search's sort both take these names.
  """
  @spec sort_field(Registry.entry(), String.t()) :: {:ok, String.t()} | :error
  def sort_field(entry, name) do
    reference =
      entry.module
      |> ResourceSdkInfo.reference_keys()
      |> Enum.find(&(to_string(&1.field) == name))

    cond do
      reference -> {:ok, to_string(reference.attribute)}
      Map.has_key?(Query.fields(entry), name) -> {:ok, name}
      true -> :error
    end
  end

  @doc """
  The name MCP shows the attribute `field` of `entry` by, the reverse of
  `sort_field/2`: a reference's outside name for the attribute that holds
  it, any other field as it is.
  """
  @spec sort_name(Registry.entry(), String.t()) :: String.t()
  def sort_name(entry, field) do
    entry.module
    |> ResourceSdkInfo.reference_keys()
    |> Enum.find_value(field, &(to_string(&1.attribute) == field && to_string(&1.field)))
  end

  defp stringify_keys(map) when is_map(map), do: Map.new(map, fn {k, v} -> {to_string(k), v} end)

  # The primary key and the external fields (a reference by its key), as
  # JSON-safe values.
  defp record(entry, record) do
    pk = ResourceInfo.primary_key(entry.module)
    names = Enum.uniq(pk ++ Enum.map(Records.external_fields(entry), & &1.name))

    Map.new(names, fn name -> {name, json(Map.get(record, name))} end)
  end

  defp json(%Decimal{} = value), do: Decimal.to_string(value)
  defp json(%DateTime{} = value), do: DateTime.to_iso8601(value)
  defp json(%NaiveDateTime{} = value), do: NaiveDateTime.to_iso8601(value)
  defp json(%Date{} = value), do: Date.to_iso8601(value)
  defp json(%Time{} = value), do: Time.to_iso8601(value)
  defp json(value) when is_boolean(value) or is_nil(value), do: value
  defp json(value) when is_atom(value), do: Atom.to_string(value)
  defp json(value) when is_list(value), do: Enum.map(value, &json/1)
  defp json(%_{} = value), do: inspect(value)
  defp json(value) when is_map(value), do: Map.new(value, fn {k, v} -> {k, json(v)} end)
  defp json(value), do: value

  @doc """
  An error of a resource tool as the string it answers with, starting with
  its code (`invalid`, `not_exposed`, ...), logged first. `args[:resource]`
  names the resource in the message.
  """
  @spec failure(String.t(), map(), term()) :: {:error, String.t()}
  def failure(operation, args, error) do
    {level, message} = explain(error, args)
    log(level, "Resource tool #{operation} on #{inspect(args[:resource])}: #{message}", error)
    {:error, message}
  end

  defp log(:error, message, error), do: ErrorLog.log(message, error)
  defp log(:warning, message, _error), do: Logger.warning(message)

  defp explain(:no_tenant, _args),
    do: {:warning, "no_tenant: resources belong to a tenant; this call has none"}

  defp explain({:bad_id, id}, _args),
    do:
      {:warning,
       "invalid: id #{inspect(id)} is not a record id; give a record's lookup value as `key`"}

  defp explain({:bad_since, text}, _args),
    do: {:warning, "invalid: since #{inspect(text)} is not an ISO 8601 date or date and time"}

  defp explain(:query_and_search, _args),
    do: {:warning, "invalid: give an advanced `query` or a simple `search`, not both"}

  defp explain(:search_in_without_search, _args),
    do: {:warning, "invalid: `search_in` is where a simple `search` looks; give the `search` too"}

  defp explain({:unknown_search_in, unknown}, args) do
    known = args[:resource] |> resource_fields() |> Enum.join(", ")

    {:warning,
     "invalid: search_in names #{Enum.join(unknown, ", ")}, not fields of " <>
       "#{args[:resource]} (fields: #{known})"}
  end

  defp explain({:unknown_sort, unknown}, args) do
    known = args[:resource] |> resource_fields() |> Enum.join(", ")

    {:warning,
     "invalid: sort names #{Enum.join(unknown, ", ")}, not fields of " <>
       "#{args[:resource]} (fields: #{known})"}
  end

  defp explain({:query_invalid, messages}, _args),
    do: {:warning, "invalid: " <> Enum.join(messages, "; ")}

  defp explain(:no_reference, _args),
    do: {:warning, "invalid: give the record's `id` or its lookup `key`"}

  defp explain(:no_lookup_key, args),
    do:
      {:warning,
       "invalid: #{args[:resource]} has no lookup key; give the record's `id` (see list_resources)"}

  defp explain(:not_found, args),
    do: {:warning, "not_found: no #{args[:resource]} record matches in this tenant"}

  defp explain({:unknown_resource, name}, _args) do
    known = Enum.map_join(Registry.all(), ", ", & &1.name)
    {:warning, "unknown_resource: no resource `#{name}` in this build (known: #{known})"}
  end

  defp explain({:not_exposed, name, action, type, mcp}, _args) do
    what = if action, do: inspect(action), else: "a primary #{type} action"

    {:warning,
     "not_exposed: #{name} does not expose #{what} over MCP " <>
       "(exposed: #{Enum.map_join(mcp, ", ", &to_string/1)})"}
  end

  defp explain({:no_calculation, resource, name, known}, _args) do
    names = Enum.map_join(known, ", ", &to_string(&1.name))

    {:warning,
     "not_exposed: #{resource} has no calculation #{inspect(name)} open to MCP " <>
       "(calculations: #{if names == "", do: "none", else: names})"}
  end

  defp explain({:referenced, referenced}, _args) do
    {:warning,
     "restricted: still referenced by " <>
       Enum.map_join(referenced, "; ", fn %{name: name, label: label, keys: keys} = ref ->
         more = if Map.get(ref, :more?, false), do: " and more", else: ""
         "#{label} (#{name}): #{Enum.map_join(keys, ", ", &to_string/1)}#{more}"
       end)}
  end

  defp explain(%{class: :forbidden}, _args),
    do: {:warning, "forbidden: you may not do this to these records"}

  defp explain(error, args) do
    errors = Records.field_errors(error, resource_module(args))

    text =
      Enum.map_join(errors, "; ", fn
        %{field: nil, message: message} -> message
        %{field: field, message: message} -> "#{field}: #{message}"
      end)

    if match?(%{class: :invalid}, error),
      do: {:warning, "invalid: " <> text},
      else: {:error, "error: " <> text}
  end

  defp resource_fields(name) do
    case is_binary(name) && Registry.get(name) do
      %{} = entry -> entry |> Query.fields() |> Map.keys() |> Enum.sort()
      _ -> []
    end
  end

  # The resource module a tool call names, so a field error can say what a
  # format is (`Records.field_errors/2`).
  defp resource_module(args) do
    case is_binary(args[:resource]) && Registry.get(args[:resource]) do
      %{module: module} -> module
      _ -> nil
    end
  end
end
