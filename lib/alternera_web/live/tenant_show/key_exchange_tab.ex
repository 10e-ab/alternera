defmodule AlterneraWeb.TenantShow.KeyExchangeTab do
  @moduledoc """
  The tenant's post-quantum key exchange policy (Certificates → Key
  exchange): Prefer or Require per direction, report-only, the minimum TLS
  version, exceptions by host, and the hosts Require would have refused in
  the last 7 days. What the settings do on a connection is
  `Alternera.SSL.KeyExchangePolicy`'s.

  The policy form saves through its save bar and reports its unsaved count
  to the page (`{:key_exchange_tab_notify, {:dirty, n}}`), which asks before
  another entry of the side navigation is opened. An exception is saved as
  soon as it is added or removed.
  """

  use AlterneraWeb, :live_component
  require Logger

  alias Alternera.Accounts.KeyExchangeExceptions
  alias Alternera.Accounts.Tenant
  alias Alternera.Landscape.KeyExchangeInventory
  alias Alternera.Settings
  alias Alternera.SSL.KeyExchangePolicy
  alias AlterneraWeb.SystemsLive.Components, as: SystemsComponents
  alias AlterneraWeb.TenantShow.{ReverseSiteForm, SiteKeyExchange}
  alias AlterneraWeb.Workbench
  alias AlterneraWeb.Workbench.ReverseSiteItem

  import AlterneraWeb.Components.SaveBar, only: [save_bar: 1]

  @window_days 7
  @policy_fields [
    :key_exchange_upstream,
    :key_exchange_upstream_report_only,
    :key_exchange_client,
    :key_exchange_client_report_only,
    :minimum_tls_version
  ]

  @setting_labels %{
    "allow_classical" => {"Allow classical", "exempt from Require"},
    "classical_only" => {"Classical only", "never offer post-quantum"},
    "require" => {"Require, enforced", "whatever report-only says"}
  }

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:would_refuse, :loading)
     |> assign(:exception_form, blank_exception_form())
     |> assign(:exception_error, nil)}
  end

  @impl true
  def update(%{tenant: tenant} = assigns, socket) do
    first? = not Map.has_key?(socket.assigns, :tenant)
    tenant_changed? = not first? and socket.assigns.tenant.id != tenant.id

    socket =
      socket
      |> assign(:id, assigns.id)
      |> assign(:tenant, tenant)
      |> assign(:current_user, assigns.current_user)
      |> assign(:timezone, assigns[:timezone] || "UTC")
      |> assign(:leave_to, assigns[:leave_to])

    socket =
      if first? or tenant_changed? do
        socket
        |> assign(:draft, stored(tenant))
        |> assign(:own_sites, own_sites(tenant.id, assigns.current_user))
        |> read_would_refuse()
      else
        socket
      end

    {:ok, socket}
  end

  # The sites with a client setting of their own, by name, for the list
  # under the client side: `{site, mode}`. A plain-HTTP site has no
  # handshake, so its setting does nothing and it is left out.
  defp own_sites(tenant_id, actor) do
    tenant_id
    |> ReverseSiteForm.load_sites(actor)
    |> Enum.filter(& &1.server_certificate_id)
    |> Enum.flat_map(fn site ->
      case SiteKeyExchange.own_mode(site) do
        nil -> []
        mode -> [{site, mode}]
      end
    end)
    |> Enum.sort_by(fn {site, _mode} -> String.downcase(site.name || "") end)
  end

  defp stored(tenant), do: Map.new(@policy_fields, &{&1, Map.get(tenant, &1)})

  defp changed(assigns) do
    stored = stored(assigns.tenant)
    Enum.count(@policy_fields, &(Map.get(assigns.draft, &1) != Map.get(stored, &1)))
  end

  defp read_would_refuse(socket) do
    tenant_id = socket.assigns.tenant.id
    to = DateTime.utc_now()
    from = DateTime.add(to, -@window_days, :day)

    socket
    |> assign(:would_refuse, :loading)
    |> start_async(:would_refuse, fn -> KeyExchangeInventory.would_refuse(tenant_id, from, to) end)
  end

  @impl true
  def handle_async(:would_refuse, {:ok, {:ok, rows}}, socket),
    do: {:noreply, assign(socket, :would_refuse, rows)}

  def handle_async(:would_refuse, {:ok, {:error, error}}, socket) do
    Logger.error("Failed to read the hosts Require would refuse: #{inspect(error)}")
    {:noreply, assign(socket, :would_refuse, :failed)}
  end

  def handle_async(:would_refuse, {:exit, reason}, socket) do
    Logger.error("Reading the hosts Require would refuse crashed: #{inspect(reason)}")
    {:noreply, assign(socket, :would_refuse, :failed)}
  end

  @impl true
  def handle_event("open_site", %{"id" => id}, socket) do
    tenant_id = socket.assigns.tenant.id

    socket =
      if Workbench.enabled?(),
        do: Workbench.open_or_queue(socket, ReverseSiteItem.key(tenant_id, id), tenant: :key),
        else: push_navigate(socket, to: "/tenants/#{tenant_id}?tenants_tab=reverse_sites")

    {:noreply, socket}
  end

  @impl true
  def handle_event("change", %{"policy" => params}, socket) do
    draft =
      socket.assigns.draft
      |> put_choice(:key_exchange_upstream, params["upstream"])
      |> put_choice(:key_exchange_client, params["client"])
      |> put_flag(:key_exchange_upstream_report_only, params["upstream_report_only"])
      |> put_flag(:key_exchange_client_report_only, params["client_report_only"])

    {:noreply, socket |> assign(:draft, draft) |> report_dirty()}
  end

  def handle_event("set_minimum_tls", %{"version" => version}, socket)
      when version in ["tls12", "tls13"] do
    draft = Map.put(socket.assigns.draft, :minimum_tls_version, String.to_existing_atom(version))
    {:noreply, socket |> assign(:draft, draft) |> report_dirty()}
  end

  def handle_event("discard", _params, socket) do
    {:noreply, socket |> assign(:draft, stored(socket.assigns.tenant)) |> report_dirty()}
  end

  def handle_event("save", _params, socket) do
    %{tenant: tenant, current_user: user, draft: draft} = socket.assigns

    case Tenant.update(tenant, draft, actor: user) do
      {:ok, updated} ->
        Settings.update_tenant_settings(updated.id, updated)
        notify_parent({:tenant_updated, updated})
        notify_parent({:success, "Key exchange policy saved"})

        {:noreply,
         socket |> assign(:tenant, updated) |> assign(:draft, stored(updated)) |> report_dirty()}

      {:error, error} ->
        Logger.error("Failed to save the key exchange policy of #{tenant.id}: #{inspect(error)}")
        notify_parent({:error, "Failed to save the key exchange policy"})
        {:noreply, socket}
    end
  end

  def handle_event("exception_change", %{"exception" => params}, socket) do
    {:noreply,
     socket
     |> assign(:exception_form, to_form(params, as: :exception))
     |> assign(:exception_error, nil)}
  end

  # Add and remove start from the tenant as it is stored now, not as this tab
  # last saw it: an exception added meanwhile (another admin, the assistant,
  # an import) is kept, and a remove names the exception by its pattern and
  # direction rather than by a row number that may have moved.
  def handle_event("add_exception", %{"exception" => params}, socket) do
    with {:ok, tenant} <- fresh_tenant(socket),
         {:ok, list} <-
           KeyExchangeExceptions.validate((tenant.key_exchange_exceptions || []) ++ [params]) do
      socket
      |> assign(:tenant, tenant)
      |> save_exceptions(list, "Exception added", fn socket ->
        socket
        |> assign(:exception_form, blank_exception_form())
        |> assign(:exception_error, nil)
      end)
    else
      {:error, message} when is_binary(message) ->
        {:noreply,
         socket
         |> assign(:exception_form, to_form(params, as: :exception))
         |> assign(:exception_error, message)}

      {:error, _error} ->
        notify_parent({:error, "Failed to read the tenant's exceptions"})
        {:noreply, socket}
    end
  end

  def handle_event(
        "remove_exception",
        %{"pattern" => pattern, "direction" => direction},
        socket
      ) do
    case fresh_tenant(socket) do
      {:ok, tenant} ->
        exceptions = tenant.key_exchange_exceptions || []

        rest =
          Enum.reject(exceptions, &(&1["pattern"] == pattern and &1["direction"] == direction))

        if length(rest) == length(exceptions) do
          Logger.warning(
            "Ignored a remove of key exchange exception #{inspect({pattern, direction})}: " <>
              "it is no longer there"
          )

          notify_parent({:tenant_updated, tenant})
          {:noreply, assign(socket, :tenant, tenant)}
        else
          socket
          |> assign(:tenant, tenant)
          |> save_exceptions(rest, "Exception removed", & &1)
        end

      {:error, _error} ->
        notify_parent({:error, "Failed to read the tenant's exceptions"})
        {:noreply, socket}
    end
  end

  # From the would-refuse list: the add row filled in for that host, for the
  # user to choose a setting and write the reason.
  def handle_event("prefill_exception", %{"host" => host, "direction" => direction}, socket) do
    form =
      to_form(
        %{
          "pattern" => host,
          "direction" => direction,
          "setting" => "allow_classical",
          "reason" => ""
        },
        as: :exception
      )

    {:noreply,
     socket
     |> assign(:exception_form, form)
     |> assign(:exception_error, nil)}
  end

  defp fresh_tenant(socket) do
    %{tenant: tenant, current_user: user} = socket.assigns

    case Tenant.get_by_id(%{id: tenant.id}, actor: user) do
      {:ok, fresh} ->
        {:ok, fresh}

      {:error, error} ->
        Logger.error("Failed to read tenant #{tenant.id} for its exceptions: #{inspect(error)}")
        {:error, error}
    end
  end

  defp save_exceptions(socket, list, message, then) do
    %{tenant: tenant, current_user: user} = socket.assigns

    case Tenant.update(tenant, %{key_exchange_exceptions: list}, actor: user) do
      {:ok, updated} ->
        Settings.update_tenant_settings(updated.id, updated)
        notify_parent({:tenant_updated, updated})
        notify_parent({:success, message})
        {:noreply, socket |> assign(:tenant, updated) |> then.()}

      {:error, error} ->
        Logger.error(
          "Failed to save the key exchange exceptions of #{tenant.id}: #{inspect(error)}"
        )

        notify_parent({:error, "Failed to save the key exchange exceptions"})
        {:noreply, socket}
    end
  end

  defp put_choice(draft, key, value) when value in ["prefer", "require"],
    do: Map.put(draft, key, String.to_existing_atom(value))

  defp put_choice(draft, _key, _value), do: draft

  defp put_flag(draft, key, "true"), do: Map.put(draft, key, true)
  defp put_flag(draft, key, "false"), do: Map.put(draft, key, false)
  defp put_flag(draft, _key, _value), do: draft

  defp report_dirty(socket) do
    notify_parent({:dirty, changed(socket.assigns)})
    socket
  end

  defp blank_exception_form do
    to_form(
      %{
        "pattern" => "",
        "direction" => "upstream",
        "setting" => "allow_classical",
        "reason" => ""
      },
      as: :exception
    )
  end

  defp notify_parent(msg), do: send(self(), {:key_exchange_tab_notify, msg})

  # ── template helpers ────────────────────────────────────────────────

  defp setting_label(setting), do: @setting_labels |> Map.get(setting, {setting, nil}) |> elem(0)
  defp setting_note(setting), do: @setting_labels |> Map.get(setting, {nil, nil}) |> elem(1)

  defp setting_options,
    do: [
      {"Allow classical", "allow_classical"},
      {"Classical only", "classical_only"},
      {"Require, enforced", "require"}
    ]

  defp direction_label("upstream"), do: "Upstream"
  defp direction_label("client"), do: "Client"
  defp direction_label(:upstream), do: "Upstream"
  defp direction_label(:client), do: "Client"

  # Why a host is on the would-refuse list, from what most of its
  # connections did.
  defp why(%{connections: n, tls12: n}), do: "TLS 1.2 only"

  defp why(%{direction: direction, group: group, tls12: tls12}) do
    chose = if direction == :upstream, do: "Server chose", else: "Client used"
    base = if group, do: "#{chose} #{group}", else: "No post-quantum group"
    if tls12 > 0, do: "#{base}; #{tls12} on TLS 1.2", else: base
  end

  # A host on the would-refuse list that an exception now covers: the list
  # is history, the exception what happens from here on.
  defp covered?(tenant, row),
    do:
      KeyExchangePolicy.exception_for(
        tenant.key_exchange_exceptions || [],
        row.direction,
        row.host
      ) != nil

  defp report_only?(draft) do
    (draft.key_exchange_upstream == :require and draft.key_exchange_upstream_report_only) or
      (draft.key_exchange_client == :require and draft.key_exchange_client_report_only)
  end

  defp format_count(n), do: SystemsComponents.compact(n)
  defp ago(at), do: SystemsComponents.ago(at)
end
