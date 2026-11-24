defmodule AlterneraProxy.Mcp.ResourceTools do
  @moduledoc """
  Six generic MCP tools over the hosted resources (spec 069, R9): list what
  exists, then query, get, create, update and delete records of any resource
  by its name `"<package>.<resource>"`.

  The tools are generic on purpose: a tool per resource would change the tool
  list, and every assistant's prompt, with each package. Every call runs
  through `AlterneraProxy.Resources.Records` with the MCP session's tenant and
  actor, so the resource's own policies apply on top of the tool's.

  A call is refused with `not_exposed` when the resource's `expose mcp:` does
  not list the action the tool runs (query and get: the primary read action,
  create, update and delete: the primary create, update and destroy action).
  The errors are strings that start with a code: `unknown_resource`,
  `not_exposed`, `not_found`, `invalid`, `restricted`, `forbidden`.
  """

  use Ash.Resource, domain: AlterneraProxy.Mcp, authorizers: [Ash.Policy.Authorizer]

  alias AlterneraProxy.Mcp.ErrorLog
  alias AlterneraProxy.Resource.Verifiers.Expose
  alias AlterneraProxy.Resources.Records
  alias AlterneraProxy.Resources.Registry
  alias Ash.Resource.Info, as: ResourceInfo

  require Logger

  @max_limit 200

  @tools [
    :list_resources,
    :query_resource_records,
    :get_resource_record,
    :create_resource_record,
    :update_resource_record,
    :delete_resource_record
  ]

  @doc "The names of the six tools."
  @spec tools() :: [atom()]
  def tools, do: @tools

  actions do
    action :list_resources, {:array, :map} do
      description """
      List the resources this proxy hosts for the current tenant: business data such as
      currencies, units of measure and VAT codes. Each entry has `name` (the
      "<package>.<resource>" you pass as `resource` to the other resource tools), `label`,
      `description`, `lookup_key` (the field that identifies a record in words, or null),
      `fields` (each with `name`, `type`, `required` and, for a fixed set of values, `one_of`)
      and `mcp_actions` (the actions the resource exposes over MCP: `read` allows query and
      get, `create`, `update` and `destroy` the matching tools). Start here.
      """

      run fn _input, context -> list_resources(context) end
    end

    action :query_resource_records, :map do
      description """
      List the records of one resource in the current tenant, one page at a time. Returns
      `records` (each with its `id` and public fields) and `count` (the total that match,
      not the page size). `resource` is the name from list_resources. `filter` is a map of
      field to a value (equality) or to `{"op": op, "value": value}` with op one of
      eq, not_eq, contains (case-insensitive text), gt, gte, lt, lte. `sort` is a list of
      field names, a leading "-" for descending (["-decimals", "code"]); by default the lookup
      key. `limit` is 1 to 200 (default 50, larger values are capped at 200), `offset` skips
      records. Needs the resource to expose `read` over MCP.
      """

      argument :resource, :string do
        allow_nil? false
        description ~s|The resource name, "<package>.<resource>" (see list_resources)|
      end

      argument :filter, :map do
        description ~s|Field to value, or field to {"op": "gt", "value": 1}|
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
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Reads and writes need the :resources feature; a delete does not, so a
    # tenant whose licence lapsed can still remove its records.
    policy action([:list_resources, :query_resource_records, :get_resource_record]) do
      forbid_unless {AlterneraProxy.Policies.FeatureEnabled, feature: :resources}

      authorize_if {AlterneraProxy.Checks.ApiKeyRole,
                    roles: [:tenant_admin, :test_admin, :log_viewer]}
    end

    policy action([:create_resource_record, :update_resource_record]) do
      forbid_unless {AlterneraProxy.Policies.FeatureEnabled, feature: :resources}

      authorize_if {AlterneraProxy.Checks.ApiKeyRole, roles: [:tenant_admin]}
    end

    policy action(:delete_resource_record) do
      authorize_if {AlterneraProxy.Checks.ApiKeyRole, roles: [:tenant_admin]}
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
      fields: entry.module |> ResourceInfo.public_attributes() |> Enum.map(&field/1),
      mcp_actions: entry.expose.mcp |> Enum.map(&to_string/1)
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
         opts = query_opts(args, sort),
         {:ok, %{records: records, count: count}} <- Records.list(entry, ctx, opts) do
      {:ok, %{records: Enum.map(records, &record(entry, &1)), count: count}}
    else
      {:error, error} -> failure("query", args, error)
    end
  end

  defp query_opts(args, sort) do
    [
      filter: stringify_keys(args[:filter] || %{}),
      limit: min(args[:limit] || 50, @max_limit),
      offset: args[:offset] || 0
    ] ++ if(sort == :default, do: [], else: [sort: sort])
  end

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

  # -- writes -----------------------------------------------------------------

  defp create_record(args, context) do
    with {:ok, ctx} <- ctx(context),
         {:ok, entry} <- exposed(args.resource, :create),
         {:ok, record} <- Records.create(entry, ctx, stringify_keys(args.fields)) do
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
         {:ok, updated} <- Records.update(entry, ctx, record, stringify_keys(args.fields)) do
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

  defp parse_sort(_entry, sort) when is_list(sort) do
    {:ok,
     Enum.map(sort, fn
       "-" <> field -> {field, :desc}
       field -> {String.trim_leading(field, "+"), :asc}
     end)}
  end

  defp stringify_keys(map) when is_map(map), do: Map.new(map, fn {k, v} -> {to_string(k), v} end)

  # The primary key and the public attributes, as JSON-safe values.
  defp record(entry, record) do
    pk = ResourceInfo.primary_key(entry.module)

    names =
      Enum.uniq(pk ++ Enum.map(ResourceInfo.public_attributes(entry.module), & &1.name))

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

  # Every error leaves as a string that starts with its code, logged first.
  defp failure(operation, args, error) do
    {level, message} = explain(error, args)
    log(level, "Resource tool #{operation} on #{inspect(args[:resource])}: #{message}", error)
    {:error, message}
  end

  defp log(:error, message, error), do: ErrorLog.log(message, error)
  defp log(:warning, message, _error), do: Logger.warning(message)

  defp explain(:no_tenant, _args),
    do: {:warning, "no_tenant: resources belong to a tenant; this call has none"}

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

  defp explain({:referenced, referenced}, _args) do
    {:warning,
     "restricted: still referenced by " <>
       Enum.map_join(referenced, "; ", fn %{name: name, label: label, keys: keys} ->
         "#{label} (#{name}): #{Enum.map_join(keys, ", ", &to_string/1)}"
       end)}
  end

  defp explain(%{class: :forbidden}, _args),
    do: {:warning, "forbidden: you may not do this to these records"}

  defp explain(error, _args) do
    errors = Records.field_errors(error)

    text =
      Enum.map_join(errors, "; ", fn
        %{field: nil, message: message} -> message
        %{field: field, message: message} -> "#{field}: #{message}"
      end)

    if match?(%{class: :invalid}, error),
      do: {:warning, "invalid: " <> text},
      else: {:error, "error: " <> text}
  end
end
