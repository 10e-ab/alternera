defmodule Alternera.Mcp.SavedSearchTools do
  @moduledoc """
  MCP tools for the Search page's saved searches: read the field vocabulary,
  list, read, create, update and delete a search, and run one over a time
  range.

  A saved search is a condition tree (`Alternera.Search.SavedSearch`'s
  `query_structure`) over one traffic type (`Alternera.Search.Types`).
  The tools take and return that tree as the page stores it; what a client
  may put in it is `describe_search_fields`, generated from the type's field
  catalogue.

  Persistence goes through `SavedSearch` with the caller as actor and
  authorization on, so the resource's own policies decide what is visible and
  who may change it (own and shared are readable, only the creator updates or
  deletes). The tool policy checks the key's role only, and admits log
  viewers: on the page any member saves searches.

  `create` and `update` validate the tree with the strict
  `Alternera.Search.QueryValidator`; the page's lax check would let a
  wrong operator through as a condition that matches everything. `run`
  executes the tree the way the page does (`QueryBuilder.gate_masked_search/2`
  with the caller's `MaskingAccess` scope, so a masked value cannot be
  matched) and returns the rows in the shape of the type's own search tool.
  """

  use Ash.Resource,
    domain: Alternera.Mcp,
    authorizers: [Ash.Policy.Authorizer],
    fragments: [Alternera.Mcp.ApiRoutes]

  alias Alternera.ErrorMessage
  alias Alternera.Licensing
  alias Alternera.Licensing.FeatureNotLicensed
  alias Alternera.MaskingAccess
  alias Alternera.Mcp.ErrorLog
  alias Alternera.Mcp.ObservabilityTools
  alias Alternera.Mcp.PipelinesTools
  alias Alternera.Mcp.ProxyTools
  alias Alternera.Mcp.QueryGuards
  alias Alternera.Search.QueryBuilder
  alias Alternera.Search.QueryEncoder
  alias Alternera.Search.QueryValidator
  alias Alternera.Search.SavedSearch
  alias Alternera.Search.Types
  require Ash.Query
  require Logger

  json_api do
    type "saved-search"

    routes do
      base "/tenants/:tenant_id"
      route :get, "/saved-searches/fields", :describe_search_fields
      route :get, "/saved-searches", :list_saved_searches
      route :post, "/saved-searches", :create_saved_search
      route :get, "/saved-searches/:id", :get_saved_search
      route :patch, "/saved-searches/:id", :update_saved_search
      route :delete, "/saved-searches/:id", :delete_saved_search
      route :get, "/saved-searches/:id/run", :run_saved_search
    end
  end

  actions do
    action :describe_search_fields, :map do
      description """
      The fields, operators and value shapes a saved search's condition tree may use, per
      search type. Without search_type: the search types. Call this before create_saved_search
      or update_saved_search.
      """

      argument :search_type, :string do
        description "A search type, such as http or ssl_errors. Omit to list the types."
      end

      run fn input, _context -> describe_search_fields(input.arguments[:search_type]) end
    end

    action :list_saved_searches, :map do
      description """
      The saved searches of the current tenant that the caller may read (their own and the
      shared ones), newest update first. Metadata only; get_saved_search returns the query.
      """

      argument :search_type, :string do
        description "Only searches of this type (see describe_search_fields)"
      end

      run fn input, context -> list_saved_searches(input.arguments, context) end
    end

    action :get_saved_search, :map do
      description "One saved search with its query tree and a /search link that opens it."

      argument :id, :string do
        description "UUID of the saved search"
        allow_nil? false
      end

      run fn input, context -> get_saved_search(input.arguments[:id], context) end
    end

    action :create_saved_search, :map do
      description "Create a saved search from a validated condition tree."

      argument :name, :string do
        description "1-255 characters"
        allow_nil? false
      end

      argument :description, :string do
        description "Up to 1000 characters"
      end

      argument :search_type, :string do
        description "A search type, as describe_search_fields lists them"

        allow_nil? false
      end

      argument :query, :map do
        description "The condition tree: combinator, conditions, groups (see the tool description)"
        allow_nil? false
      end

      argument :shared, :boolean do
        description "Share with every member of the tenant (needs the multi_tenant feature). Default false."
        default false
      end

      run fn input, context -> create_saved_search(input.arguments, context) end
    end

    action :update_saved_search, :map do
      description "Change a saved search you created. Only the arguments you pass change."

      argument :id, :string do
        description "UUID of the saved search"
        allow_nil? false
      end

      argument :name, :string, description: "1-255 characters"
      argument :description, :string, description: "Up to 1000 characters; \"\" clears it"

      argument :search_type, :string,
        description: "A new search type; the query is checked against it"

      argument :query, :map, description: "The new condition tree, replacing the stored one"

      argument :shared, :boolean,
        description: "Share with the tenant (needs the multi_tenant feature)"

      run fn input, context -> update_saved_search(input.arguments, context) end
    end

    action :delete_saved_search, :map do
      description "Delete a saved search you created."

      argument :id, :string do
        description "UUID of the saved search"
        allow_nil? false
      end

      run fn input, context -> delete_saved_search(input.arguments[:id], context) end
    end

    action :run_saved_search, :map do
      description """
      Run a saved search and return the matching rows, in the shape of the search tool for its
      type. The time range is not part of a saved search: date_from (with optional date_to) or
      hours is REQUIRED.
      """

      argument :id, :string do
        description "UUID of the saved search"
        allow_nil? false
      end

      argument :date_from, :string, description: "From this date (ISO 8601)"
      argument :date_to, :string, description: "Until this date (ISO 8601)"
      argument :hours, :integer, description: "Convenience: the last N hours"

      argument :limit, :integer do
        description "Maximum number of rows"
        default 100
        constraints max: 1000, min: 1
      end

      run fn input, context -> run_saved_search(input.arguments, context) end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy always() do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}
    end
  end

  # -- describe_search_fields --

  defp describe_search_fields(search_type) when search_type in [nil, ""] do
    {:ok,
     %{
       search_types: Enum.map(Types.all(), &%{search_type: &1.id, label: &1.label}),
       tree: tree_shape()
     }}
  end

  defp describe_search_fields(search_type) do
    with {:ok, target} <- fetch_target(search_type) do
      catalogue = target.catalogue

      fields =
        catalogue.supported_fields()
        |> Enum.sort_by(fn {name, _config} -> name end)
        |> Enum.map(fn {name, config} -> describe_field(name, config) end)

      {:ok,
       %{
         search_type: target.id,
         label: target.label,
         default_field: catalogue.default_field(),
         fields: fields,
         tree: tree_shape()
       }}
    end
  end

  defp describe_field(name, config) do
    operators = Enum.map(config.operators, &Atom.to_string/1)
    generic = QueryValidator.value_shape(config.type, "contains")

    # Only the operators whose value differs from the generic shape are named.
    differing =
      operators
      |> Enum.map(&{&1, QueryValidator.value_shape(config.type, &1)})
      |> Enum.reject(fn {_operator, shape} -> shape == generic end)
      |> Map.new()

    %{
      name: name,
      label: config.label,
      type: Atom.to_string(config.type),
      operators: operators,
      value_shape: generic
    }
    |> put_unless_empty(:values, config[:values])
    |> put_unless_empty(:value_labels, config[:value_labels])
    |> put_unless_empty(:operator_value_shapes, differing)
  end

  defp put_unless_empty(map, _key, value) when value in [nil, [], %{}], do: map
  defp put_unless_empty(map, key, value), do: Map.put(map, key, value)

  defp tree_shape do
    %{
      shape:
        ~s[A group: {combinator: "and"|"or" (required), not: bool, enabled: bool, ] <>
          "conditions: [{field, operator, value, enabled}], groups: [group, ...]}. " <>
          "Groups nest to any depth; conditions in a group are joined by its combinator and " <>
          "its nested groups by the same one. not, enabled, enabled on conditions, " <>
          "conditions and groups may be left out.",
      example: %{
        "combinator" => "and",
        "conditions" => [
          %{"field" => "url", "operator" => "contains", "value" => "/api/"}
        ],
        "groups" => [
          %{
            "combinator" => "or",
            "conditions" => [
              %{"field" => "status_code", "operator" => "gte", "value" => 500},
              %{"field" => "method", "operator" => "eq", "value" => "DELETE"}
            ]
          }
        ]
      }
    }
  end

  # -- list / get --

  defp list_saved_searches(arguments, context) do
    with {:ok, actor, tenant_id} <- caller(context),
         {:ok, search_type} <- optional_search_type(arguments[:search_type]) do
      user_id = actor.id

      query =
        SavedSearch
        |> Ash.Query.for_read(:read, %{}, actor: actor, tenant: tenant_id)
        |> Ash.Query.filter(tenant_id == ^tenant_id and (user_id == ^user_id or shared == true))
        # The Resources page's saved searches (`resource:<name>`) search
        # resource records, not traffic: these tools leave them out.
        |> Ash.Query.filter(not string_starts_with(search_type, "resource:"))
        |> Ash.Query.sort(updated_at: :desc)
        |> then(fn query ->
          if search_type,
            do: Ash.Query.filter(query, search_type == ^search_type),
            else: query
        end)

      case Ash.read(query, actor: actor, tenant: tenant_id) do
        {:ok, searches} ->
          {:ok,
           %{
             saved_searches: Enum.map(searches, &summary(&1, actor)),
             count: length(searches)
           }}

        {:error, error} ->
          ErrorLog.log("list saved searches", error)
          {:error, "Failed to list saved searches: #{ErrorMessage.human(error)}"}
      end
    end
  rescue
    error ->
      Logger.error("Error in list_saved_searches: #{Exception.message(error)}")
      {:error, "Error: #{Exception.message(error)}"}
  end

  defp get_saved_search(id, context) do
    with {:ok, actor, tenant_id} <- caller(context),
         {:ok, saved} <- fetch_saved(id, actor, tenant_id) do
      {:ok, detail(saved, actor)}
    end
  rescue
    error ->
      Logger.error("Error in get_saved_search: #{Exception.message(error)}")
      {:error, "Error: #{Exception.message(error)}"}
  end

  # -- create / update / delete --

  defp create_saved_search(arguments, context) do
    shared = arguments[:shared] == true

    with {:ok, actor, tenant_id} <- caller(context),
         :ok <- check_sharing(shared),
         {:ok, target} <- fetch_target(arguments[:search_type]),
         {:ok, query} <- validate_query(arguments[:query], target) do
      # What AdvancedSearchTab's save_search writes.
      attrs = %{
        name: arguments[:name],
        description: arguments[:description],
        query_structure: query,
        search_mode: "advanced",
        search_type: target.id,
        simple_query: nil,
        tenant_id: tenant_id,
        user_id: actor.id,
        shared: shared
      }

      case SavedSearch.create(attrs, actor: actor, tenant: tenant_id) do
        {:ok, saved} ->
          {:ok, detail(saved, actor)}

        {:error, error} ->
          ErrorLog.log("create saved search", error)
          {:error, "Failed to create saved search: #{ErrorMessage.human(error)}"}
      end
    end
  rescue
    error ->
      Logger.error("Error in create_saved_search: #{Exception.message(error)}")
      {:error, "Error: #{Exception.message(error)}"}
  end

  defp update_saved_search(arguments, context) do
    with {:ok, actor, tenant_id} <- caller(context),
         {:ok, saved} <- fetch_saved(arguments[:id], actor, tenant_id),
         :ok <- check_sharing(arguments[:shared] == true),
         {:ok, attrs} <- update_attrs(arguments, saved) do
      case SavedSearch.update(saved, attrs, actor: actor, tenant: tenant_id) do
        {:ok, updated} ->
          {:ok, detail(updated, actor)}

        {:error, error} ->
          ErrorLog.log("update saved search #{saved.id}", error)
          {:error, change_error("update", error)}
      end
    end
  rescue
    error ->
      Logger.error("Error in update_saved_search: #{Exception.message(error)}")
      {:error, "Error: #{Exception.message(error)}"}
  end

  # Only the arguments that were passed. The query is checked again whenever
  # it or the type changes: a stored tree is only valid for the catalogue it
  # was written for.
  defp update_attrs(arguments, saved) do
    attrs =
      [:name, :description, :shared]
      |> Enum.filter(&(not is_nil(arguments[&1])))
      |> Map.new(&{&1, arguments[&1]})

    if is_nil(arguments[:query]) and is_nil(arguments[:search_type]) do
      nothing_to_update(attrs)
    else
      type = arguments[:search_type] || saved.search_type
      query = arguments[:query] || saved.query_structure

      with {:ok, target} <- fetch_target(type),
           {:ok, query} <- validate_query(query, target) do
        {:ok, Map.merge(attrs, %{search_type: target.id, query_structure: query})}
      end
    end
  end

  defp nothing_to_update(attrs) when map_size(attrs) == 0 do
    Logger.warning("update_saved_search called without anything to change")
    {:error, "Nothing to update: pass name, description, search_type, query or shared"}
  end

  defp nothing_to_update(attrs), do: {:ok, attrs}

  defp delete_saved_search(id, context) do
    with {:ok, actor, tenant_id} <- caller(context),
         {:ok, saved} <- fetch_saved(id, actor, tenant_id) do
      case SavedSearch.destroy(saved, actor: actor, tenant: tenant_id) do
        result when result == :ok or (is_tuple(result) and elem(result, 0) == :ok) ->
          {:ok, %{deleted: true, id: saved.id, name: saved.name}}

        {:error, error} ->
          ErrorLog.log("delete saved search #{saved.id}", error)
          {:error, change_error("delete", error)}
      end
    end
  rescue
    error ->
      Logger.error("Error in delete_saved_search: #{Exception.message(error)}")
      {:error, "Error: #{Exception.message(error)}"}
  end

  # -- run --

  defp run_saved_search(arguments, context) do
    with :ok <- check_time_bound(arguments),
         {:ok, actor, tenant_id} <- caller(context),
         {:ok, saved} <- fetch_saved(arguments[:id], actor, tenant_id),
         {:ok, target} <- fetch_target(saved.search_type),
         scope = MaskingAccess.scope(actor, tenant_id),
         {:ok, query} <- build_run_query(saved, target, arguments, tenant_id, scope) do
      case Ash.read(query, read_opts(target.id, actor, tenant_id)) do
        {:ok, rows} ->
          {:ok,
           rows
           |> format_rows(target.id, scope)
           |> Map.merge(%{
             count: length(rows),
             saved_search: %{id: saved.id, name: saved.name, search_type: saved.search_type}
           })}

        {:error, error} ->
          ErrorLog.log("run saved search #{saved.id}", error)
          {:error, "Failed to run saved search: #{ErrorMessage.human(error)}"}
      end
    end
  rescue
    error ->
      Logger.error("Error in run_saved_search: #{Exception.message(error)}")
      {:error, "Error: #{Exception.message(error)}"}
  end

  # The saved search's id is NOT a bound on the traffic table, so no id field
  # is passed to the guard.
  defp check_time_bound(arguments) do
    case QueryGuards.validate_bounded_query(arguments, []) do
      :ok ->
        :ok

      {:error, _message} ->
        Logger.warning("run_saved_search called without a time range")

        {:error,
         "A saved search has no time range, so the query needs one: date_from (with " <>
           "optional date_to) or hours. This prevents unbounded scans on traffic tables."}
    end
  end

  # The query the Search page builds (`build_search_query/2`): the masking
  # gate, the tree, the id bounds of the range. A tree that does not build is
  # an error, never an unfiltered read.
  defp build_run_query(saved, target, arguments, tenant_id, scope) do
    with :ok <- check_stored_format(saved) do
      {from_date, to_date} =
        QueryGuards.resolve_date_range(arguments, &parse_date/1, tenant_id: tenant_id)

      {from_date, to_date} =
        QueryGuards.apply_scan_cap(
          from_date,
          to_date,
          tenant_id,
          target.table,
          count_conditions(saved.query_structure)
        )

      base = QueryBuilder.gate_masked_search(target.resource, scope)

      case QueryBuilder.build_query(base, saved.query_structure, target.catalogue) do
        {:ok, query} ->
          {:ok,
           query
           |> Ash.Query.filter(tenant_id == ^tenant_id)
           |> QueryBuilder.apply_date_range_filter(from_date, to_date)
           |> Ash.Query.sort(id: :desc)
           |> Ash.Query.limit(arguments[:limit] || 100)}

        {:error, error} ->
          Logger.error("Saved search #{saved.id} does not build: #{inspect(error)}")
          {:error, "The saved search's query could not be built: #{error}"}
      end
    end
  end

  # A tree stored with the abbreviated keys of the URL form would build as
  # an empty tree, and an empty tree matches everything.
  defp check_stored_format(%{query_structure: structure} = saved) when is_map(structure) do
    if Enum.any?(["comb", "cond", "g"], &Map.has_key?(structure, &1)) do
      Logger.error("Saved search #{saved.id} holds abbreviated query keys; refusing to run it")

      {:error,
       "The saved search's query is stored in an unrecognised format; " <>
         "recreate it with update_saved_search"}
    else
      :ok
    end
  end

  defp check_stored_format(saved) do
    Logger.error("Saved search #{saved.id} holds no query map; refusing to run it")
    {:error, "The saved search has no readable query"}
  end

  # Enabled conditions anywhere in the tree: what arms the scan cap.
  defp count_conditions(%{} = group) do
    if Map.get(group, "enabled", true) == false do
      0
    else
      conditions = list_of_maps(group["conditions"])
      groups = list_of_maps(group["groups"])

      Enum.count(conditions, &(Map.get(&1, "enabled", true) != false)) +
        (groups |> Enum.map(&count_conditions/1) |> Enum.sum())
    end
  end

  defp count_conditions(_other), do: 0

  defp list_of_maps(list) when is_list(list), do: Enum.filter(list, &is_map/1)
  defp list_of_maps(_other), do: []

  # Every condition, enabled or not: the size of the tree as stored.
  defp total_conditions(%{} = group) do
    length(list_of_maps(group["conditions"])) +
      (group["groups"] |> list_of_maps() |> Enum.map(&total_conditions/1) |> Enum.sum())
  end

  defp total_conditions(_other), do: 0

  # The existing search tool's read options for the type. The non-HTTP types
  # read with authorize?: false, as their tools do; the explicit tenant_id
  # filter in build_run_query/5 is what scopes those reads to the tenant.
  defp read_opts("http", actor, tenant_id), do: [actor: actor, tenant: tenant_id]

  defp read_opts(_type, actor, tenant_id),
    do: [actor: actor, tenant: tenant_id, authorize?: false]

  # The shapes the type's own search tool returns.
  defp format_rows(rows, "http", scope), do: %{logs: ProxyTools.format_results(rows, scope)}

  defp format_rows(rows, "websocket_sessions", scope),
    do: %{sessions: Enum.map(rows, &ObservabilityTools.format_ws_session(&1, scope))}

  defp format_rows(rows, "websocket_messages", scope),
    do: %{messages: Enum.map(rows, &ObservabilityTools.format_ws_message(&1, scope))}

  defp format_rows(rows, "inbound_connections", _scope),
    do: %{connections: Enum.map(rows, &ObservabilityTools.format_inbound_connection/1)}

  defp format_rows(rows, "outbound_connections", _scope),
    do: %{connections: Enum.map(rows, &ObservabilityTools.format_outbound_connection/1)}

  defp format_rows(rows, "ssl_errors", _scope),
    do: %{certificate_errors: Enum.map(rows, &ObservabilityTools.format_certificate_error/1)}

  defp format_rows(rows, "pipeline_executions", scope),
    do: %{executions: Enum.map(rows, &PipelinesTools.format_execution(&1, scope))}

  # -- shared --

  # The user and tenant a saved search belongs to.
  defp caller(context) do
    case {Map.get(context, :actor), context.tenant} do
      {%{id: id} = actor, tenant_id} when is_binary(id) and is_binary(tenant_id) ->
        {:ok, actor, tenant_id}

      _ ->
        Logger.warning("Saved-search tool called without a user or a tenant")
        {:error, "Saved searches belong to a user in a tenant; this call has neither"}
    end
  end

  defp fetch_target(search_type) do
    case Types.fetch(search_type) do
      {:ok, target} ->
        {:ok, target}

      :error ->
        Logger.warning("Unknown search_type #{inspect(search_type)} in a saved-search tool")

        {:error,
         "Unknown search_type #{inspect(search_type)}; use one of " <>
           Enum.map_join(Types.all(), ", ", & &1.id)}
    end
  end

  defp optional_search_type(search_type) when search_type in [nil, ""], do: {:ok, nil}

  defp optional_search_type(search_type) do
    with {:ok, target} <- fetch_target(search_type), do: {:ok, target.id}
  end

  defp fetch_saved(id, actor, tenant_id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} ->
        case Ash.get(SavedSearch, uuid, actor: actor, tenant: tenant_id, not_found_error?: false) do
          {:ok, nil} ->
            Logger.warning("Saved search #{uuid} not found for #{actor.id}")
            {:error, "Saved search not found"}

          {:ok, %SavedSearch{search_type: "resource:" <> _}} ->
            Logger.warning("Saved search #{uuid} is a Resources page search, not a traffic one")
            {:error, "Saved search not found: it searches resource records, not traffic"}

          {:ok, saved} ->
            {:ok, saved}

          {:error, error} ->
            ErrorLog.log("read saved search #{uuid}", error)
            {:error, "Failed to read saved search: #{ErrorMessage.human(error)}"}
        end

      :error ->
        Logger.warning("Saved search id #{inspect(id)} is not a UUID")
        {:error, "Saved search not found: #{inspect(id)} is not a valid id"}
    end
  end

  defp validate_query(query, target) do
    case QueryValidator.validate(query, target.catalogue) do
      {:ok, normalised} ->
        {:ok, normalised}

      {:error, errors} ->
        Logger.warning("Saved-search query refused for #{target.id}: #{inspect(errors)}")

        {:error,
         "The query is not valid for #{target.id}:\n" <> Enum.map_join(errors, "\n", &"- #{&1}")}
    end
  end

  # The page drops `shared` without the licence; a tool says so.
  defp check_sharing(false), do: :ok

  defp check_sharing(true) do
    if Licensing.feature_enabled?(:multi_tenant) do
      :ok
    else
      Logger.warning("Saved search shared: true refused, multi_tenant is not enabled")

      {:error,
       FeatureNotLicensed.exception(
         feature: :multi_tenant,
         sentence: "Sharing needs the multi_tenant feature, which is not enabled"
       )}
    end
  end

  # A denial on update/delete means the search is somebody else's shared one
  # (a private one of theirs is not readable, so it never gets this far).
  defp change_error(verb, %Ash.Error.Forbidden{}),
    do: "Cannot #{verb} this saved search: only its creator can change it"

  defp change_error(verb, error),
    do: "Failed to #{verb} saved search: #{ErrorMessage.human(error)}"

  defp summary(saved, actor) do
    %{
      id: saved.id,
      name: saved.name,
      description: saved.description,
      search_type: saved.search_type,
      shared: saved.shared,
      owned_by_me: saved.user_id == actor.id,
      condition_count: total_conditions(saved.query_structure),
      updated_at: saved.updated_at
    }
  end

  # The summary, the tree, and the link that opens it on the Search page
  # (`build_search_url/2`: `search_tab`, `search_type` unless it is the
  # default, `advanced_query`).
  defp detail(saved, actor) do
    summary(saved, actor)
    |> Map.merge(%{
      query: saved.query_structure,
      search_url: search_url(saved)
    })
  end

  defp search_url(saved) do
    params =
      [{"search_tab", "advanced"}] ++
        if(saved.search_type == Types.default().id,
          do: [],
          else: [{"search_type", saved.search_type}]
        ) ++ [{"advanced_query", QueryEncoder.encode(saved.query_structure)}]

    "/search?" <> URI.encode_query(params)
  end

  defp parse_date(nil), do: nil
  defp parse_date(""), do: nil

  defp parse_date(str) do
    case QueryBuilder.parse_datetime(str) do
      {:ok, dt} -> dt
      _ -> nil
    end
  end
end
