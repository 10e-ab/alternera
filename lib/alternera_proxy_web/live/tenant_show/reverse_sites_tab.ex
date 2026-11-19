defmodule AlterneraProxyWeb.TenantShow.ReverseSitesTab do
  @moduledoc """
  LiveComponent for managing reverse-proxy sites in the tenant page
  (026-reverse-proxy-support, T030). Tenant admins map public hostnames to a
  single upstream target, or to no upstream at all (an answer-only site,
  whose pipelines answer every request), toggle serving per site, and
  control the
  tenant-level reverse-proxy master switch (`:update_reverse_proxy`).

  License gating (FR-030): the parent hides the tab and its body while the
  `:reverse_proxy` licensed feature is off; every write handler still checks
  the gate itself, so a stale page cannot write after the licence lapses.
  """

  use AlterneraProxyWeb, :live_component
  require Logger

  import AlterneraProxyWeb.Components.EnabledSwitch, only: [enabled_switch: 1]

  alias AlterneraProxy.Settings.Defaults
  alias AlterneraProxyWeb.Live.Shared.Pagination
  alias AlterneraProxyWeb.TenantShow.{CallerUsage, ReverseSiteForm, UsagePlansTab}
  alias AlterneraProxyWeb.Workbench
  alias AlterneraProxyWeb.Workbench.ReverseSiteItem

  @scheme_options [{"http", "HTTP"}, {"https", "HTTPS"}]

  @host_header_policy_options [
    {"preserve", "Preserve inbound Host header"},
    {"rewrite", "Rewrite Host to upstream host"}
  ]

  @client_certificate_options [
    {"off", "Off"},
    {"optional", "Optional"},
    {"required", "Required"}
  ]

  @sign_in_options [{"open", "Open"}, {"optional", "Optional"}, {"required", "Required"}]
  @sign_in_modes Enum.map(@sign_in_options, &elem(&1, 0))

  @sign_in_method_options [
    {"api_key", "API key"},
    {"jwt", "Token from a trusted issuer (JWT or introspection)"},
    {"tenant_token", "Token from this tenant's token endpoint"},
    {"client_certificate", "Client certificate"},
    {"client_address", "Client address"}
  ]

  @impl true
  def mount(socket) do
    socket =
      socket
      |> assign(:sites_by_id, %{})
      |> assign(:site_count, 0)
      |> assign(:cert_names, %{})
      |> assign(:server_certificates, [])
      |> assign(:trusted_issuers, [])
      |> assign(:usage_plans, [])
      |> assign(:show_site_modal, false)
      |> assign(:editing_site, nil)
      |> assign(:site_form, ReverseSiteForm.default_form())
      |> assign(:site_form_error, nil)
      |> assign(:list_error, nil)
      |> assign(:master_switch_error, nil)
      |> assign(:all_sites, [])
      |> assign(:refused_site, nil)
      |> assign(:refused_callers, [])
      |> Pagination.assign_page(:sites, [], 1)

    {:ok, socket}
  end

  @impl true
  # Server certificates are managed in a sibling section of this same tab, so
  # the site form's certificate dropdown has to be refreshed when one is
  # uploaded, generated or deleted (the tenant-scoped clause below only reloads
  # on a tenant change).
  def update(%{reload_certificates: true}, socket) do
    {:ok, reload_certificates(socket)}
  end

  # Trusted issuers are managed in a sibling section too
  # (`TrustedIssuersTab`): the site form's issuer list follows it.
  def update(%{reload_trusted_issuers: true}, socket) do
    {:ok, reload_trusted_issuers(socket)}
  end

  # And usage plans (`UsagePlansTab`): the plan selects follow them.
  def update(%{reload_usage_plans: true}, socket) do
    {:ok, reload_usage_plans(socket)}
  end

  # A site saved, switched or deleted in the Workbench (`ReverseSiteItem`).
  def update(%{reload_sites: true}, socket) do
    {:ok, reload_sites(socket)}
  end

  def update(%{tenant: tenant, current_user: current_user} = _assigns, socket) do
    socket =
      socket
      |> assign(:current_user, current_user)
      |> assign(:workbench?, Workbench.enabled?())
      |> assign(:licensed, AlterneraProxy.Licensing.feature_enabled?(:reverse_proxy))
      |> assign(:client_auth_licensed, AlterneraProxy.Licensing.feature_enabled?(:client_auth))

    # The switch and the cap follow whatever tenant the parent holds, so a
    # save on the Configuration tab shows here without a remount; the lists
    # reload only on a tenant change.
    socket =
      socket
      |> assign(:tenant_record, tenant)
      |> assign(:reverse_proxy_enabled, tenant.reverse_proxy_enabled)
      |> assign(:max_reverse_sites, tenant.max_reverse_sites)

    socket =
      if Map.get(socket.assigns, :tenant_id) != tenant.id do
        socket
        |> assign(:tenant_id, tenant.id)
        |> reload_certificates()
        |> reload_trusted_issuers()
        |> reload_usage_plans()
        |> reload_sites()
      else
        socket
      end

    {:ok, socket}
  end

  @impl true
  # Refused callers (spec 068 S6): the callers refused most at the site in
  # the last hour, read when the modal opens, since the read asks every node.
  # Reading is not a write, so it is not gated on the licence.
  def handle_event("show_refused", %{"id" => id}, socket) do
    case find_site(socket, id) do
      nil ->
        Logger.warning("Reverse site not found for its refused callers: #{id}")
        notify_parent({:error, "Reverse site not found"})
        {:noreply, socket}

      site ->
        %{tenant_id: tenant_id, current_user: current_user} = socket.assigns

        {:noreply,
         socket
         |> assign(:refused_site, site)
         |> assign(:refused_callers, CallerUsage.most_refused(tenant_id, site.id, current_user))}
    end
  end

  def handle_event("hide_refused", _params, socket) do
    {:noreply, socket |> assign(:refused_site, nil) |> assign(:refused_callers, [])}
  end

  def handle_event("sites_page", %{"page" => page}, socket) do
    {:noreply,
     Pagination.assign_page(
       socket,
       :sites,
       socket.assigns.all_sites,
       Pagination.parse_page(page)
     )}
  end

  # The master switch is a write like any other on this tab, and the one a
  # stale page is most likely to still have on screen after the licence
  # lapses — so it takes the same gate as the site handlers below.
  def handle_event("toggle_reverse_proxy", _params, socket) do
    guard_licensed(socket, fn ->
      tenant = socket.assigns.tenant_record
      new_value = !socket.assigns.reverse_proxy_enabled

      case tenant
           |> Ash.Changeset.for_update(:update_reverse_proxy, %{reverse_proxy_enabled: new_value},
             actor: socket.assigns.current_user
           )
           |> Ash.update() do
        {:ok, updated_tenant} ->
          socket =
            socket
            |> assign(:tenant_record, updated_tenant)
            |> assign(:reverse_proxy_enabled, updated_tenant.reverse_proxy_enabled)
            |> assign(:max_reverse_sites, updated_tenant.max_reverse_sites)
            |> assign(:master_switch_error, nil)

          state = if updated_tenant.reverse_proxy_enabled, do: "enabled", else: "disabled"
          # The parent re-sends its tenant on every render; hand it the fresh
          # row or the next render would put the old switch state back.
          notify_parent({:tenant_updated, updated_tenant})
          notify_parent({:success, "Reverse proxy #{state} for this tenant"})
          {:noreply, socket}

        {:error, error} ->
          Logger.error(
            "Failed to update reverse_proxy_enabled for tenant #{tenant.id}: #{inspect(error)}"
          )

          {:noreply, assign(socket, :master_switch_error, format_ash_error(error))}
      end
    end)
  end

  # With the Workbench on, a site is edited in a Workbench tab
  # (`Workbench.ReverseSiteItem`) instead of the modal, which stays for a
  # Workbench switched off. The key names this page's tenant, so the
  # Workbench keeps its own (`tenant: :key`).
  def handle_event("show_create_site_modal", _params, %{assigns: %{workbench?: true}} = socket) do
    guard_licensed(socket, fn -> {:noreply, open_editor(socket, :new)} end)
  end

  def handle_event("edit_site", %{"id" => id}, %{assigns: %{workbench?: true}} = socket) do
    guard_licensed(socket, fn ->
      case find_site(socket, id) do
        nil ->
          Logger.warning("Reverse site not found for edit: #{id}")
          notify_parent({:error, "Reverse site not found"})
          {:noreply, socket}

        site ->
          {:noreply, open_editor(socket, site.id)}
      end
    end)
  end

  def handle_event("show_create_site_modal", _params, socket) do
    guard_licensed(socket, fn ->
      socket =
        socket
        |> assign(:show_site_modal, true)
        |> assign(:editing_site, nil)
        |> assign(:site_form, ReverseSiteForm.default_form())
        |> assign(:site_form_error, nil)

      {:noreply, socket}
    end)
  end

  def handle_event("edit_site", %{"id" => id}, socket) do
    guard_licensed(socket, fn ->
      case find_site(socket, id) do
        nil ->
          Logger.warning("Reverse site not found for edit: #{id}")
          notify_parent({:error, "Reverse site not found"})
          {:noreply, socket}

        site ->
          socket =
            socket
            |> assign(:show_site_modal, true)
            |> assign(:editing_site, site)
            |> assign(:site_form, ReverseSiteForm.form_for(site))
            |> assign(:site_form_error, nil)

          {:noreply, socket}
      end
    end)
  end

  def handle_event("hide_site_modal", _params, socket) do
    {:noreply, assign(socket, :show_site_modal, false)}
  end

  def handle_event("update_site_form", %{"site_form" => params}, socket) do
    {:noreply, assign(socket, :site_form, params)}
  end

  # The segmented Sign-in control is buttons, not inputs; the choice reaches
  # the form through its hidden site_form[sign_in] field.
  def handle_event("set_sign_in", %{"mode" => mode}, socket) when mode in @sign_in_modes do
    {:noreply, assign(socket, :site_form, Map.put(socket.assigns.site_form, "sign_in", mode))}
  end

  def handle_event("set_sign_in", params, socket) do
    Logger.warning("Ignored unknown reverse-site sign-in mode: #{inspect(params)}")
    {:noreply, socket}
  end

  def handle_event("save_site", %{"site_form" => params}, socket) do
    guard_licensed(socket, fn ->
      case ReverseSiteForm.attrs(params, socket.assigns) do
        {:error, message} ->
          Logger.warning(
            "Reverse site form refused for tenant #{socket.assigns.tenant_id}: #{message}"
          )

          {:noreply,
           socket
           |> assign(:site_form, params)
           |> assign(:site_form_error, message)}

        {:ok, attrs} ->
          case socket.assigns.editing_site do
            nil -> create_site(attrs, socket)
            site -> update_site(site, attrs, socket)
          end
      end
    end)
  end

  def handle_event("toggle_site", %{"id" => id}, socket) do
    guard_licensed(socket, fn ->
      case find_site(socket, id) do
        nil ->
          Logger.warning("Reverse site not found for toggle: #{id}")
          notify_parent({:error, "Reverse site not found"})
          {:noreply, socket}

        site ->
          case ReverseSiteForm.set_enabled(
                 site.id,
                 not site.enabled,
                 socket.assigns.tenant_id,
                 socket.assigns.current_user
               ) do
            {:ok, _updated} ->
              label = if site.enabled, do: "disabled", else: "enabled"
              socket = socket |> assign(:list_error, nil) |> reload_sites()
              notify_parent({:success, "Reverse site #{label}"})
              {:noreply, socket}

            {:error, error} ->
              Logger.error("Failed to switch reverse site #{id} on or off: #{inspect(error)}")
              {:noreply, assign(socket, :list_error, format_ash_error(error))}
          end
      end
    end)
  end

  def handle_event("delete_site", %{"id" => id}, socket) do
    guard_licensed(socket, fn ->
      case find_site(socket, id) do
        nil ->
          Logger.warning("Reverse site not found for delete: #{id}")
          notify_parent({:error, "Reverse site not found"})
          {:noreply, socket}

        site ->
          case ReverseSiteForm.delete(
                 site,
                 socket.assigns.tenant_id,
                 socket.assigns.current_user
               ) do
            :ok ->
              socket = socket |> assign(:list_error, nil) |> reload_sites()
              notify_parent({:success, "Reverse site deleted"})
              {:noreply, socket}

            {:error, error} ->
              Logger.error("Failed to delete reverse site #{id}: #{inspect(error)}")
              {:noreply, assign(socket, :list_error, format_ash_error(error))}
          end
      end
    end)
  end

  # Render helpers (public so the .heex template can call them)

  def scheme_options, do: @scheme_options
  def host_header_policy_options, do: @host_header_policy_options
  def client_certificate_options, do: @client_certificate_options

  @doc "The help under a site form's Upstream connections box (this tab and the Workbench)."
  def upstream_pool_size_help do
    "HTTP/1.1 connections the proxy keeps to the upstream, in a pool of this site's own. " <>
      "Requests beyond it wait for a free connection. Empty means " <>
      "#{Defaults.reverse_site_upstream_pool_size()}. After a burst, this many can stay open " <>
      "until the upstream closes them, so keep it within what the upstream accepts."
  end

  @doc "The help under a site form's Upstream HTTP/2 connections box (this tab and the Workbench)."
  def upstream_http2_connections_help do
    "HTTP/2 connections the proxy opens to the upstream for this site, when the upstream " <>
      "speaks HTTP/2. Each carries many requests at once, so a few are usually enough; at " <>
      "the limit new requests share the least-loaded one. Empty means the tenant's " <>
      "Connections per host."
  end

  # The badge beside a site's hostnames when it asks clients for a
  # certificate; a site with client certificates off shows none.
  def client_certificate_label(:required), do: "mTLS required"
  def client_certificate_label(:optional), do: "mTLS optional"

  def sign_in_options, do: @sign_in_options
  def sign_in_method_options, do: @sign_in_method_options

  # The one line under the Sign-in control, describing the chosen mode.
  def sign_in_help("optional"),
    do:
      "A caller may sign in; a request that brings no credentials goes on anonymous. Credentials that do not sign in are refused with 401."

  def sign_in_help("required"),
    do: "Every request must sign in; any other is refused with 401."

  def sign_in_help(_open),
    do: "The site does not sign callers in. Credentials a caller sends go on untouched."

  @doc "The site's sign-in methods in words, for the list badge and the read-only notice."
  def sign_in_methods_label(methods) do
    labels = Map.new(@sign_in_method_options)

    methods
    |> List.wrap()
    |> Enum.map_join(", ", &Map.get(labels, to_string(&1), to_string(&1)))
  end

  @doc "Whether the form has `method` ticked."
  def method_checked?(form, method), do: method in List.wrap(form["sign_in_methods"])

  def upstream_label(%{upstream_host: nil}), do: "No upstream (pipelines answer)"

  def upstream_label(site) do
    "#{site.upstream_scheme}://#{site.upstream_host}:#{site.upstream_port}"
  end

  # The secondary line under a capped site's hostnames. Only called for a
  # site that has a cap; a site without one renders no line at all.
  def connection_cap_label(1), do: "max 1 connection"
  def connection_cap_label(cap) when is_integer(cap), do: "max #{cap} connections"

  def certificate_label(nil, _cert_names), do: "None"

  def certificate_label(cert_id, cert_names) do
    Map.get(cert_names, cert_id, "Unknown certificate")
  end

  # Private helpers

  defp notify_parent(msg) do
    send(self(), {:reverse_sites_tab_notify, msg})
  end

  defp guard_licensed(socket, fun) do
    if socket.assigns.licensed do
      fun.()
    else
      Logger.warning(
        "Refused reverse-site write for tenant #{socket.assigns.tenant_id}: :reverse_proxy feature not licensed"
      )

      notify_parent({:error, "The reverse proxy feature is not licensed for this installation"})

      {:noreply, socket}
    end
  end

  defp find_site(socket, id), do: Map.get(socket.assigns.sites_by_id, id)

  defp open_editor(socket, site_id) do
    key = ReverseSiteItem.key(socket.assigns.tenant_id, site_id)
    Workbench.open_or_queue(socket, key, tenant: :key)
  end

  defp create_site(attrs, socket) do
    tenant_id = socket.assigns.tenant_id

    case ReverseSiteForm.create(attrs, tenant_id, socket.assigns.current_user) do
      {:ok, _site} ->
        socket =
          socket
          |> assign(:show_site_modal, false)
          |> reload_sites()

        notify_parent({:success, "Reverse site created"})
        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to create reverse site for tenant #{tenant_id}: #{inspect(error)}")
        {:noreply, assign(socket, :site_form_error, format_ash_error(error))}
    end
  end

  defp update_site(site, attrs, socket) do
    case ReverseSiteForm.update(
           site.id,
           attrs,
           socket.assigns.tenant_id,
           socket.assigns.current_user
         ) do
      {:ok, _updated} ->
        socket =
          socket
          |> assign(:show_site_modal, false)
          |> reload_sites()

        notify_parent({:success, "Reverse site updated"})
        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to update reverse site #{site.id}: #{inspect(error)}")
        {:noreply, assign(socket, :site_form_error, format_ash_error(error))}
    end
  end

  defp reload_sites(socket) do
    sites = ReverseSiteForm.load_sites(socket.assigns.tenant_id, socket.assigns.current_user)

    socket
    |> assign(:sites_by_id, Map.new(sites, &{&1.id, &1}))
    |> assign(:site_count, length(sites))
    |> assign(:all_sites, sites)
    |> Pagination.assign_page(:sites, sites, socket.assigns.sites_page)
  end

  defp reload_certificates(socket) do
    certificates =
      ReverseSiteForm.load_certificates(socket.assigns.tenant_id, socket.assigns.current_user)

    socket
    |> assign(:server_certificates, certificates)
    |> assign(:cert_names, Map.new(certificates, &{&1.id, &1.name}))
  end

  defp reload_trusted_issuers(socket) do
    assign(
      socket,
      :trusted_issuers,
      ReverseSiteForm.load_trusted_issuers(socket.assigns.tenant_id, socket.assigns.current_user)
    )
  end

  defp reload_usage_plans(socket) do
    assign(
      socket,
      :usage_plans,
      UsagePlansTab.load_plans(socket.assigns.tenant_id, socket.assigns.current_user)
    )
  end

  defp format_ash_error(error), do: ReverseSiteForm.format_error(error)
end
