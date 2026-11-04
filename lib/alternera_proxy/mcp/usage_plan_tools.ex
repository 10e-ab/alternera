defmodule AlterneraProxy.Mcp.UsagePlanTools do
  @moduledoc """
  MCP tools for the tenant's usage plans (`Accounts.UsagePlan`): list,
  create, change and delete them. Assigning one is a field of the proxy
  user, trusted issuer and reverse site tools.

  The tools run with `authorize?: false`, as the other admin tools do, so
  the `client_auth` gate the resource's policies hold is checked here:
  creating a plan needs the licence, and so does a change that loosens one
  (`Policies.LoosensUsagePlan`). Tightening, renaming and deleting never do.
  """

  use Ash.Resource, domain: AlterneraProxy.Mcp, authorizers: [Ash.Policy.Authorizer]

  require Logger

  alias AlterneraProxy.Accounts.UsagePlan
  alias AlterneraProxy.ErrorMessage
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Mcp.ErrorLog
  alias AlterneraProxy.Policies.LoosensUsagePlan
  alias AlterneraProxy.Proxy.CallerLimits

  @limit_fields UsagePlan.limit_fields()

  @caller_args_doc """
  Name the caller by proxy_user_id, or by caller_key as `${caller.key}`
  reads it: user:<proxy_user_id>, subject:<trusted_issuer_id>:<subject>, or
  address:<ip> for an anonymous one.
  """

  actions do
    action :list_usage_plans, :map do
      description """
      List the tenant's usage plans: what each lets one caller send (a rate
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
      quota_period, day or month in UTC), or both. Assign it to a proxy user,
      a trusted issuer or a reverse site to limit callers. Requires the
      client_auth licence.
      """

      argument :name, :string do
        description "What the plan is called (1-100 characters, unique in the tenant); never sent to a caller"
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
          if Licensing.feature_enabled?(:client_auth) do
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
          else
            Logger.warning("MCP create_usage_plan blocked: :client_auth not licensed")
            {:error, "feature_not_licensed: usage plans require the client_auth licence"}
          end
        end)
      end
    end

    action :update_usage_plan, :map do
      description """
      Change a usage plan; callers of it see the change within seconds.
      Renaming, tightening and adding a limit never need a licence; a higher
      rate or burst, a bigger quota or removing a limit needs client_auth.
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

              with :ok <- licence_gate(plan, attrs) do
                case Ash.update(plan, attrs, opts) do
                  {:ok, updated} ->
                    {:ok, format(updated)}

                  {:error, error} ->
                    ErrorLog.log("update usage plan", error)
                    {:error, "Failed to update usage plan: #{ErrorMessage.detailed(error)}"}
                end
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
      Delete a usage plan. Refused while a proxy user, trusted issuer or
      reverse site names it: the error says how many. Never needs a licence.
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

    action :get_caller_usage, :map do
      description """
                  Show what one caller has used of its quota today and this month, per
                  site (bucket site:<reverse_site_id>) and at the forward proxy port
                  (bucket forward), summed over every node up to the last few seconds.
                  """ <> @caller_args_doc

      argument :proxy_user_id, :uuid, description: "UUID of a proxy user"
      argument :caller_key, :string, description: "The caller key, as ${caller.key} reads it"

      run fn input, context ->
        with_context(context, "get_caller_usage", fn tenant_id, _opts ->
          with {:ok, key} <- caller_key(input.arguments),
               {:ok, rows} <- CallerLimits.usage(tenant_id, key) do
            {:ok, %{caller_key: key, usage: rows}}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> {:error, "Failed to read the usage: #{inspect(error)}"}
          end
        end)
      end
    end

    action :reset_caller_usage, :map do
      description """
                  Start one caller again: forget its rate on every node and delete what
                  it has used of today's and this month's quota, at every site and the
                  forward proxy port. Changes no plan; never needs a licence.
                  """ <> @caller_args_doc

      argument :proxy_user_id, :uuid, description: "UUID of a proxy user"
      argument :caller_key, :string, description: "The caller key, as ${caller.key} reads it"

      run fn input, context ->
        with_context(context, "reset_caller_usage", fn tenant_id, _opts ->
          with {:ok, key} <- caller_key(input.arguments),
               {:ok, rows} <- CallerLimits.reset(tenant_id, key) do
            {:ok, %{caller_key: key, reset: true, rows_deleted: rows}}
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

    policy action([:list_usage_plans, :get_caller_usage]) do
      authorize_if {AlterneraProxy.Checks.ApiKeyRole,
                    roles: [:tenant_admin, :test_admin, :log_viewer]}
    end

    policy action([
             :create_usage_plan,
             :update_usage_plan,
             :delete_usage_plan,
             :reset_caller_usage
           ]) do
      authorize_if {AlterneraProxy.Checks.ApiKeyRole, roles: [:tenant_admin]}
    end
  end

  defp with_context(context, name, fun) do
    tenant_id = context.tenant || raise "Tenant context required"
    fun.(tenant_id, actor: Map.get(context, :actor), tenant: tenant_id, authorize?: false)
  rescue
    error ->
      Logger.error("Error in #{name}: #{Exception.message(error)}")
      {:error, "Error processing request: #{Exception.message(error)}"}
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

  defp caller_key(%{proxy_user_id: id}) when is_binary(id), do: {:ok, "user:" <> id}

  defp caller_key(%{caller_key: key}) when is_binary(key) do
    if String.starts_with?(key, ["user:", "subject:", "address:"]),
      do: {:ok, key},
      else: {:error, "caller_key must start with user:, subject: or address:"}
  end

  defp caller_key(_arguments), do: {:error, "Give proxy_user_id or caller_key"}

  defp licence_gate(plan, attrs) do
    new = &Map.get(attrs, &1, Map.get(plan, &1))

    loosens? =
      LoosensUsagePlan.loosens_rate?(
        {plan.rate_requests, plan.rate_per_seconds, plan.rate_burst},
        {new.(:rate_requests), new.(:rate_per_seconds), new.(:rate_burst)}
      ) or
        LoosensUsagePlan.loosens_quota?(
          {plan.quota_requests, plan.quota_period},
          {new.(:quota_requests), new.(:quota_period)}
        )

    if loosens? and not Licensing.feature_enabled?(:client_auth) do
      Logger.warning("MCP update_usage_plan blocked: loosening needs :client_auth")
      {:error, "feature_not_licensed: loosening a usage plan requires the client_auth licence"}
    else
      :ok
    end
  end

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
