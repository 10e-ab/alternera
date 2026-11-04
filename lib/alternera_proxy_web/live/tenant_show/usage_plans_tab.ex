defmodule AlterneraProxyWeb.TenantShow.UsagePlansTab do
  @moduledoc """
  LiveComponent for the tenant's usage plans
  (`AlterneraProxy.Accounts.UsagePlan`): how much one caller may send, as a
  rate, a quota or both.

  Rendered as a section of the Reverse Sites tab, after the trusted issuers:
  a plan is assigned to a proxy user, to a trusted issuer for its unmapped
  callers and to a reverse site for its signed-in and anonymous callers. On
  every successful write the parent LiveView `send_update`s
  `ReverseSitesTab` and `TrustedIssuersTab`, so their forms offer the new
  list; the proxy user modals read the plans each time they open.

  Licensing: creating a plan, or an edit that lets callers send more, needs
  the `client_auth` licence. Without it the list still shows, New is
  disabled under a notice, and a plan can still be renamed, tightened and
  deleted. The resource policy is the gate; this only keeps the form honest.

  `load_plans/2`, `plan_options/1` and the summaries are shared with the
  forms that assign a plan.
  """

  use AlterneraProxyWeb, :live_component
  require Logger

  alias AlterneraProxy.Accounts.UsagePlan

  @period_options [{"day", "per day"}, {"month", "per month"}]

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:plans, [])
     |> assign(:plans_by_id, %{})
     |> assign(:show_plan_modal, false)
     |> assign(:editing_plan, nil)
     |> assign(:plan_form, default_form())
     |> assign(:plan_form_error, nil)
     |> assign(:list_error, nil)}
  end

  @impl true
  def update(%{tenant: tenant, current_user: current_user}, socket) do
    socket =
      socket
      |> assign(:current_user, current_user)
      |> assign(:client_auth_licensed, AlterneraProxy.Licensing.feature_enabled?(:client_auth))

    socket =
      if Map.get(socket.assigns, :tenant_id) != tenant.id do
        socket |> assign(:tenant_id, tenant.id) |> reload_plans()
      else
        socket
      end

    {:ok, socket}
  end

  @impl true
  def handle_event("new_plan", _params, socket) do
    if socket.assigns.client_auth_licensed do
      {:noreply,
       socket
       |> assign(:show_plan_modal, true)
       |> assign(:editing_plan, nil)
       |> assign(:plan_form, default_form())
       |> assign(:plan_form_error, nil)}
    else
      Logger.warning(
        "Refused a new usage plan for tenant #{socket.assigns.tenant_id}: :client_auth not licensed"
      )

      notify_parent({:error, "Creating a usage plan needs the client auth licence"})
      {:noreply, socket}
    end
  end

  def handle_event("edit_plan", %{"id" => id}, socket) do
    case Map.get(socket.assigns.plans_by_id, id) do
      nil ->
        Logger.warning("Usage plan not found for edit: #{id}")
        notify_parent({:error, "Usage plan not found"})
        {:noreply, socket}

      plan ->
        {:noreply,
         socket
         |> assign(:show_plan_modal, true)
         |> assign(:editing_plan, plan)
         |> assign(:plan_form, plan_to_form(plan))
         |> assign(:plan_form_error, nil)}
    end
  end

  def handle_event("hide_plan_modal", _params, socket) do
    {:noreply, assign(socket, :show_plan_modal, false)}
  end

  def handle_event("update_plan_form", %{"plan_form" => params}, socket) do
    {:noreply, assign(socket, :plan_form, Map.merge(socket.assigns.plan_form, params))}
  end

  def handle_event("save_plan", %{"plan_form" => params}, socket) do
    attrs = plan_attrs(params)

    case socket.assigns.editing_plan do
      nil when not socket.assigns.client_auth_licensed ->
        Logger.warning(
          "Refused a new usage plan for tenant #{socket.assigns.tenant_id}: :client_auth not licensed"
        )

        {:noreply,
         assign(socket, :plan_form_error, "Creating a usage plan needs the client auth licence")}

      nil ->
        write(
          socket,
          params,
          fn ->
            UsagePlan.create(Map.put(attrs, :tenant_id, socket.assigns.tenant_id),
              actor: socket.assigns.current_user,
              tenant: socket.assigns.tenant_id
            )
          end,
          "Usage plan created"
        )

      plan ->
        # The plan is read again before the update: Ash skips a write it
        # thinks changes nothing, judged against the struct it is given.
        write(
          socket,
          params,
          fn ->
            with {:ok, fresh} <- fetch_plan(socket, plan.id) do
              UsagePlan.update(fresh, attrs,
                actor: socket.assigns.current_user,
                tenant: socket.assigns.tenant_id
              )
            end
          end,
          "Usage plan updated"
        )
    end
  end

  # Deleting never needs the licence. A plan still assigned is refused with
  # the resource's message, saying how many name it.
  def handle_event("delete_plan", %{"id" => id}, socket) do
    with {:ok, plan} <- fetch_plan(socket, id),
         :ok <-
           UsagePlan.destroy(plan,
             actor: socket.assigns.current_user,
             tenant: socket.assigns.tenant_id
           ) do
      notify_parent({:success, "Usage plan deleted"})
      {:noreply, socket |> assign(:list_error, nil) |> reload_plans()}
    else
      {:error, error} ->
        Logger.error("Failed to delete usage plan #{id}: #{inspect(error)}")
        {:noreply, assign(socket, :list_error, format_ash_error(error))}
    end
  end

  # Shared helpers, for the forms that assign a plan

  @doc """
  The tenant's usage plans by name, as `actor` may read them; `[]` (logged)
  when the read fails.
  """
  @spec load_plans(String.t(), term()) :: [struct()]
  def load_plans(tenant_id, actor) do
    case Ash.read(UsagePlan |> Ash.Query.sort(name: :asc), actor: actor, tenant: tenant_id) do
      {:ok, plans} ->
        plans

      {:error, error} ->
        Logger.error("Failed to load usage plans for tenant #{tenant_id}: #{inspect(error)}")
        []
    end
  end

  @doc "The `{id, label}` options of a plan select: each plan's name and limits."
  @spec plan_options([struct()]) :: [{String.t(), String.t()}]
  def plan_options(plans), do: Enum.map(plans, &{&1.id, "#{&1.name} (#{limits_text(&1)})"})

  @doc "A plan's name by id, or nil for none or an unknown one."
  @spec plan_name([struct()], String.t() | nil) :: String.t() | nil
  def plan_name(_plans, nil), do: nil

  def plan_name(plans, id) do
    case Enum.find(plans, &(&1.id == id)) do
      nil -> nil
      plan -> plan.name
    end
  end

  @doc """
  Keeps a posted plan id only when it names one of `plans`, so a deleted or
  foreign plan drops out to none; `""` is none.
  """
  @spec known_plan_id(term(), [struct()]) :: String.t() | nil
  def known_plan_id(id, plans) when is_binary(id) and id != "" do
    if Enum.any?(plans, &(&1.id == id)), do: id, else: nil
  end

  def known_plan_id(_id, _plans), do: nil

  @doc ~S(The rate as "10 / 1 s, burst 20", or nil for a plan without one.)
  @spec rate_text(struct()) :: String.t() | nil
  def rate_text(%{rate_requests: nil}), do: nil

  def rate_text(plan) do
    base = "#{delimit(plan.rate_requests)} / #{delimit(plan.rate_per_seconds)} s"

    case plan.rate_burst do
      nil -> base
      burst -> "#{base}, burst #{delimit(burst)}"
    end
  end

  @doc ~S(The quota as "1,000 / day", or nil for a plan without one.)
  @spec quota_text(struct()) :: String.t() | nil
  def quota_text(%{quota_requests: nil}), do: nil
  def quota_text(plan), do: "#{delimit(plan.quota_requests)} / #{plan.quota_period}"

  @doc "The rate and the quota on one line, for a select option."
  @spec limits_text(struct()) :: String.t()
  def limits_text(plan) do
    [rate_text(plan), quota_text(plan)] |> Enum.reject(&is_nil/1) |> Enum.join("; ")
  end

  def period_options, do: @period_options

  # Private helpers

  defp write(socket, params, fun, success) do
    case fun.() do
      {:ok, _plan} ->
        notify_parent({:success, success})

        {:noreply,
         socket
         |> assign(:show_plan_modal, false)
         |> assign(:plan_form_error, nil)
         |> reload_plans()}

      {:error, error} ->
        Logger.error(
          "Failed to save a usage plan for tenant #{socket.assigns.tenant_id}: #{inspect(error)}"
        )

        {:noreply,
         socket
         |> assign(:plan_form, Map.merge(socket.assigns.plan_form, params))
         |> assign(:plan_form_error, save_error(error, socket.assigns.client_auth_licensed))}
    end
  end

  defp notify_parent(msg), do: send(self(), {:usage_plans_tab_notify, msg})

  defp fetch_plan(socket, id) do
    case Ash.get(UsagePlan, id,
           actor: socket.assigns.current_user,
           tenant: socket.assigns.tenant_id,
           error?: false
         ) do
      {:ok, nil} -> {:error, "Usage plan not found"}
      {:ok, plan} -> {:ok, plan}
      {:error, error} -> {:error, error}
    end
  end

  defp reload_plans(socket) do
    plans = load_plans(socket.assigns.tenant_id, socket.assigns.current_user)

    socket
    |> assign(:plans, plans)
    |> assign(:plans_by_id, Map.new(plans, &{&1.id, &1}))
  end

  defp default_form do
    %{
      "name" => "",
      "description" => "",
      "rate_requests" => "",
      "rate_per_seconds" => "1",
      "rate_burst" => "",
      "quota_requests" => "",
      "quota_period" => "day"
    }
  end

  defp plan_to_form(plan) do
    %{
      "name" => plan.name,
      "description" => plan.description || "",
      "rate_requests" => to_string(plan.rate_requests),
      "rate_per_seconds" => to_string(plan.rate_per_seconds || 1),
      "rate_burst" => to_string(plan.rate_burst),
      "quota_requests" => to_string(plan.quota_requests),
      "quota_period" => to_string(plan.quota_period || :day)
    }
  end

  # A limit is set by its count: an empty count leaves the rate (or the
  # quota) out, and its window with it, so the window boxes can keep their
  # defaults. The numbers go to the resource as typed; it refuses what is
  # not an integer in range.
  defp plan_attrs(params) do
    rate_requests = blank(params["rate_requests"])
    quota_requests = blank(params["quota_requests"])

    %{
      name: trim(params["name"]),
      description: blank(params["description"]),
      rate_requests: rate_requests,
      rate_per_seconds: rate_requests && blank(params["rate_per_seconds"]),
      rate_burst: rate_requests && blank(params["rate_burst"]),
      quota_requests: quota_requests,
      quota_period: quota_requests && period(params["quota_period"])
    }
  end

  defp period(value) when value in ["day", "month"], do: String.to_existing_atom(value)
  defp period(_other), do: nil

  defp blank(value) do
    case trim(value) do
      "" -> nil
      text -> text
    end
  end

  defp trim(value), do: value |> to_string() |> String.trim()

  defp delimit(n) when is_integer(n) do
    n
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
    |> String.reverse()
  end

  defp delimit(other), do: to_string(other)

  # Without the licence the policy that refuses a save is the one on a
  # loosening edit; its breakdown is no message for the form.
  defp save_error(%Ash.Error.Forbidden{}, false),
    do: "Letting callers send more needs the client auth licence: raise no limit and remove none"

  defp save_error(error, _licensed), do: format_ash_error(error)

  defp format_ash_error(%Ash.Error.Forbidden{}),
    do: "You don't have permission to perform this action"

  defp format_ash_error(%Ash.Error.Invalid{} = error),
    do: Enum.map_join(error.errors, ", ", &error_message/1)

  defp format_ash_error(error) when is_binary(error), do: error
  defp format_ash_error(error), do: inspect(error)

  defp error_message(err) when is_exception(err) do
    message = Exception.message(err)

    case err do
      %{field: field} when not is_nil(field) and field != :id -> "#{field}: #{message}"
      _ -> message
    end
  end

  defp error_message(%{message: message}) when is_binary(message), do: message
  defp error_message(err), do: inspect(err)
end
