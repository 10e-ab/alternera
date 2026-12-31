defmodule Alternera.Mcp.SystemTools do
  @moduledoc """
  MCP tools for the system registry (spec 070, FR-017): the external
  systems a tenant's integrations connect, their endpoints, what
  configuration and traffic belong to them, and the hosts no system claims.

  Each tool runs as the key's user under the registry's own policies
  (`Landscape.ExternalSystem`, `SystemEndpoint`, `DismissedHost`), through
  `Landscape.Systems` as the Systems screen does, so the two cannot differ:
  every role reads, a tenant admin or a developer writes.
  """

  use Ash.Resource,
    domain: Alternera.Mcp,
    authorizers: [Ash.Policy.Authorizer],
    fragments: [Alternera.Mcp.ApiRoutes]

  require Ash.Query
  require Logger

  alias Alternera.ErrorMessage
  alias Alternera.Landscape.Calls
  alias Alternera.Landscape.ExternalSystem
  alias Alternera.Landscape.Links
  alias Alternera.Landscape.Systems
  alias Alternera.Landscape.Traffic
  alias Alternera.Mcp.ErrorLog
  alias Alternera.Mcp.ToolFailure
  alias Alternera.Partition.UUIDv7

  @max_days 90

  @clearable [:description, :what_it_is, :used_for, :good_to_know, :run_by]

  @kinds_doc "saas, erp, database, partner_api, internal_service or other"
  @endpoint_doc "an exact host or *.domain, optional :port"

  json_api do
    type "system-operation"

    routes do
      base "/tenants/:tenant_id"
      route :get, "/systems/unassigned-hosts", :list_unassigned_hosts
      route :post, "/systems/unassigned-hosts/dismiss", :dismiss_hosts
      route :post, "/systems/unassigned-hosts/restore", :restore_hosts
      route :get, "/systems/:system/details", :get_system
      route :get, "/systems/:system/traffic", :get_system_traffic
      route :post, "/systems", :create_system
      route :patch, "/systems/:system", :update_system
      route :delete, "/systems/:system", :delete_system
      route :post, "/systems/:system/endpoints", :add_system_endpoint
      route :patch, "/system-endpoints/:endpoint_id", :update_system_endpoint
      route :delete, "/system-endpoints/:endpoint_id", :delete_system_endpoint
    end
  end

  actions do
    action :list_systems, :map do
      description """
      List the tenant's external systems in short: id, key, name, kind,
      description, lifecycle and hosts. get_system has the rest.
      """

      run fn _input, context ->
        with_context(context, "list_systems", fn tenant_id, actor ->
          case Systems.list(tenant_id, actor) do
            {:ok, systems} ->
              {:ok, %{systems: Enum.map(systems, &listed/1), count: length(systems)}}

            {:error, error} ->
              failed("list systems", error)
          end
        end)
      end
    end

    action :get_system, :map do
      description """
      A system, its endpoints, its prose, the configuration matching its
      hosts (sites, pipelines, API definitions, auth profiles, certificates),
      each full or partial, and its recorded calls over 7 days.
      """

      argument :system, :string do
        description "Id or key"
        allow_nil? false
      end

      run fn input, context ->
        with_context(context, "get_system", fn tenant_id, actor ->
          with {:ok, system} <- fetch(tenant_id, actor, input.arguments.system),
               {:ok, matcher} <- Systems.matcher(tenant_id, actor) do
            # The system was read as the key's user above (`Links`' Access).
            links = tenant_id |> Links.read_objects() |> Links.for_system(matcher, system.id)

            {from, to} = window(7)

            calls =
              case Calls.read(tenant_id, matcher, from, to) do
                {:ok, calls} -> format_calls(Calls.for_system(calls, system.id))
                {:error, _logged} -> "could not be read"
              end

            {:ok,
             system
             |> format()
             |> Map.put(:configuration, format_links(links))
             |> Map.put(:calls_7_days, calls)}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("read the system", error)
          end
        end)
      end
    end

    action :get_system_traffic, :map do
      description """
      A system's traffic per host and in total over the last days.
      """

      argument :system, :string do
        description "Id or key"
        allow_nil? false
      end

      argument :days, :integer do
        description "Days back, 1-#{@max_days} (default 30)"
        default 30
        constraints min: 1, max: @max_days
      end

      run fn input, context ->
        with_context(context, "get_system_traffic", fn tenant_id, actor ->
          {from, to} = window(input.arguments.days)

          with {:ok, system} <- fetch(tenant_id, actor, input.arguments.system),
               {:ok, matcher} <- Systems.matcher(tenant_id, actor),
               {:ok, rows} <- traffic(tenant_id, from, to) do
            hosts = Traffic.for_system(rows, matcher, system.id)

            {:ok,
             %{
               system: system.key,
               from: from,
               to: to,
               hosts: hosts,
               total: Traffic.totals(hosts)
             }}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("read the system's traffic", error)
          end
        end)
      end
    end

    action :list_unassigned_hosts, :map do
      description """
      Hosts traffic reached in the last days that no system claims,
      busiest first.
      """

      argument :days, :integer do
        description "Days back, 1-#{@max_days} (default 30)"
        default 30
        constraints min: 1, max: @max_days
      end

      argument :include_dismissed, :boolean do
        description "Also list dismissed hosts"
        default false
      end

      run fn input, context ->
        with_context(context, "list_unassigned_hosts", fn tenant_id, actor ->
          {from, to} = window(input.arguments.days)

          with {:ok, matcher} <- Systems.matcher(tenant_id, actor),
               {:ok, dismissed_rows} <- Systems.dismissed_hosts(tenant_id, actor),
               {:ok, rows} <- traffic(tenant_id, from, to) do
            dismissed = MapSet.new(dismissed_rows, & &1.host)
            hosts = Traffic.unassigned(rows, matcher, dismissed)

            result = %{from: from, to: to, hosts: hosts, count: length(hosts)}

            {:ok,
             if(input.arguments.include_dismissed,
               do: Map.put(result, :dismissed, Traffic.dismissed(rows, matcher, dismissed)),
               else: result
             )}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("list the unassigned hosts", error)
          end
        end)
      end
    end

    action :create_system, :map do
      description """
      Create a system with its endpoints.
      """

      argument :name, :string do
        description "Name"
        allow_nil? false
      end

      argument :key, :string,
        description: "Unique key: a-z, 0-9, - and _ (default: from the name)"

      argument :kind, :atom do
        description @kinds_doc
        constraints one_of: ExternalSystem.kinds()
      end

      argument :description, :string, description: "For people"

      argument :lifecycle, :atom do
        description "planned, active, retiring or retired"
        constraints one_of: ExternalSystem.lifecycles()
      end

      argument :criticality, :atom do
        description "low, medium, high or critical"
        constraints one_of: ExternalSystem.criticalities()
      end

      argument :endpoints, {:array, :string} do
        description "Endpoints: " <> @endpoint_doc
        default []
      end

      argument :what_it_is, :string, description: "Prose: what it is"
      argument :used_for, :string, description: "Prose: what it is used for"
      argument :good_to_know, :string, description: "Prose: good to know"
      argument :run_by, :string, description: "Who runs it"
      argument :requires_yes, :boolean, description: "Nothing is built without the owner's yes"

      run fn input, context ->
        with_context(context, "create_system", fn tenant_id, actor ->
          args = input.arguments

          attrs =
            args
            |> Map.take(ExternalSystem.fields())
            |> Map.reject(fn {_key, value} -> is_nil(value) end)
            |> Map.put_new_lazy(:key, fn -> Systems.suggest_key(args.name) end)

          endpoints = Enum.map(args.endpoints, &%{host_pattern: &1})

          case Systems.create(tenant_id, actor, attrs, endpoints) do
            {:ok, system} -> {:ok, format(system)}
            {:error, error} -> failed("create the system", error)
          end
        end)
      end
    end

    action :update_system, :map do
      description "Change a system; omitted fields stay."

      argument :system, :string do
        description "Id or key"
        allow_nil? false
      end

      argument :name, :string, description: "Name"
      argument :key, :string, description: "Key"

      argument :kind, :atom do
        description @kinds_doc
        constraints one_of: ExternalSystem.kinds()
      end

      argument :description, :string, description: "Empty clears"

      argument :lifecycle, :atom do
        description "planned, active, retiring or retired"
        constraints one_of: ExternalSystem.lifecycles()
      end

      argument :criticality, :atom do
        description "low, medium, high or critical"
        constraints one_of: ExternalSystem.criticalities()
      end

      argument :what_it_is, :string, description: "Prose: what it is (empty clears)"
      argument :used_for, :string, description: "Prose: what it is used for (empty clears)"
      argument :good_to_know, :string, description: "Prose: good to know (empty clears)"
      argument :run_by, :string, description: "Who runs it (empty clears)"
      argument :requires_yes, :boolean, description: "Nothing is built without the owner's yes"

      run fn input, context ->
        with_context(context, "update_system", fn tenant_id, actor ->
          attrs =
            input.arguments
            |> Map.take(ExternalSystem.fields())
            |> Map.reject(fn {key, value} -> is_nil(value) and key not in @clearable end)
            |> Map.new(fn {key, value} ->
              if key in @clearable, do: {key, blank_to_nil(value)}, else: {key, value}
            end)
            |> Map.filter(fn {key, _} ->
              key not in @clearable or Map.has_key?(input.arguments, key)
            end)

          with {:ok, system} <- fetch(tenant_id, actor, input.arguments.system),
               {:ok, updated} <- Systems.update(system, actor, attrs) do
            {:ok, format(updated)}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("update the system", error)
          end
        end)
      end
    end

    action :delete_system, :map do
      description """
      Delete a system and its endpoints.
      """

      argument :system, :string do
        description "Id or key"
        allow_nil? false
      end

      run fn input, context ->
        with_context(context, "delete_system", fn tenant_id, actor ->
          with {:ok, system} <- fetch(tenant_id, actor, input.arguments.system),
               :ok <- Systems.delete(system, actor) do
            {:ok, %{deleted: true, system_id: system.id, key: system.key}}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("delete the system", error)
          end
        end)
      end
    end

    action :add_system_endpoint, :map do
      description "Add an endpoint to a system."

      argument :system, :string do
        description "Id or key"
        allow_nil? false
      end

      argument :host_pattern, :string do
        description @endpoint_doc
        allow_nil? false
      end

      argument :environment, :string, description: "Environment name or id (default: every)"

      run fn input, context ->
        with_context(context, "add_system_endpoint", fn tenant_id, actor ->
          with {:ok, system} <- fetch(tenant_id, actor, input.arguments.system),
               {:ok, environment_id} <- environment(tenant_id, input.arguments[:environment]),
               {:ok, endpoint} <-
                 Systems.add_endpoint(system, actor, %{
                   host_pattern: input.arguments.host_pattern,
                   environment_id: environment_id
                 }) do
            {:ok, format_endpoint(endpoint)}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("add the endpoint", error)
          end
        end)
      end
    end

    action :update_system_endpoint, :map do
      description "Change an endpoint."

      argument :endpoint_id, :uuid do
        description "Endpoint id"
        allow_nil? false
      end

      argument :host_pattern, :string, description: @endpoint_doc

      argument :environment, :string, description: "Environment name or id; empty for every"

      run fn input, context ->
        with_context(context, "update_system_endpoint", fn tenant_id, actor ->
          args = input.arguments

          with {:ok, endpoint} <- fetch_endpoint(tenant_id, actor, args.endpoint_id),
               {:ok, attrs} <- endpoint_changes(tenant_id, args),
               {:ok, updated} <- Systems.update_endpoint(endpoint, actor, attrs) do
            {:ok, format_endpoint(updated)}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("update the endpoint", error)
          end
        end)
      end
    end

    action :delete_system_endpoint, :map do
      description "Delete an endpoint."

      argument :endpoint_id, :uuid do
        description "Endpoint id"
        allow_nil? false
      end

      run fn input, context ->
        with_context(context, "delete_system_endpoint", fn tenant_id, actor ->
          with {:ok, endpoint} <- fetch_endpoint(tenant_id, actor, input.arguments.endpoint_id),
               :ok <- Systems.delete_endpoint(endpoint, actor) do
            {:ok, %{deleted: true, endpoint_id: endpoint.id}}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("delete the endpoint", error)
          end
        end)
      end
    end

    action :dismiss_hosts, :map do
      description """
      Take hosts off the unassigned hosts.
      """

      argument :hosts, {:array, :string} do
        description "Hosts"
        allow_nil? false
      end

      run fn input, context ->
        with_context(context, "dismiss_hosts", fn tenant_id, actor ->
          case Systems.dismiss(tenant_id, actor, input.arguments.hosts) do
            {:ok, count} -> {:ok, %{dismissed: count}}
            {:error, error} -> failed("dismiss the hosts", error)
          end
        end)
      end
    end

    action :restore_hosts, :map do
      description "Restore dismissed hosts."

      argument :hosts, {:array, :string} do
        description "Hosts"
        allow_nil? false
      end

      run fn input, context ->
        with_context(context, "restore_hosts", fn tenant_id, actor ->
          case Systems.restore(tenant_id, actor, input.arguments.hosts) do
            {:ok, count} -> {:ok, %{restored: count}}
            {:error, error} -> failed("restore the hosts", error)
          end
        end)
      end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy action([:list_systems, :get_system, :get_system_traffic, :list_unassigned_hosts]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}
    end

    policy action([
             :create_system,
             :update_system,
             :delete_system,
             :add_system_endpoint,
             :update_system_endpoint,
             :delete_system_endpoint,
             :dismiss_hosts,
             :restore_hosts
           ]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer]}
    end
  end

  defp with_context(context, name, fun) do
    tenant_id = context.tenant || raise "Tenant context required"
    fun.(tenant_id, Map.get(context, :actor))
  rescue
    error ->
      Logger.error("Error in #{name}: #{Exception.message(error)}")
      ToolFailure.rescued(error)
  end

  defp failed(what, error) do
    ErrorLog.log(what, error)
    {:error, "Failed to #{what}: #{ErrorMessage.detailed(error)}"}
  end

  defp fetch(tenant_id, actor, id_or_key) do
    case Systems.get(tenant_id, actor, id_or_key) do
      {:ok, nil} -> {:error, "System not found: #{id_or_key}"}
      {:ok, system} -> {:ok, system}
      {:error, error} -> {:error, error}
    end
  end

  defp fetch_endpoint(tenant_id, actor, id) do
    case Systems.get_endpoint(tenant_id, actor, id) do
      {:ok, nil} -> {:error, "Endpoint not found: #{id}"}
      other -> other
    end
  end

  defp endpoint_changes(tenant_id, args) do
    attrs = if args[:host_pattern], do: %{host_pattern: args.host_pattern}, else: %{}

    case Map.fetch(args, :environment) do
      {:ok, nil} ->
        {:ok, attrs}

      {:ok, ""} ->
        {:ok, Map.put(attrs, :environment_id, nil)}

      {:ok, environment} ->
        with {:ok, id} <- environment(tenant_id, environment),
             do: {:ok, Map.put(attrs, :environment_id, id)}

      :error ->
        {:ok, attrs}
    end
  end

  # An environment by id or name; nil or empty: every environment.
  defp environment(_tenant_id, nil), do: {:ok, nil}
  defp environment(_tenant_id, ""), do: {:ok, nil}

  defp environment(tenant_id, name_or_id) do
    # Only a 36-character text is an id: `Ecto.UUID.cast/1` also takes a
    # 16-character name as a raw id.
    query =
      case byte_size(name_or_id) == 36 && Ecto.UUID.cast(name_or_id) do
        {:ok, id} -> Ash.Query.filter(Alternera.Testing.Environment, id == ^id)
        _name -> Ash.Query.filter(Alternera.Testing.Environment, name == ^name_or_id)
      end

    case Ash.read_one(query, tenant: tenant_id, authorize?: false) do
      {:ok, %{id: id}} -> {:ok, id}
      {:ok, nil} -> {:error, "Environment not found: #{name_or_id}"}
      {:error, error} -> {:error, error}
    end
  end

  # `UUIDv7.now/0`, as the Systems pages: `DateTime.utc_now/0` can fall
  # before the newest rows' ids and leave them out.
  defp window(days) do
    to = UUIDv7.now()
    {DateTime.add(to, -days * 86_400, :second), to}
  end

  # Logged by `HostTrafficSummary` with the failing read named.
  defp traffic(tenant_id, from, to) do
    case Traffic.read(tenant_id, from, to) do
      {:ok, rows} -> {:ok, rows}
      {:error, _error} -> {:error, "The traffic could not be read"}
    end
  end

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value

  # What tells one system from another; `format/1` is the whole of it.
  defp listed(system) do
    system
    |> Map.take([:id, :key, :name, :kind, :description, :lifecycle])
    |> Map.put(:hosts, Enum.map(system.endpoints, & &1.host_pattern))
  end

  defp format(system) do
    system
    |> Map.take([
      :id,
      :key,
      :name,
      :kind,
      :description,
      :lifecycle,
      :criticality,
      :what_it_is,
      :used_for,
      :good_to_know,
      :run_by,
      :requires_yes,
      :inserted_at,
      :updated_at
    ])
    |> Map.put(:endpoints, Enum.map(system.endpoints, &format_endpoint/1))
    |> Map.put(:people, format_people(system))
  end

  # Who decides about, looks after, is told about and is the outside
  # contact for the system (plan 072 phase 2).
  defp format_people(%{roles: roles}) when is_list(roles) do
    Enum.map(roles, &%{person: &1.person.name, person_id: &1.person_id, part: &1.part})
  end

  defp format_people(_system), do: []

  defp format_calls(summary) do
    %{
      calls: summary.calls,
      failed: summary.failed,
      typical_answer_ms: summary.typical_ms,
      last_call: summary.last_at,
      flows: Enum.map(summary.flows, &Map.take(&1, [:pipeline_id, :calls, :failed]))
    }
  end

  defp format_endpoint(endpoint) do
    environment =
      case Map.get(endpoint, :environment) do
        %{name: name} -> name
        _none -> nil
      end

    %{
      id: endpoint.id,
      host_pattern: endpoint.host_pattern,
      environment_id: endpoint.environment_id,
      environment: environment
    }
  end

  defp format_links(links) do
    Map.new(links, fn
      {kind, {:ok, rows}} -> {kind, rows}
      {kind, {:error, _failed}} -> {kind, %{error: "could not be read"}}
    end)
  end
end
