defmodule AlterneraProxyWeb.TenantShow.TrustedIssuersTab do
  @moduledoc """
  LiveComponent for the tenant's trusted issuers
  (`AlterneraProxy.Accounts.TrustedIssuer`): the identity providers whose
  tokens a reverse site may sign callers in with. An issuer is one of two
  kinds, picked in the form with a segmented control:

  * Key set (JWT), `:jwt` — the token is a JWT the proxy verifies alone
    against the provider's key set at `jwks_url`;
  * Introspection, `:introspection` — the proxy asks the provider's
    introspection endpoint (`introspection_url`) about each token,
    authenticating there with the client id and secret of one of the
    tenant's auth profiles (`introspection_auth_profile_id`; the form offers
    those with a client id), and keeps an active answer for
    `introspection_cache_s` seconds.

  The form shows only the fields of the picked kind; a save sends nil for
  the other kind's URL, so switching kind clears it.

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
  alias AlterneraProxy.Testing.AuthProfile
  alias AlterneraProxyWeb.TenantShow.{CallerUsage, UsagePlansTab}

  @kind_options [{"jwt", "Key set (JWT)"}, {"introspection", "Introspection"}]
  @kinds Enum.map(@kind_options, &elem(&1, 0))

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:issuers, [])
     |> assign(:issuers_by_id, %{})
     |> assign(:usage_plans, [])
     |> assign(:auth_profiles, [])
     |> assign(:show_issuer_modal, false)
     |> assign(:editing_issuer, nil)
     |> assign(:issuer_form, default_form())
     |> assign(:issuer_form_error, nil)
     |> assign(:list_error, nil)
     |> assign(:subjects_issuer, nil)
     |> assign(:subjects_plan, nil)
     |> assign(:subjects, nil)
     |> assign(:can_reset_usage, false)}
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
        socket
        |> assign(:tenant_id, tenant.id)
        |> reload_issuers()
        |> reload_usage_plans()
        |> reload_auth_profiles()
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

  # Unmapped callers (spec 068 S6): the issuer's most active unmapped
  # subjects, read when the modal opens, since each read goes to the
  # database and asks every node.
  def handle_event("show_subjects", %{"id" => id}, socket) do
    case find_issuer(socket, id) do
      {:ok, issuer} ->
        %{tenant_id: tenant_id, current_user: current_user} = socket.assigns

        {:noreply,
         socket
         |> assign(:subjects_issuer, issuer)
         |> assign(
           :subjects_plan,
           CallerUsage.get_plan(tenant_id, issuer.unmapped_usage_plan_id, current_user)
         )
         |> assign(:can_reset_usage, CallerUsage.can_reset?(current_user, tenant_id))
         |> load_subjects()}

      {:error, message} ->
        Logger.warning("Trusted issuer not found for its unmapped callers: #{id}")
        notify_parent({:error, message})
        {:noreply, socket}
    end
  end

  def handle_event("hide_subjects", _params, socket) do
    {:noreply, socket |> assign(:subjects_issuer, nil) |> assign(:subjects, nil)}
  end

  def handle_event("reset_subject", %{"caller-key" => key}, socket) do
    %{tenant_id: tenant_id, current_user: current_user, subjects_issuer: issuer} =
      socket.assigns

    cond do
      issuer == nil or not String.starts_with?(key, "subject:" <> issuer.id <> ":") ->
        Logger.warning(
          "Refused to reset #{inspect(key)} in tenant #{tenant_id}: not an unmapped subject of the open issuer"
        )

        {:noreply, socket}

      not CallerUsage.can_reset?(current_user, tenant_id) ->
        Logger.warning(
          "Refused to reset the usage of #{key} in tenant #{tenant_id}: not a tenant admin"
        )

        notify_parent({:error, "Only a tenant admin may reset a caller's usage"})
        {:noreply, socket}

      true ->
        case CallerUsage.reset(tenant_id, key) do
          :ok ->
            subject = String.replace_prefix(key, "subject:" <> issuer.id <> ":", "")
            notify_parent({:success, "Usage of #{subject} reset"})
            {:noreply, load_subjects(socket)}

          {:error, message} ->
            notify_parent({:error, message})
            {:noreply, socket}
        end
    end
  end

  def handle_event("hide_issuer_modal", _params, socket) do
    {:noreply, assign(socket, :show_issuer_modal, false)}
  end

  def handle_event("update_issuer_form", %{"issuer_form" => params}, socket) do
    {:noreply, assign(socket, :issuer_form, Map.merge(socket.assigns.issuer_form, params))}
  end

  # The segmented kind control is buttons, not inputs; the choice reaches
  # the form through its hidden issuer_form[kind] field.
  def handle_event("set_kind", %{"kind" => kind}, socket) when kind in @kinds do
    if socket.assigns.client_auth_licensed do
      {:noreply, assign(socket, :issuer_form, Map.put(socket.assigns.issuer_form, "kind", kind))}
    else
      Logger.warning(
        "Refused a trusted issuer kind change for tenant #{socket.assigns.tenant_id}: :client_auth not licensed"
      )

      {:noreply, socket}
    end
  end

  def handle_event("set_kind", params, socket) do
    Logger.warning("Ignored unknown trusted issuer kind: #{inspect(params)}")
    {:noreply, socket}
  end

  def handle_event("save_issuer", %{"issuer_form" => params}, socket) do
    licensed = socket.assigns.client_auth_licensed

    attrs =
      issuer_attrs(params, licensed, socket.assigns.usage_plans, socket.assigns.auth_profiles)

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

  def kind_options, do: @kind_options

  @doc "The list's short label for an issuer's kind."
  def kind_label(:introspection), do: "Introspection"
  def kind_label(_jwt), do: "JWT"

  @doc "The auth profiles the form offers for introspection, as select options."
  def auth_profile_options(profiles), do: Enum.map(profiles, &{&1.id, &1.name})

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

  defp load_subjects(socket) do
    %{tenant_id: tenant_id, subjects_issuer: issuer, subjects_plan: plan} = socket.assigns
    assign(socket, :subjects, CallerUsage.issuer_subjects(tenant_id, issuer.id, plan))
  end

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

  # Introspection authenticates with a client id and secret, so only the
  # profiles that carry a client id are offered.
  defp reload_auth_profiles(socket) do
    tenant_id = socket.assigns.tenant_id

    profiles =
      case Ash.read(AuthProfile |> Ash.Query.sort(name: :asc),
             actor: socket.assigns.current_user,
             tenant: tenant_id
           ) do
        {:ok, profiles} ->
          Enum.filter(profiles, &(is_binary(&1.client_id) and &1.client_id != ""))

        {:error, error} ->
          Logger.error("Failed to load auth profiles for tenant #{tenant_id}: #{inspect(error)}")
          []
      end

    assign(socket, :auth_profiles, profiles)
  end

  defp default_form do
    %{
      "name" => "",
      "issuer" => "",
      "kind" => "jwt",
      "jwks_url" => "",
      "introspection_url" => "",
      "introspection_auth_profile_id" => "",
      "introspection_cache_s" => "30",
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
      "kind" => to_string(issuer.kind),
      "jwks_url" => issuer.jwks_url || "",
      "introspection_url" => issuer.introspection_url || "",
      "introspection_auth_profile_id" => issuer.introspection_auth_profile_id || "",
      "introspection_cache_s" => to_string(issuer.introspection_cache_s),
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
  defp issuer_attrs(params, false, _plans, _profiles), do: %{name: trim(params["name"])}

  defp issuer_attrs(params, true, plans, profiles) do
    params
    |> common_attrs(plans)
    |> Map.merge(kind_attrs(params, profiles))
  end

  # Only the picked kind's fields are sent; the other kind's URL is cleared.
  defp kind_attrs(%{"kind" => "introspection"} = params, profiles) do
    %{
      kind: :introspection,
      jwks_url: nil,
      introspection_url: params["introspection_url"] |> trim() |> blank_to_nil(),
      introspection_auth_profile_id:
        known_profile_id(params["introspection_auth_profile_id"], profiles),
      introspection_cache_s: parse_cache_s(params["introspection_cache_s"])
    }
  end

  defp kind_attrs(params, _profiles) do
    %{
      kind: :jwt,
      jwks_url: params["jwks_url"] |> trim() |> blank_to_nil(),
      introspection_url: nil,
      introspection_auth_profile_id: nil
    }
  end

  defp known_profile_id(id, profiles) when is_binary(id) and id != "" do
    if Enum.any?(profiles, &(&1.id == id)), do: id, else: nil
  end

  defp known_profile_id(_id, _profiles), do: nil

  # A value that is not a whole number is passed on as given, so the
  # resource's own message reports it.
  defp parse_cache_s(value) do
    case value |> trim() |> Integer.parse() do
      {seconds, ""} -> seconds
      _ -> value |> trim() |> blank_to_nil() || 30
    end
  end

  defp common_attrs(params, plans) do
    %{
      name: trim(params["name"]),
      issuer: trim(params["issuer"]),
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
