defmodule Alternera.Mcp.ResourceSearchTools do
  @moduledoc """
  MCP tools for the Resources page's searches over a hosted resource's
  records: the fields a search may name (`describe_resource_search_fields`),
  and the page's saved searches (list, get, create, update, delete, run).

  A resource search is the page's own (`Alternera.Resources.Query`): an
  advanced query tree of groups (`combinator` and/or, `not`, `enabled`,
  `conditions`, nested `groups`), or a simple text looked for in the
  `search_in` fields. `query_resource_records` (`Mcp.ResourceTools`) runs
  either without saving it.

  A saved one is an `Alternera.Search.SavedSearch` under the resource's
  search type, `"resource:<package>.<resource>"` (`Query.search_type/1`),
  written exactly as the page writes it
  (`AlterneraWeb.ResourcesLive.Search.attributes/3`): `search_mode`,
  `simple_query`, and `query_structure` with `query`, `search_in`, `sort`,
  `view` and `group_by`. So a search saved here opens and runs on the
  Resources page, and one saved there runs here. The traffic saved-search
  tools (`Mcp.SavedSearchTools`) leave these out, and these leave the
  traffic ones out.

  Persistence goes through `SavedSearch` with the caller as actor, so its
  policies decide what is visible and who may change it (own and shared
  are readable, only the creator updates or deletes); sharing needs the
  `multi_tenant` feature, as on the page. Describe, get, create, update and
  run need the resource hosted and exposing `read` over MCP; list and
  delete do not, so a search of a package since removed is still listed
  and can be deleted. The errors are strings that start with a code, as
  the resource tools' are.
  """

  use Ash.Resource,
    domain: Alternera.Mcp,
    authorizers: [Ash.Policy.Authorizer],
    fragments: [Alternera.Mcp.ApiRoutes]

  alias Alternera.ErrorMessage
  alias Alternera.Licensing
  alias Alternera.Licensing.FeatureNotLicensed
  alias Alternera.Mcp.ErrorLog
  alias Alternera.Mcp.ResourceTools
  alias Alternera.Resources.Query
  alias Alternera.Resources.Registry
  alias Alternera.Search.QueryEncoder
  alias Alternera.Search.QueryHelper
  alias Alternera.Search.SavedSearch
  alias Ash.Resource.Info, as: ResourceInfo

  require Ash.Query
  require Logger

  @max_limit 200

  @tools [
    :describe_resource_search_fields,
    :list_resource_saved_searches,
    :get_resource_saved_search,
    :create_resource_saved_search,
    :update_resource_saved_search,
    :delete_resource_saved_search,
    :run_resource_saved_search
  ]

  @doc "The names of the seven tools."
  @spec tools() :: [atom()]
  def tools, do: @tools

  json_api do
    type "resource-saved-search"

    routes do
      base "/tenants/:tenant_id"
      route :get, "/resource-searches/fields", :describe_resource_search_fields
      route :get, "/resource-searches", :list_resource_saved_searches
      route :post, "/resource-searches", :create_resource_saved_search
      route :get, "/resource-searches/:id", :get_resource_saved_search
      route :patch, "/resource-searches/:id", :update_resource_saved_search
      route :delete, "/resource-searches/:id", :delete_resource_saved_search
      route :get, "/resource-searches/:id/run", :run_resource_saved_search
    end
  end

  actions do
    action :describe_resource_search_fields, :map do
      description """
      The fields a search of one resource may name, as the Resources page's search offers them:
      each with `name`, `label`, `type`, `operators`, `value` (what the value is: text, a
      number, a date, one of `values`, or a referenced record's lookup key) and, for a choice,
      `values`. Also `default_search_in` (the fields a simple search looks in by default) and
      `tree`, the shape of an advanced query with an example. Call it before
      query_resource_records with `query` or create_resource_saved_search.
      """

      argument :resource, :string do
        allow_nil? false
        description ~s|The resource name, "<package>.<resource>" (see list_resources)|
      end

      run fn input, context -> describe_fields(input.arguments, context) end
    end

    action :list_resource_saved_searches, :map do
      description """
      The Resources page's saved searches you may read (your own and the shared ones), newest
      update first, of one resource or of all. Each has `id`, `name`, `description`,
      `resource`, `mode` (simple or advanced), `shared`, `owned_by_me`, `condition_count` and
      `updated_at`; get_resource_saved_search returns the search itself.
      """

      argument :resource, :string do
        description ~s|Only this resource's searches, "<package>.<resource>"|
      end

      run fn input, context -> list_searches(input.arguments, context) end
    end

    action :get_resource_saved_search, :map do
      description """
      One saved resource search: its `mode`, `query` (advanced) or `search` and `search_in`
      (simple), `sort`, and `url`, the Resources page link that opens it.
      """

      argument :id, :string do
        allow_nil? false
        description "UUID of the saved search"
      end

      run fn input, context -> get_search(input.arguments, context) end
    end

    action :create_resource_saved_search, :map do
      description """
      Save a search of a resource so it shows on the Resources page's saved searches. Give an
      advanced `query` (the tree describe_resource_search_fields describes) or a simple
      `search` text with optional `search_in`; the search is checked against the resource's
      fields first and `invalid` names each condition it cannot use. `sort` is a field,
      "-field" for descending. `shared` shares it with the tenant (needs the multi_tenant
      feature). Returns the search with its `url`.
      """

      argument :resource, :string do
        allow_nil? false
        description ~s|The resource name, "<package>.<resource>"|
      end

      argument :name, :string do
        allow_nil? false
        description "1-255 characters"
      end

      argument :description, :string, description: "Up to 1000 characters"

      argument :query, :map do
        description "The advanced query tree: combinator, conditions, groups"
      end

      argument :search, :string, description: "A simple search's text"

      argument :search_in, {:array, :string} do
        description "The fields a simple search looks in (default: describe_resource_search_fields)"
      end

      argument :sort, :string, description: ~s|A field, "-field" for descending|

      argument :shared, :boolean do
        description "Share with every member of the tenant (needs multi_tenant). Default false."
        default false
      end

      run fn input, context -> create_search(input.arguments, context) end
    end

    action :update_resource_saved_search, :map do
      description """
      Change a saved resource search you created; only the arguments you pass change. A `query`
      makes it an advanced search and a `search` a simple one, replacing what it held; `sort`
      "" removes the sort.
      """

      argument :id, :string do
        allow_nil? false
        description "UUID of the saved search"
      end

      argument :name, :string, description: "1-255 characters"

      argument :description, :string do
        description ~s|Up to 1000 characters; "" clears it|
        constraints allow_empty?: true
      end

      argument :query, :map, description: "A new advanced query tree"
      argument :search, :string, description: "A new simple search text"

      argument :search_in, {:array, :string}, description: "The fields a simple search looks in"

      argument :sort, :string do
        description ~s|A field, "-field" for descending, "" for none|
        constraints allow_empty?: true
      end

      argument :shared, :boolean,
        description: "Share with the tenant (needs the multi_tenant feature)"

      run fn input, context -> update_search(input.arguments, context) end
    end

    action :delete_resource_saved_search, :map do
      description "Delete a saved resource search you created."

      argument :id, :string do
        allow_nil? false
        description "UUID of the saved search"
      end

      run fn input, context -> delete_search(input.arguments, context) end
    end

    action :run_resource_saved_search, :map do
      description """
      Run a saved resource search: the matching `records` (as query_resource_records returns
      them) and the `count` that match, in the search's sort. `limit` is 1 to 200 (default
      50), `offset` skips records. Reads only.
      """

      argument :id, :string do
        allow_nil? false
        description "UUID of the saved search"
      end

      argument :limit, :integer do
        description "Records per page, 1 to 200 (default 50)"
        constraints min: 1
      end

      argument :offset, :integer do
        description "Records to skip (default 0)"
        constraints min: 0
      end

      run fn input, context -> run_search(input.arguments, context) end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # As on the page, any member reads, runs and saves searches. They read
    # resource records, so they need the :resources feature; a delete does
    # not, so a tenant whose licence lapsed can still remove its searches.
    policy action([
             :describe_resource_search_fields,
             :list_resource_saved_searches,
             :get_resource_saved_search,
             :create_resource_saved_search,
             :update_resource_saved_search,
             :run_resource_saved_search
           ]) do
      forbid_unless {Alternera.Policies.FeatureEnabled, feature: :resources}

      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}
    end

    policy action(:delete_resource_saved_search) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}
    end
  end

  # -- describe ---------------------------------------------------------------

  defp describe_fields(args, _context) do
    case ResourceTools.readable(args.resource) do
      {:ok, entry} ->
        configs = Query.fields(entry)

        fields =
          entry.module
          |> ResourceInfo.public_attributes()
          |> Enum.map(&describe_field(entry, &1, configs[to_string(&1.name)]))
          |> Enum.sort_by(& &1.name)

        {:ok,
         %{
           resource: entry.name,
           default_field: Query.default_field(entry),
           default_search_in: Query.default_search_in(entry),
           fields: fields,
           tree: tree_shape(entry)
         }}

      {:error, error} ->
        ResourceTools.failure("describe search fields", args, error)
    end
  end

  defp describe_field(entry, attr, config) do
    base = %{
      name: to_string(attr.name),
      label: config.label,
      type: to_string(config.type),
      operators: config.operators,
      value: value_shape(Query.kind(entry, attr), attr)
    }

    case config do
      %{values: values} -> Map.put(base, :values, values)
      _ -> base
    end
  end

  defp value_shape(:text, _attr), do: "text; contains, starts_with and ends_with ignore case"

  defp value_shape(:ordered, %{type: type}) do
    case type do
      Ash.Type.Integer -> "a whole number"
      Ash.Type.Decimal -> "a number, as a string"
      Ash.Type.Float -> "a number"
      Ash.Type.Date -> "a date, YYYY-MM-DD"
      Ash.Type.Time -> "a time, HH:MM:SS"
      _ -> "a date and time, ISO 8601"
    end
  end

  defp value_shape({:choice, _values, _labels}, _attr),
    do: "one of values; for in and not_in a list of them, or comma-separated"

  defp value_shape({:reference, target}, _attr),
    do: "the lookup key of a #{target.name} record (#{target.lookup_key || "its id"})"

  defp value_shape(:other, _attr), do: "a value of the field's type"

  defp tree_shape(entry) do
    field = Query.default_field(entry)

    %{
      shape:
        ~s[A group: {combinator: "and"|"or", not: bool, enabled: bool, ] <>
          "conditions: [{field, operator, value, enabled}], groups: [group, ...]}. " <>
          "Groups nest to any depth; a group's conditions and nested groups are joined by its " <>
          "combinator, and not turns the group round: to negate one condition, put it in a " <>
          "group of its own with not: true. A condition with an empty value, or " <>
          "enabled: false, is skipped, as on the page. A value with a list (in, not_in) is " <>
          "a list of values, none of them containing a comma.",
      example: %{
        "combinator" => "or",
        "conditions" => [%{"field" => field, "operator" => "eq", "value" => "..."}],
        "groups" => [
          %{
            "combinator" => "and",
            "not" => true,
            "conditions" => [%{"field" => field, "operator" => "contains", "value" => "..."}]
          }
        ]
      }
    }
  end

  # -- list / get -------------------------------------------------------------

  defp list_searches(args, context) do
    with {:ok, actor, tenant_id} <- caller(context),
         {:ok, type} <- optional_type(args[:resource]) do
      user_id = actor.id

      SavedSearch
      |> Ash.Query.filter(tenant_id == ^tenant_id and (user_id == ^user_id or shared == true))
      |> then(fn query ->
        if type,
          do: Ash.Query.filter(query, search_type == ^type),
          else: Ash.Query.filter(query, string_starts_with(search_type, "resource:"))
      end)
      |> Ash.Query.sort(updated_at: :desc)
      |> Ash.read(actor: actor, tenant: tenant_id)
      |> case do
        {:ok, searches} ->
          {:ok,
           %{
             saved_searches: Enum.map(searches, &summary(&1, actor)),
             count: length(searches)
           }}

        {:error, error} ->
          ErrorLog.log("list resource saved searches", error)
          {:error, "error: could not list the saved searches: #{ErrorMessage.human(error)}"}
      end
    end
  rescue
    error -> rescued("list_resource_saved_searches", error)
  end

  defp optional_type(name) when name in [nil, ""], do: {:ok, nil}

  defp optional_type(name) do
    case Registry.get(name) do
      nil -> ResourceTools.failure("list saved searches", %{resource: name}, unknown(name))
      entry -> {:ok, Query.search_type(entry)}
    end
  end

  defp unknown(name), do: {:unknown_resource, name}

  defp get_search(args, context) do
    with {:ok, actor, tenant_id} <- caller(context),
         {:ok, saved, name} <- fetch_saved(args.id, actor, tenant_id),
         {:ok, entry} <- readable(name) do
      {:ok, detail(entry, saved, actor)}
    end
  rescue
    error -> rescued("get_resource_saved_search", error)
  end

  # -- create / update / delete -----------------------------------------------

  defp create_search(args, context) do
    shared = args[:shared] == true

    with {:ok, actor, tenant_id} <- caller(context),
         :ok <- check_sharing(shared),
         {:ok, entry} <- readable(args.resource),
         ctx = %{tenant_id: tenant_id, actor: actor},
         {:ok, search} <- search_attrs(entry, ctx, args, nil) do
      attrs =
        Map.merge(search, %{
          name: args.name,
          description: args[:description],
          shared: shared,
          search_type: Query.search_type(entry),
          tenant_id: tenant_id,
          user_id: actor.id,
          table_layout_id: nil
        })

      case SavedSearch.create(attrs, actor: actor, tenant: tenant_id) do
        {:ok, saved} ->
          {:ok, detail(entry, saved, actor)}

        {:error, error} ->
          ErrorLog.log("create resource saved search of #{entry.name}", error)
          {:error, "invalid: could not save the search: #{ErrorMessage.human(error)}"}
      end
    end
  rescue
    error -> rescued("create_resource_saved_search", error)
  end

  defp update_search(args, context) do
    with {:ok, actor, tenant_id} <- caller(context),
         {:ok, saved, name} <- fetch_saved(args.id, actor, tenant_id),
         {:ok, entry} <- readable(name),
         :ok <- check_sharing(args[:shared] == true),
         ctx = %{tenant_id: tenant_id, actor: actor},
         {:ok, attrs} <- update_attrs(entry, ctx, args, saved) do
      case SavedSearch.update(saved, attrs, actor: actor, tenant: tenant_id) do
        {:ok, updated} ->
          {:ok, detail(entry, updated, actor)}

        {:error, error} ->
          ErrorLog.log("update resource saved search #{saved.id}", error)
          {:error, change_error("update", error)}
      end
    end
  rescue
    error -> rescued("update_resource_saved_search", error)
  end

  # Only what was passed: the name, description and sharing as given, and
  # the search when any part of it was.
  defp update_attrs(entry, ctx, args, saved) do
    attrs =
      [:name, :description, :shared]
      |> Enum.filter(&(not is_nil(args[&1])))
      |> Map.new(&{&1, args[&1]})

    if Enum.all?([:query, :search, :search_in, :sort], &is_nil(args[&1])) do
      nothing_to_update(attrs)
    else
      with {:ok, search} <- search_attrs(entry, ctx, args, saved) do
        {:ok, Map.merge(attrs, search)}
      end
    end
  end

  defp nothing_to_update(attrs) when map_size(attrs) == 0 do
    Logger.warning("update_resource_saved_search called without anything to change")

    {:error,
     "invalid: nothing to update; pass name, description, query, search, search_in, sort or shared"}
  end

  defp nothing_to_update(attrs), do: {:ok, attrs}

  defp delete_search(args, context) do
    with {:ok, actor, tenant_id} <- caller(context),
         {:ok, saved, _name} <- fetch_saved(args.id, actor, tenant_id) do
      case SavedSearch.destroy(saved, actor: actor, tenant: tenant_id) do
        result when result == :ok or (is_tuple(result) and elem(result, 0) == :ok) ->
          {:ok, %{deleted: true, id: saved.id, name: saved.name}}

        {:error, error} ->
          ErrorLog.log("delete resource saved search #{saved.id}", error)
          {:error, change_error("delete", error)}
      end
    end
  rescue
    error -> rescued("delete_resource_saved_search", error)
  end

  # -- the search a saved one keeps ---------------------------------------------

  # `search_mode`, `simple_query` and `query_structure` as the page writes
  # them (`ResourcesLive.Search.attributes/3`), from the arguments over what
  # `saved` holds (nil when creating). The search is compiled first, so a
  # condition the resource cannot use is refused rather than stored.
  defp search_attrs(entry, ctx, args, saved) do
    structure = (saved && saved.query_structure) || %{}
    query = args[:query]
    {mode, tree, text} = search_mode(query, blank_to_nil(args[:search]), saved)

    with :ok <- check_mode(mode),
         {:ok, tree} <- normalised(entry, is_map(query) and mode == "advanced", tree),
         {:ok, search_in} <- search_in(entry, args[:search_in], structure["search_in"]),
         {:ok, sort} <- sort(entry, args[:sort], structure["sort"]),
         :ok <- check_search(entry, ctx, mode, tree, text, search_in) do
      {:ok,
       %{
         search_mode: mode,
         simple_query: if(mode == "simple", do: text),
         query_structure: %{
           "query" => if(mode == "advanced", do: tree),
           "search_in" => search_in,
           "sort" => sort,
           "view" => structure["view"] || "table",
           "group_by" => Map.get(structure, "group_by", Query.default_group_by(entry))
         }
       }}
    end
  end

  # `{mode, tree, text}` from the arguments, else what `saved` holds.
  defp search_mode(query, search, _saved) when is_map(query) and is_binary(search),
    do: {:both, nil, nil}

  defp search_mode(query, _search, _saved) when is_map(query), do: {"advanced", query, nil}
  defp search_mode(_query, search, _saved) when is_binary(search), do: {"simple", nil, search}
  defp search_mode(_query, _search, nil), do: {:neither, nil, nil}

  defp search_mode(_query, _search, saved),
    do: {saved.search_mode, (saved.query_structure || %{})["query"], saved.simple_query}

  # A blank search is no search: on its own it would match every record.
  defp blank_to_nil(text) when is_binary(text) do
    case String.trim(text) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(_text), do: nil

  defp check_mode(:both) do
    Logger.warning("Resource saved search: both a query and a search given")
    {:error, "invalid: give an advanced `query` or a simple `search`, not both"}
  end

  defp check_mode(:neither) do
    Logger.warning("Resource saved search: neither a query nor a search given")
    {:error, "invalid: give an advanced `query` or a simple `search`"}
  end

  defp check_mode(_mode), do: :ok

  defp search_in(entry, nil, nil), do: {:ok, Query.default_search_in(entry)}
  defp search_in(_entry, nil, stored), do: {:ok, stored}

  defp search_in(entry, fields, _stored) do
    case ResourceTools.search_in_fields(entry, fields) do
      {:ok, fields} -> {:ok, fields}
      {:error, error} -> ResourceTools.failure("save search", %{resource: entry.name}, error)
    end
  end

  defp sort(_entry, nil, stored), do: {:ok, stored}
  defp sort(_entry, "", _stored), do: {:ok, nil}

  # The names the query tool sorts by (`ResourceTools.sort_field/2`),
  # stored as the Resources page's column: a reference's outside name
  # becomes the attribute that holds it.
  defp sort(entry, text, _stored) do
    {name, dir} = ResourceTools.sort_direction(text)

    case ResourceTools.sort_field(entry, name) do
      {:ok, field} ->
        {:ok, [field, Atom.to_string(dir)]}

      :error ->
        Logger.warning("Resource saved search: unknown sort field #{inspect(name)}")
        {:error, "invalid: sort names #{inspect(name)}, not a field of #{entry.name}"}
    end
  end

  defp check_search(entry, ctx, "advanced", tree, _text, _search_in) do
    case ResourceTools.compile_query(entry, ctx, tree) do
      {:ok, _where} -> :ok
      {:error, error} -> ResourceTools.failure("save search", %{resource: entry.name}, error)
    end
  end

  defp check_search(_entry, _ctx, _mode, _tree, _text, _search_in), do: :ok

  # A tree from the arguments in the page's shape, or the stored one as it
  # is: the page wrote it, or this module did.
  defp normalised(entry, true = _given, tree) do
    case normalise_group(stringify(tree)) do
      {group, []} ->
        {:ok, group}

      {_group, errors} ->
        ResourceTools.failure(
          "save search",
          %{resource: entry.name},
          {:query_invalid, Enum.reverse(errors)}
        )
    end
  end

  defp normalised(_entry, false, tree), do: {:ok, tree}

  # The tree as the page's query builder keeps it (`QueryHelper`): every
  # group with its combinator, flags and lists, every condition with an
  # operator, an id and its value as the builder's text (a list
  # comma-separated, as the builder joins a multiple choice). The builder
  # turns only groups round, so a condition with `not` becomes a group of
  # its own with `not` (the same filter, and what the page can show).
  # Returns the group and the messages of the values it cannot keep.
  defp normalise_group(group) do
    {conditions, negated, errors} =
      group["conditions"]
      |> maps()
      |> Enum.reduce({[], [], []}, fn condition, {conditions, negated, errors} ->
        case {normalise_condition(condition), condition["not"] == true} do
          {{:ok, normal}, true} ->
            {conditions, [negated_group(normal) | negated], errors}

          {{:ok, normal}, false} ->
            {[normal | conditions], negated, errors}

          {{:error, message}, _negated?} ->
            {conditions, negated, [message | errors]}
        end
      end)

    {groups, errors} =
      group["groups"]
      |> maps()
      |> Enum.reduce({[], errors}, fn nested, {groups, errors} ->
        {normal, nested_errors} = normalise_group(nested)
        {[normal | groups], nested_errors ++ errors}
      end)

    {%{
       "combinator" => if(group["combinator"] == "or", do: "or", else: "and"),
       "not" => group["not"] == true,
       "enabled" => group["enabled"] != false,
       "conditions" => Enum.reverse(conditions),
       "groups" => Enum.reverse(groups) ++ Enum.reverse(negated)
     }, errors}
  end

  defp negated_group(condition) do
    %{
      "combinator" => "and",
      "not" => true,
      "enabled" => true,
      "conditions" => [condition],
      "groups" => []
    }
  end

  defp normalise_condition(condition) do
    case value_text(condition["value"]) do
      {:ok, value} ->
        {:ok,
         %{
           "field" => condition["field"],
           # What `Query.compile/3` reads a missing operator as.
           "operator" => condition["operator"] || "contains",
           "value" => value,
           "enabled" => condition["enabled"] != false,
           "id" => condition["id"] || QueryHelper.generate_condition_id()
         }}

      {:error, problem} ->
        Logger.warning(
          "Resource saved search: condition on #{inspect(condition["field"])} #{problem}"
        )

        {:error, "#{inspect(condition["field"])}: #{problem}"}
    end
  end

  defp value_text(nil), do: {:ok, ""}
  defp value_text(value) when is_binary(value), do: {:ok, value}

  defp value_text(value) when is_number(value) or is_boolean(value),
    do: {:ok, to_string(value)}

  # A list is kept comma-separated, as the builder keeps a multiple choice,
  # and `Query` splits it at the commas again: an item may hold none.
  defp value_text(values) when is_list(values) do
    Enum.reduce_while(values, {:ok, []}, fn value, {:ok, acc} ->
      case value_text(value) do
        {:ok, text} when not is_list(value) and not is_map(value) ->
          if String.contains?(text, ",") do
            {:halt, {:error, "the list item #{inspect(text)} holds a comma, which splits it"}}
          else
            {:cont, {:ok, [text | acc]}}
          end

        _nested ->
          {:halt, {:error, "a list holds only text, numbers or booleans"}}
      end
    end)
    |> case do
      {:ok, texts} -> {:ok, texts |> Enum.reverse() |> Enum.join(",")}
      error -> error
    end
  end

  defp value_text(_value), do: {:error, "the value is not text, a number, a boolean or a list"}

  defp stringify(%{} = map) when not is_struct(map),
    do: Map.new(map, fn {k, v} -> {to_string(k), stringify(v)} end)

  defp stringify(list) when is_list(list), do: Enum.map(list, &stringify/1)
  defp stringify(value), do: value

  defp maps(list) when is_list(list), do: Enum.filter(list, &is_map/1)
  defp maps(_other), do: []

  # -- run ----------------------------------------------------------------------

  defp run_search(args, context) do
    with {:ok, actor, tenant_id} <- caller(context),
         {:ok, saved, name} <- fetch_saved(args.id, actor, tenant_id),
         {:ok, entry} <- readable(name) do
      run_saved(entry, %{tenant_id: tenant_id, actor: actor}, saved, args)
    end
  rescue
    error -> rescued("run_resource_saved_search", error)
  end

  defp run_saved(entry, ctx, saved, args) do
    opts = [limit: min(args[:limit] || 50, @max_limit), offset: args[:offset] || 0]

    with {:ok, where} <- saved_where(entry, ctx, saved),
         {:ok, page} <-
           ResourceTools.page(entry, ctx, [where: where] ++ opts ++ saved_sort(saved)) do
      {:ok, Map.put(page, :saved_search, %{id: saved.id, name: saved.name, resource: entry.name})}
    else
      {:error, error} ->
        ResourceTools.failure("run saved search #{saved.id}", %{resource: entry.name}, error)
    end
  end

  # The filter the Resources page runs for `saved` (`Grid.search_opts/3`).
  defp saved_where(entry, ctx, %{search_mode: "advanced"} = saved) do
    ResourceTools.compile_query(entry, ctx, (saved.query_structure || %{})["query"] || %{})
  end

  defp saved_where(entry, ctx, saved) do
    structure = saved.query_structure || %{}

    Query.simple(
      entry,
      ctx,
      saved.simple_query,
      structure["search_in"] || Query.default_search_in(entry)
    )
  end

  defp saved_sort(%{query_structure: %{"sort" => [field, dir]}}) when dir in ~w(asc desc),
    do: [sort: [{field, String.to_existing_atom(dir)}]]

  defp saved_sort(_saved), do: []

  # -- shared -------------------------------------------------------------------

  defp caller(context) do
    case {Map.get(context, :actor), Map.get(context, :tenant)} do
      {%{id: id} = actor, tenant_id} when is_binary(id) and is_binary(tenant_id) ->
        {:ok, actor, tenant_id}

      _ ->
        Logger.warning("Resource saved-search tool called without a user or a tenant")
        {:error, "no_tenant: saved searches belong to a user in a tenant; this call has neither"}
    end
  end

  defp readable(name) do
    case ResourceTools.readable(name) do
      {:ok, entry} -> {:ok, entry}
      {:error, error} -> ResourceTools.failure("saved search", %{resource: name}, error)
    end
  end

  # A saved search of the Resources page, with the name of its resource:
  # the callers that read records check it is still hosted and readable
  # (`readable/1`), the delete does not, so a search of a package since
  # removed can still go. A traffic search is not found here, as these are
  # not there.
  defp fetch_saved(id, actor, tenant_id) do
    with {:ok, uuid} <- uuid(id),
         {:ok, saved} <- read_saved(uuid, actor, tenant_id) do
      case saved do
        %SavedSearch{search_type: "resource:" <> name} ->
          {:ok, saved, name}

        _traffic ->
          Logger.warning("Saved search #{uuid} searches traffic, not resource records")

          {:error,
           "not_found: saved search #{uuid} searches traffic, not resource records; " <>
             "use get_saved_search"}
      end
    end
  end

  defp uuid(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} ->
        {:ok, uuid}

      :error ->
        Logger.warning("Resource saved search id #{inspect(id)} is not a UUID")
        {:error, "not_found: #{inspect(id)} is not a saved search id"}
    end
  end

  defp read_saved(uuid, actor, tenant_id) do
    case Ash.get(SavedSearch, uuid, actor: actor, tenant: tenant_id, not_found_error?: false) do
      {:ok, nil} ->
        Logger.warning("Resource saved search #{uuid} not found for #{actor.id}")
        {:error, "not_found: no saved search #{uuid} you may read in this tenant"}

      {:ok, saved} ->
        {:ok, saved}

      {:error, error} ->
        ErrorLog.log("read resource saved search #{uuid}", error)
        {:error, "error: could not read the saved search: #{ErrorMessage.human(error)}"}
    end
  end

  # The page drops `shared` without the licence; a tool says so.
  defp check_sharing(false), do: :ok

  defp check_sharing(true) do
    if Licensing.feature_enabled?(:multi_tenant) do
      :ok
    else
      Logger.warning("Resource saved search shared: true refused, multi_tenant is not enabled")

      {:error,
       FeatureNotLicensed.exception(
         feature: :multi_tenant,
         sentence: "forbidden: sharing needs the multi_tenant feature, which is not enabled"
       )}
    end
  end

  # A denial on update or delete means the search is somebody else's shared
  # one (a private one of theirs is not readable, so it never gets this far).
  defp change_error(verb, %Ash.Error.Forbidden{}),
    do: "forbidden: cannot #{verb} this saved search: only its creator can change it"

  defp change_error(verb, error),
    do: "error: could not #{verb} the saved search: #{ErrorMessage.human(error)}"

  defp rescued(tool, error) do
    Logger.error("Error in #{tool}: #{Exception.message(error)}")
    {:error, "error: #{Exception.message(error)}"}
  end

  defp summary(saved, actor) do
    structure = saved.query_structure || %{}

    %{
      id: saved.id,
      name: saved.name,
      description: saved.description,
      resource: String.replace_prefix(saved.search_type, "resource:", ""),
      mode: saved.search_mode,
      shared: saved.shared,
      owned_by_me: saved.user_id == actor.id,
      condition_count: condition_count(saved.search_mode, structure["query"]),
      updated_at: saved.updated_at
    }
  end

  defp condition_count("advanced", %{} = group) do
    length(maps(group["conditions"])) +
      (group["groups"] |> maps() |> Enum.map(&condition_count("advanced", &1)) |> Enum.sum())
  end

  defp condition_count(_mode, _query), do: 0

  defp detail(entry, saved, actor) do
    structure = saved.query_structure || %{}

    saved
    |> summary(actor)
    |> Map.merge(%{
      query: structure["query"],
      search: saved.simple_query,
      search_in: structure["search_in"],
      sort: sort_text(entry, structure["sort"]),
      view: structure["view"] || "table",
      url: url(entry, saved)
    })
  end

  # Under the name MCP shows the field by: a reference's outside name.
  defp sort_text(entry, [field, dir]) do
    name = ResourceTools.sort_name(entry, field)
    if dir == "desc", do: "-" <> name, else: name
  end

  defp sort_text(_entry, _none), do: nil

  @doc """
  The Resources page link that opens `saved`, a search of `entry`: the
  parameters `AlterneraWeb.ResourcesLive.Search.params/2` gives, the
  defaults left out as the page's own links leave them out
  (`ResourcesLive.Grid.to_params/2`).
  """
  @spec url(Registry.entry(), struct()) :: String.t()
  def url(entry, saved) do
    structure = saved.query_structure || %{}

    params =
      List.flatten([
        case structure["sort"] do
          [field, dir] -> [{"sort", field}, {"dir", dir}]
          _ -> []
        end,
        search_params(entry, saved.search_mode, structure, saved.simple_query),
        view_params(structure["view"]),
        group_params(entry, structure["group_by"]),
        [{"saved", saved.id}],
        if(saved.table_layout_id, do: [{"table_layout", saved.table_layout_id}], else: [])
      ])

    "/resources/#{entry.name}?" <> URI.encode_query(params)
  end

  defp search_params(_entry, "advanced", %{"query" => %{} = query}, _text),
    do: [{"mode", "advanced"}, {"adv", QueryEncoder.encode(query)}]

  defp search_params(_entry, "advanced", _structure, _text), do: [{"mode", "advanced"}]

  defp search_params(entry, _simple, structure, text) do
    q = if String.trim(text || "") == "", do: [], else: [{"q", text}]
    search_in = structure["search_in"]

    if search_in in [nil, Query.default_search_in(entry)],
      do: q,
      else: [{"in", Enum.join(search_in, ",")} | q]
  end

  defp view_params(view) when view in [nil, "table"], do: []
  defp view_params(view), do: [{"view", view}]

  defp group_params(entry, group_by) do
    cond do
      is_nil(group_by) or group_by == Query.default_group_by(entry) -> []
      group_by == [] -> [{"group", "none"}]
      true -> [{"group", Enum.join(group_by, ",")}]
    end
  end
end
