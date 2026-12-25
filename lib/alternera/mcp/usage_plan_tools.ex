defmodule Alternera.Mcp.UsagePlanTools do
  @moduledoc """
  MCP tools for the tenant's usage plans (`Accounts.UsagePlan`): list,
  create, change and delete them. Assigning one is a field of the
  client, trusted issuer and reverse site tools.
  """

  use Ash.Resource,
    domain: Alternera.Mcp,
    authorizers: [Ash.Policy.Authorizer],
    fragments: [Alternera.Mcp.ApiRoutes]

  require Logger

  alias Alternera.Accounts.UsagePlan
  alias Alternera.ErrorMessage
  alias Alternera.Mcp.ErrorLog
  alias Alternera.Mcp.ToolFailure
  alias Alternera.Proxy.ClientLimits

  @limit_fields UsagePlan.limit_fields()

  @caller_args_doc """
  Name the client by client_id, or by client_ref as `${client.ref}`
  reads it: client:<client_id>, subject:<trusted_issuer_id>:<subject>, or
  address:<ip> for an anonymous one.
  """

  json_api do
    type "usage-plan"

    routes do
      base "/tenants/:tenant_id"
      route :get, "/usage-plans", :list_usage_plans
      route :post, "/usage-plans", :create_usage_plan
      route :patch, "/usage-plans/:usage_plan_id", :update_usage_plan
      route :delete, "/usage-plans/:usage_plan_id", :delete_usage_plan
      route :get, "/client-usage", :get_client_usage
      route :post, "/client-usage/reset", :reset_client_usage
    end
  end

  actions do
    action :list_usage_plans, :map do
      description """
      List the tenant's usage plans: what each lets one client send (a rate
      per window with a burst, a quota per calendar day or month in UTC).
      """

      run fn _input, context ->
        with_context(context, "list_usage_plans", fn _tenant_id, opts ->
          UsagePlan
          |> Ash.Query.sort(name: :asc)
          |> Ash.read(opts)
          |> case do
            {:ok, plans} ->
              {:ok, %{usage_plans: Enum.map(plans, &format/1), count: length(plans)}}

            {:error, error} ->
              ErrorLog.log("list usage plans", error)
              {:error, "Failed to list usage plans: #{ErrorMessage.detailed(error)}"}
          end
        end)
      end
    end

    action :create_usage_plan, :map do
      description """
      Create a usage plan: a rate (rate_requests per rate_per_seconds, with
      rate_burst that may pass at once), a quota (quota_requests per
      quota_period, day or month in UTC), or both. Assign it to a client,
      a trusted issuer or a reverse site to limit clients.
      """

      argument :name, :string do
        description "What the plan is called (1-100 characters, unique in the tenant); never sent to a client"
        allow_nil? false
      end

      argument :description, :string, description: "A note for the tenant's admins (up to 500)"

      argument :rate_requests, :integer,
        description: "Requests per rate_per_seconds, 1 to 1,000,000 (omitted = no rate)"

      argument :rate_per_seconds, :integer,
        description: "The rate's window in seconds, 1 to 3600; set with rate_requests"

      argument :rate_burst, :integer,
        description: "How many may pass at once after a quiet spell (default rate_requests)"

      argument :quota_requests, :integer,
        description: "Requests per quota_period, 1 to 10,000,000,000 (omitted = no quota)"

      argument :quota_period, :atom do
        description "day or month, calendar windows in UTC; set with quota_requests"
        constraints one_of: [:day, :month]
      end

      run fn input, context ->
        with_context(context, "create_usage_plan", fn tenant_id, opts ->
          attrs =
            input.arguments
            |> Map.take([:name, :description | @limit_fields])
            |> Map.reject(fn {_k, v} -> is_nil(v) end)
            |> Map.put(:tenant_id, tenant_id)

          case Ash.create(UsagePlan, attrs, opts) do
            {:ok, plan} ->
              {:ok, format(plan)}

            {:error, error} ->
              ErrorLog.log("create usage plan", error)
              {:error, "Failed to create usage plan: #{ErrorMessage.detailed(error)}"}
          end
        end)
      end
    end

    action :update_usage_plan, :map do
      description """
      Change a usage plan; clients on it see the change within seconds.
      Pass remove_rate or remove_quota to drop that limit.
      """

      argument :usage_plan_id, :uuid do
        description "UUID of the usage plan"
        allow_nil? false
      end

      argument :name, :string, description: "New name (omitted = leave unchanged)"

      argument :description, :string,
        description: "New note; empty to clear (omitted = leave unchanged)"

      argument :rate_requests, :integer, description: "New rate count (omitted = leave unchanged)"

      argument :rate_per_seconds, :integer,
        description: "New rate window in seconds (omitted = leave unchanged)"

      argument :rate_burst, :integer, description: "New burst (omitted = leave unchanged)"

      argument :quota_requests, :integer,
        description: "New quota count (omitted = leave unchanged)"

      argument :quota_period, :atom do
        description "New quota period, day or month (omitted = leave unchanged)"
        constraints one_of: [:day, :month]
      end

      argument :remove_rate, :boolean, description: "true: the plan has no rate any more"
      argument :remove_quota, :boolean, description: "true: the plan has no quota any more"

      run fn input, context ->
        with_context(context, "update_usage_plan", fn _tenant_id, opts ->
          case Ash.get(
                 UsagePlan,
                 input.arguments[:usage_plan_id],
                 Keyword.put(opts, :error?, false)
               ) do
            {:ok, nil} ->
              {:error, "Usage plan not found"}

            {:ok, plan} ->
              attrs = update_attrs(input.arguments)

              case Ash.update(plan, attrs, opts) do
                {:ok, updated} ->
                  {:ok, format(updated)}

                {:error, error} ->
                  ErrorLog.log("update usage plan", error)
                  {:error, "Failed to update usage plan: #{ErrorMessage.detailed(error)}"}
              end

            {:error, error} ->
              ErrorLog.log("get usage plan", error)
              {:error, "Failed to get usage plan: #{ErrorMessage.detailed(error)}"}
          end
        end)
      end
    end

    action :delete_usage_plan, :map do
      description """
      Delete a usage plan. Refused while a client, trusted issuer or
      reverse site names it: the error says how many.
      """

      argument :usage_plan_id, :uuid do
        description "UUID of the usage plan"
        allow_nil? false
      end

      run fn input, context ->
        with_context(context, "delete_usage_plan", fn _tenant_id, opts ->
          case Ash.get(
                 UsagePlan,
                 input.arguments[:usage_plan_id],
                 Keyword.put(opts, :error?, false)
               ) do
            {:ok, nil} ->
              {:error, "Usage plan not found"}

            {:ok, plan} ->
              case Ash.destroy(plan, opts) do
                :ok ->
                  {:ok, %{deleted: true, usage_plan_id: plan.id}}

                {:error, error} ->
                  ErrorLog.log("delete usage plan", error)
                  {:error, "Failed to delete usage plan: #{ErrorMessage.detailed(error)}"}
              end

            {:error, error} ->
              ErrorLog.log("get usage plan", error)
              {:error, "Failed to get usage plan: #{ErrorMessage.detailed(error)}"}
          end
        end)
      end
    end

    action :get_client_usage, :map do
      description """
                  Show what one client has used of its quota today and this month, per
                  site (bucket site:<reverse_site_id>) and at the forward proxy port
                  (bucket forward), summed over every node up to the last few seconds.
                  """ <> @caller_args_doc

      argument :client_id, :uuid, description: "UUID of a client"

      argument :client_ref, :string,
        description: "The client reference, as ${client.ref} reads it"

      run fn input, context ->
        with_context(context, "get_client_usage", fn tenant_id, _opts ->
          with {:ok, key} <- client_ref(input.arguments),
               {:ok, rows} <- ClientLimits.usage(tenant_id, key) do
            {:ok, %{client_ref: key, usage: rows}}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> {:error, "Failed to read the usage: #{inspect(error)}"}
          end
        end)
      end
    end

    action :reset_client_usage, :map do
      description """
                  Start one client again: forget its rate on every node and delete what
                  it has used of today's and this month's quota, at every site and the
                  forward proxy port. Changes no plan.
                  """ <> @caller_args_doc

      argument :client_id, :uuid, description: "UUID of a client"

      argument :client_ref, :string,
        description: "The client reference, as ${client.ref} reads it"

      run fn input, context ->
        with_context(context, "reset_client_usage", fn tenant_id, _opts ->
          with {:ok, key} <- client_ref(input.arguments),
               {:ok, rows} <- ClientLimits.reset(tenant_id, key) do
            {:ok, %{client_ref: key, reset: true, rows_deleted: rows}}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> {:error, "Failed to reset the usage: #{inspect(error)}"}
          end
        end)
      end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy action([:list_usage_plans, :get_client_usage]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}
    end

    policy action([
             :create_usage_plan,
             :update_usage_plan,
             :delete_usage_plan,
             :reset_client_usage
           ]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin]}
    end
  end

  defp with_context(context, name, fun) do
    tenant_id = context.tenant || raise "Tenant context required"
    fun.(tenant_id, actor: Map.get(context, :actor), tenant: tenant_id, authorize?: false)
  rescue
    error ->
      Logger.error("Error in #{name}: #{Exception.message(error)}")
      ToolFailure.rescued(error)
  end

  # An argument left out is not in `arguments`; an explicit null is left
  # unchanged too. A limit is removed only by remove_rate or remove_quota.
  defp update_attrs(arguments) do
    attrs =
      arguments
      |> Map.take([:name, :description | @limit_fields])
      |> Map.reject(fn {key, value} -> is_nil(value) and key != :description end)

    attrs =
      if arguments[:remove_rate],
        do: Map.merge(attrs, %{rate_requests: nil, rate_per_seconds: nil, rate_burst: nil}),
        else: attrs

    if arguments[:remove_quota],
      do: Map.merge(attrs, %{quota_requests: nil, quota_period: nil}),
      else: attrs
  end

  defp client_ref(%{client_id: id}) when is_binary(id), do: {:ok, "client:" <> id}

  defp client_ref(%{client_ref: key}) when is_binary(key) do
    if String.starts_with?(key, ["client:", "subject:", "address:"]),
      do: {:ok, key},
      else: {:error, "client_ref must start with user:, subject: or address:"}
  end

  defp client_ref(_arguments), do: {:error, "Give client_id or client_ref"}

  defp format(plan) do
    Map.take(plan, [
      :id,
      :name,
      :description,
      :rate_requests,
      :rate_per_seconds,
      :rate_burst,
      :quota_requests,
      :quota_period,
      :inserted_at,
      :updated_at
    ])
  end
end
