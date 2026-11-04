defmodule AlterneraProxyWeb.TenantShow.TrustedIssuersTab do
  @moduledoc """
  LiveComponent for the tenant's trusted issuers
  (`AlterneraProxy.Accounts.TrustedIssuer`): the identity providers whose
  tokens (JWTs) a reverse site may sign callers in with.

  Rendered as a section of the Reverse Sites tab, below the site list and
  the server certificates: an issuer is only useful named by a site
  (`ReverseSite.trusted_issuer_ids`). On every successful write the parent
  LiveView `send_update`s `ReverseSitesTab` so the site form's issuer list
  stays in step. `UsagePlansTab` has the parent ask for a reload of the
  plans the form offers for unmapped callers (`reload_usage_plans`).

  Licensing: creating an issuer, or changing what it trusts, needs the
  `client_auth` licence. Without it the list still shows, an issuer can be
  renamed, turned off or on and deleted, and New / the trust fields are
  disabled with a notice, so a lapsed install can still stop trusting one.
  The resource policy is the gate; this only keeps the form honest.
  """

  use AlterneraProxyWeb, :live_component
  require Logger

  alias AlterneraProxy.Accounts.TrustedIssuer
  alias AlterneraProxyWeb.TenantShow.UsagePlansTab

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:issuers, [])
     |> assign(:issuers_by_id, %{})
     |> assign(:usage_plans, [])
     |> assign(:show_issuer_modal, false)
     |> assign(:editing_issuer, nil)
     |> assign(:issuer_form, default_form())
     |> assign(:issuer_form_error, nil)
     |> assign(:list_error, nil)}
  end

  @impl true
  # Usage plans are managed in a sibling section (`UsagePlansTab`): the
  # form's plan list follows it.
  def update(%{reload_usage_plans: true}, socket) do
    {:ok, reload_usage_plans(socket)}
  end

  def update(%{tenant: tenant, current_user: current_user}, socket) do
    socket =
      socket
      |> assign(:current_user, current_user)
      |> assign(:client_auth_licensed, AlterneraProxy.Licensing.feature_enabled?(:client_auth))

    socket =
      if Map.get(socket.assigns, :tenant_id) != tenant.id do
        socket |> assign(:tenant_id, tenant.id) |> reload_issuers() |> reload_usage_plans()
      else
        socket
      end

    {:ok, socket}
  end

  @impl true
  def handle_event("new_issuer", _params, socket) do
    if socket.assigns.client_auth_licensed do
      {:noreply,
       socket
       |> assign(:show_issuer_modal, true)
       |> assign(:editing_issuer, nil)
       |> assign(:issuer_form, default_form())
       |> assign(:issuer_form_error, nil)}
    else
      Logger.warning(
        "Refused a new trusted issuer for tenant #{socket.assigns.tenant_id}: :client_auth not licensed"
      )

      notify_parent({:error, "Trusting an issuer needs the client auth licence"})
      {:noreply, socket}
    end
  end

  def handle_event("edit_issuer", %{"id" => id}, socket) do
    case Map.get(socket.assigns.issuers_by_id, id) do
      nil ->
        Logger.warning("Trusted issuer not found for edit: #{id}")
        notify_parent({:error, "Trusted issuer not found"})
        {:noreply, socket}

      issuer ->
        {:noreply,
         socket
         |> assign(:show_issuer_modal, true)
         |> assign(:editing_issuer, issuer)
         |> assign(:issuer_form, issuer_to_form(issuer))
         |> assign(:issuer_form_error, nil)}
    end
  end

  def handle_event("hide_issuer_modal", _params, socket) do
    {:noreply, assign(socket, :show_issuer_modal, false)}
  end

  def handle_event("update_issuer_form", %{"issuer_form" => params}, socket) do
    {:noreply, assign(socket, :issuer_form, Map.merge(socket.assigns.issuer_form, params))}
  end

  def handle_event("save_issuer", %{"issuer_form" => params}, socket) do
    licensed = socket.assigns.client_auth_licensed
    attrs = issuer_attrs(params, licensed, socket.assigns.usage_plans)

    case socket.assigns.editing_issuer do
      nil when not licensed ->
        Logger.warning(
          "Refused a new trusted issuer for tenant #{socket.assigns.tenant_id}: :client_auth not licensed"
        )

        {:noreply,
         assign(socket, :issuer_form_error, "Trusting an issuer needs the client auth licence")}

      nil ->
        write(
          socket,
          params,
          fn ->
            TrustedIssuer.create(Map.put(attrs, :tenant_id, socket.assigns.tenant_id),
              actor: socket.assigns.current_user,
              tenant: socket.assigns.tenant_id
            )
          end,
          "Trusted issuer created"
        )

      issuer ->
        write(
          socket,
          params,
          fn ->
            TrustedIssuer.update(issuer, attrs,
              actor: socket.assigns.current_user,
              tenant: socket.assigns.tenant_id
            )
          end,
          "Trusted issuer updated"
        )
    end
  end

  # Turning an issuer off or on never needs the licence.
  def handle_event("toggle_issuer", %{"id" => id}, socket) do
    with {:ok, issuer} <- find_issuer(socket, id),
         {:ok, _updated} <-
           TrustedIssuer.update(issuer, %{active: !issuer.active},
             actor: socket.assigns.current_user,
             tenant: socket.assigns.tenant_id
           ) do
      notify_parent(
        {:success,
         if(issuer.active, do: "Trusted issuer turned off", else: "Trusted issuer turned on")}
      )

      {:noreply, socket |> assign(:list_error, nil) |> reload_issuers()}
    else
      {:error, error} ->
        Logger.error("Failed to turn trusted issuer #{id} on or off: #{inspect(error)}")
        {:noreply, assign(socket, :list_error, format_ash_error(error))}
    end
  end

  def handle_event("delete_issuer", %{"id" => id}, socket) do
    with {:ok, issuer} <- find_issuer(socket, id),
         :ok <-
           TrustedIssuer.destroy(issuer,
             actor: socket.assigns.current_user,
             tenant: socket.assigns.tenant_id
           ) do
      notify_parent({:success, "Trusted issuer deleted"})
      {:noreply, socket |> assign(:list_error, nil) |> reload_issuers()}
    else
      {:error, error} ->
        Logger.error("Failed to delete trusted issuer #{id}: #{inspect(error)}")
        {:noreply, assign(socket, :list_error, format_ash_error(error))}
    end
  end

  # Render helpers

  def audiences_text(audiences) when is_list(audiences), do: Enum.join(audiences, ", ")
  def audiences_text(_none), do: ""

  @doc "The list's note for an issuer that signs in unmapped subjects, with their plan."
  def unmapped_text(plans, issuer) do
    case UsagePlansTab.plan_name(plans, issuer.unmapped_usage_plan_id) do
      nil -> "Signs in unmapped subjects"
      plan -> "Signs in unmapped subjects, plan #{plan}"
    end
  end

  # Private helpers

  defp write(socket, params, fun, success) do
    case fun.() do
      {:ok, _issuer} ->
        notify_parent({:success, success})

        {:noreply,
         socket
         |> assign(:show_issuer_modal, false)
         |> assign(:issuer_form_error, nil)
         |> reload_issuers()}

      {:error, error} ->
        Logger.error(
          "Failed to save a trusted issuer for tenant #{socket.assigns.tenant_id}: #{inspect(error)}"
        )

        {:noreply,
         socket
         |> assign(:issuer_form, Map.merge(socket.assigns.issuer_form, params))
         |> assign(:issuer_form_error, format_ash_error(error))}
    end
  end

  defp notify_parent(msg), do: send(self(), {:trusted_issuers_tab_notify, msg})

  defp find_issuer(socket, id) do
    case Map.get(socket.assigns.issuers_by_id, id) do
      nil -> {:error, "Trusted issuer not found"}
      issuer -> {:ok, issuer}
    end
  end

  defp reload_issuers(socket) do
    tenant_id = socket.assigns.tenant_id

    issuers =
      case Ash.read(TrustedIssuer |> Ash.Query.sort(name: :asc),
             actor: socket.assigns.current_user,
             tenant: tenant_id
           ) do
        {:ok, issuers} ->
          issuers

        {:error, error} ->
          Logger.error(
            "Failed to load trusted issuers for tenant #{tenant_id}: #{inspect(error)}"
          )

          []
      end

    socket
    |> assign(:issuers, issuers)
    |> assign(:issuers_by_id, Map.new(issuers, &{&1.id, &1}))
  end

  defp reload_usage_plans(socket) do
    assign(
      socket,
      :usage_plans,
      UsagePlansTab.load_plans(socket.assigns.tenant_id, socket.assigns.current_user)
    )
  end

  defp default_form do
    %{
      "name" => "",
      "issuer" => "",
      "jwks_url" => "",
      "audiences" => "",
      "subject_claim" => "sub",
      "scope_claim" => "scope",
      "groups_claim" => "",
      "accept_unmapped_subjects" => "false",
      "unmapped_usage_plan_id" => ""
    }
  end

  defp issuer_to_form(issuer) do
    %{
      "name" => issuer.name,
      "issuer" => issuer.issuer,
      "jwks_url" => issuer.jwks_url,
      "audiences" => audiences_text(issuer.audiences),
      "subject_claim" => issuer.subject_claim,
      "scope_claim" => issuer.scope_claim,
      "groups_claim" => issuer.groups_claim || "",
      "accept_unmapped_subjects" => to_string(issuer.accept_unmapped_subjects),
      "unmapped_usage_plan_id" => issuer.unmapped_usage_plan_id || ""
    }
  end

  # Without the licence only the name is sent: the trust fields are disabled
  # in the form, and the policy refuses a change to them.
  defp issuer_attrs(params, false, _plans), do: %{name: trim(params["name"])}

  defp issuer_attrs(params, true, plans) do
    %{
      name: trim(params["name"]),
      issuer: trim(params["issuer"]),
      jwks_url: trim(params["jwks_url"]),
      audiences: parse_audiences(params["audiences"]),
      subject_claim: trim(params["subject_claim"]),
      scope_claim: trim(params["scope_claim"]),
      groups_claim: params["groups_claim"] |> trim() |> blank_to_nil(),
      accept_unmapped_subjects: params["accept_unmapped_subjects"] == "true",
      unmapped_usage_plan_id: UsagePlansTab.known_plan_id(params["unmapped_usage_plan_id"], plans)
    }
  end

  defp parse_audiences(text) do
    text
    |> to_string()
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp trim(value), do: value |> to_string() |> String.trim()

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value

  defp format_ash_error(%Ash.Error.Forbidden{errors: [_ | _] = errors}),
    do: Enum.map_join(errors, ", ", &error_message/1)

  defp format_ash_error(%Ash.Error.Forbidden{}),
    do: "You don't have permission to perform this action"

  defp format_ash_error(%Ash.Error.Invalid{} = error),
    do: Enum.map_join(error.errors, ", ", &error_message/1)

  defp format_ash_error(error) when is_binary(error), do: error
  defp format_ash_error(error), do: inspect(error)

  defp error_message(err) when is_exception(err) do
    message = Exception.message(err)

    case err do
      %{field: field} when not is_nil(field) -> "#{field}: #{message}"
      _ -> message
    end
  end

  defp error_message(%{message: message}) when is_binary(message), do: message
  defp error_message(err), do: inspect(err)
end
