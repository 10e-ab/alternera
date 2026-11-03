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

  alias AlterneraProxy.Proxy.ReverseSite
  alias AlterneraProxy.SSL.ServerCertificate
  alias AlterneraProxyWeb.Live.Shared.Pagination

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

  @impl true
  def mount(socket) do
    socket =
      socket
      |> assign(:sites_by_id, %{})
      |> assign(:site_count, 0)
      |> assign(:cert_names, %{})
      |> assign(:server_certificates, [])
      |> assign(:show_site_modal, false)
      |> assign(:editing_site, nil)
      |> assign(:site_form, default_site_form())
      |> assign(:site_form_error, nil)
      |> assign(:list_error, nil)
      |> assign(:master_switch_error, nil)
      |> assign(:all_sites, [])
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

  def update(%{tenant: tenant, current_user: current_user} = _assigns, socket) do
    socket =
      socket
      |> assign(:current_user, current_user)
      |> assign(:licensed, AlterneraProxy.Licensing.feature_enabled?(:reverse_proxy))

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
        |> reload_sites()
      else
        socket
      end

    {:ok, socket}
  end

  @impl true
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

  def handle_event("show_create_site_modal", _params, socket) do
    guard_licensed(socket, fn ->
      socket =
        socket
        |> assign(:show_site_modal, true)
        |> assign(:editing_site, nil)
        |> assign(:site_form, default_site_form())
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
            |> assign(:site_form, site_to_form(site))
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

  def handle_event("save_site", %{"site_form" => params}, socket) do
    guard_licensed(socket, fn ->
      case parse_hostnames(params["hostnames"]) do
        [] ->
          {:noreply, assign(socket, :site_form_error, "At least one hostname is required")}

        hostnames ->
          case socket.assigns.editing_site do
            nil -> create_site(params, hostnames, socket)
            site -> update_site(site, params, hostnames, socket)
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
          action = if site.enabled, do: :disable, else: :enable

          case site
               |> Ash.Changeset.for_update(action, %{},
                 tenant: socket.assigns.tenant_id,
                 actor: socket.assigns.current_user
               )
               |> Ash.update() do
            {:ok, _updated} ->
              label = if site.enabled, do: "disabled", else: "enabled"
              socket = socket |> assign(:list_error, nil) |> reload_sites()
              notify_parent({:success, "Reverse site #{label}"})
              {:noreply, socket}

            {:error, error} ->
              Logger.error("Failed to #{action} reverse site #{id}: #{inspect(error)}")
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
          case Ash.destroy(site,
                 tenant: socket.assigns.tenant_id,
                 actor: socket.assigns.current_user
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

  # The badge beside a site's hostnames when it asks clients for a
  # certificate; a site with client certificates off shows none.
  def client_certificate_label(:required), do: "mTLS required"
  def client_certificate_label(:optional), do: "mTLS optional"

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

  defp create_site(params, hostnames, socket) do
    tenant_id = socket.assigns.tenant_id
    attrs = site_attrs(params, hostnames)

    case ReverseSite
         |> Ash.Changeset.for_create(:create, attrs,
           tenant: tenant_id,
           actor: socket.assigns.current_user
         )
         |> Ash.create() do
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

  defp update_site(site, params, hostnames, socket) do
    tenant_id = socket.assigns.tenant_id
    attrs = site_attrs(params, hostnames)

    case site
         |> Ash.Changeset.for_update(:update, attrs,
           tenant: tenant_id,
           actor: socket.assigns.current_user
         )
         |> Ash.update() do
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
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    query =
      ReverseSite
      |> Ash.Query.sort(inserted_at: :asc)
      |> Ash.Query.load(:hostnames)

    sites =
      case Ash.read(query, actor: current_user, tenant: tenant_id) do
        {:ok, sites} ->
          sites

        {:error, error} ->
          Logger.error("Failed to load reverse sites for tenant #{tenant_id}: #{inspect(error)}")
          []
      end

    socket
    |> assign(:sites_by_id, Map.new(sites, &{&1.id, &1}))
    |> assign(:site_count, length(sites))
    |> assign(:all_sites, sites)
    |> Pagination.assign_page(:sites, sites, socket.assigns.sites_page)
  end

  defp reload_certificates(socket) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    certificates =
      case Ash.read(ServerCertificate |> Ash.Query.sort(name: :asc),
             actor: current_user,
             tenant: tenant_id
           ) do
        {:ok, certs} ->
          certs

        {:error, error} ->
          Logger.error(
            "Failed to load server certificates for tenant #{tenant_id}: #{inspect(error)}"
          )

          []
      end

    socket
    |> assign(:server_certificates, certificates)
    |> assign(:cert_names, Map.new(certificates, &{&1.id, &1.name}))
  end

  defp default_site_form do
    %{
      "name" => "",
      "hostnames" => "",
      "answer_only" => "false",
      "upstream_scheme" => "http",
      "upstream_host" => "",
      "upstream_port" => "",
      "host_header_policy" => "preserve",
      "forward_headers" => "true",
      "send_traceparent" => "false",
      "send_request_start" => "false",
      "send_server_timing" => "false",
      "max_concurrent_connections" => "",
      "enabled" => "true",
      "server_certificate_id" => "",
      "client_certificate" => "off",
      "client_ca_pem" => ""
    }
  end

  defp site_to_form(site) do
    %{
      "name" => site.name || "",
      "hostnames" => Enum.join(site.hostnames || [], "\n"),
      "answer_only" => to_string(is_nil(site.upstream_host)),
      # An answer-only site has none; the scheme box still needs a choice
      # for when the box is unchecked.
      "upstream_scheme" => to_string(site.upstream_scheme || :http),
      "upstream_host" => site.upstream_host || "",
      "upstream_port" => to_string(site.upstream_port),
      "host_header_policy" => to_string(site.host_header_policy),
      "forward_headers" => to_string(site.forward_headers),
      "send_traceparent" => to_string(site.send_traceparent),
      "send_request_start" => to_string(site.send_request_start),
      "send_server_timing" => to_string(site.send_server_timing),
      # nil (no cap of the site's own) shows as an empty box.
      "max_concurrent_connections" => to_string(site.max_concurrent_connections),
      "enabled" => to_string(site.enabled),
      "server_certificate_id" => site.server_certificate_id || "",
      "client_certificate" => to_string(site.client_certificate),
      "client_ca_pem" => site.client_ca_pem || ""
    }
  end

  defp site_attrs(params, hostnames) do
    params
    |> upstream_attrs()
    |> Map.merge(%{
      name: params["name"],
      enabled: params["enabled"] == "true",
      host_header_policy: params["host_header_policy"],
      forward_headers: params["forward_headers"] == "true",
      send_traceparent: params["send_traceparent"] == "true",
      send_request_start: params["send_request_start"] == "true",
      send_server_timing: params["send_server_timing"] == "true",
      # An empty box is nil: no cap, and on an edit it clears a stored one.
      # Anything else goes to the resource as typed, which refuses what is
      # not an integer of 1 or more.
      max_concurrent_connections: blank_to_nil(params["max_concurrent_connections"]),
      server_certificate_id: blank_to_nil(params["server_certificate_id"]),
      hostnames: hostnames
    })
    |> Map.merge(client_certificate_attrs(params))
  end

  # "Off" sends no bundle, which also clears a stored one on an edit, the
  # way "No upstream" clears the upstream. The resource refuses another mode
  # without a server certificate or a readable bundle.
  defp client_certificate_attrs(%{"client_certificate" => mode} = params)
       when mode in ["optional", "required"] do
    %{client_certificate: mode, client_ca_pem: blank_to_nil(params["client_ca_pem"])}
  end

  defp client_certificate_attrs(_params), do: %{client_certificate: :off, client_ca_pem: nil}

  # "No upstream" sends all three as nil, which also clears a stored
  # upstream on an edit; the resource holds them all-or-none.
  defp upstream_attrs(%{"answer_only" => "true"}),
    do: %{upstream_scheme: nil, upstream_host: nil, upstream_port: nil}

  defp upstream_attrs(params) do
    %{
      upstream_scheme: params["upstream_scheme"],
      upstream_host: params["upstream_host"],
      upstream_port: params["upstream_port"]
    }
  end

  defp parse_hostnames(nil), do: []

  defp parse_hostnames(raw) do
    raw
    |> String.split(~r/[\r\n]+/)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp blank_to_nil(nil), do: nil
  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value

  defp format_ash_error(%Ash.Error.Forbidden{} = error) do
    # The licensing policy on ReverseSite surfaces as Forbidden; show the
    # underlying messages when present (e.g. feature_not_licensed) instead of
    # a generic permission error.
    case error.errors do
      [_ | _] = errors -> Enum.map_join(errors, ", ", &error_message/1)
      _ -> "You don't have permission to perform this action"
    end
  end

  defp format_ash_error(%Ash.Error.Invalid{} = error) do
    Enum.map_join(error.errors, ", ", &error_message/1)
  end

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
