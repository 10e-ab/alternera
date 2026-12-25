defmodule AlterneraWeb.TenantShow.TrustedRootsSection do
  @moduledoc """
  A tenant's own narrowing of the installation's upstream trust
  (`Alternera.SSL.TrustStore`), on its SSL Verification tab:

    * **Trusted roots for this tenant**: the roots of the host's store
      (`TrustStore.store_roots/0`), each with
      a switch that turns it off for this tenant alone
      (`TenantCertificateDistrust` of kind `:root`). A root the installation
      turned off is shown off and cannot be switched here. A root Mozilla
      removed from its root store carries a badge; a callout counts the
      ones this tenant still trusts (less those the installation keeps on
      purpose) and opens the review: under **Removed by Mozilla** each row
      has a checkbox and the selection is turned off for this tenant
      (`TrustStore.tenant_disable_removed/3`). A setting turns every
      removed root off for this tenant
      (`TrustStore.set_tenant_dropped_policy/3`), or leaves them as the
      installation says.
    * **Blocked for this tenant**: certificates refused anywhere in this
      tenant's upstream chains (kind `:certificate`), next to the
      installation's blocklist, shown read-only.

  A tenant can only take trust away; adding a root is what its custom CA
  certificates are for. Writes need the tenant-admin role
  (`TenantAdminAccess.check/2`; the developer role that writes pipelines
  is not enough), read again on every event; without it the section is
  read-only.
  """

  use AlterneraWeb, :live_component

  require Logger

  import AlterneraWeb.Components.EnabledSwitch, only: [switch_button: 1]

  alias Alternera.SSL.TrustStore
  alias AlterneraWeb.Components.TrustedRoots
  alias AlterneraWeb.PipelineWriteAccess
  alias AlterneraWeb.TenantAdminAccess

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:search, "")
     |> assign(:filter, "all")
     |> assign(:selected, MapSet.new())
     |> assign(:block_form, TrustedRoots.block_form())
     |> assign(:block_error, nil)}
  end

  @impl true
  def update(assigns, socket) do
    tenant_changed? = socket.assigns[:tenant] && socket.assigns.tenant.id != assigns.tenant.id

    socket =
      socket
      |> assign(:id, assigns.id)
      |> assign(:tenant, assigns.tenant)
      |> assign(:current_user, assigns.current_user)
      |> assign(:can_manage, assigns[:can_manage_tenant_data] || false)
      |> assign(:timezone, assigns[:timezone] || "UTC")

    {:ok, if(socket.assigns[:roots] && !tenant_changed?, do: socket, else: load(socket))}
  end

  defp load(socket) do
    tenant_id = socket.assigns.tenant.id

    # `TrustStore` logs a failed read; an empty list here would read as
    # "everything trusted", so the template says the read failed instead.
    {roots, roots_error?} = ok_or_empty(TrustStore.store_roots())
    {distrusts, distrusts_error?} = ok_or_empty(TrustStore.list_tenant_distrusts(tenant_id))
    {installation_blocked, blocked_error?} = ok_or_empty(TrustStore.list_blocked())

    {policy, policy_error?} =
      case TrustStore.tenant_dropped_policy(tenant_id) do
        {:ok, policy} -> {policy, false}
        :error -> {:inherit, true}
      end

    installation_policy =
      case TrustStore.settings() do
        {:ok, settings} -> settings.trusted_roots_dropped_policy
        :error -> :flag
      end

    socket
    |> assign(
      :read_error?,
      roots_error? or distrusts_error? or blocked_error? or policy_error?
    )
    |> assign(:dropped_policy, policy)
    |> assign(:installation_dropped_policy, installation_policy)
    |> assign(:roots, roots)
    |> assign(
      :root_off,
      Map.new(for(d <- distrusts, d.kind == :root, do: {d.fingerprint_sha256, d}))
    )
    |> assign(:blocked, Enum.filter(distrusts, &(&1.kind == :certificate)))
    |> assign(:installation_blocked, installation_blocked)
    |> assign_off_reasons()
    |> refilter()
  end

  # Why each root this tenant does not trust is out, by fingerprint. A
  # root can be out for more than one reason; the one shown is the one to
  # undo first, the installation's before the tenant's.
  defp assign_off_reasons(socket) do
    %{roots: roots, root_off: root_off, blocked: blocked} = socket.assigns
    everywhere = MapSet.new(socket.assigns.installation_blocked, & &1.fingerprint_sha256)
    here = MapSet.new(blocked, & &1.fingerprint_sha256)

    reasons =
      for root <- roots,
          reason = off_reason(root, everywhere, here, root_off),
          reason != nil,
          into: %{},
          do: {root.fingerprint_sha256, reason}

    assign(socket, :off_reasons, reasons)
  end

  defp off_reason(root, everywhere, here, root_off) do
    fp = root.fingerprint_sha256

    cond do
      root.status != :enabled -> :installation_off
      MapSet.member?(everywhere, fp) -> :blocked_everywhere
      MapSet.member?(here, fp) -> :blocked_here
      Map.has_key?(root_off, fp) -> :off_here
      true -> nil
    end
  end

  defp ok_or_empty({:ok, rows}), do: {rows, false}
  defp ok_or_empty(:error), do: {[], true}

  # Kept as assigns, not template variables, so change tracking holds.
  defp refilter(socket) do
    %{roots: roots, off_reasons: reasons, search: search, filter: filter} = socket.assigns

    socket
    |> assign(:visible_roots, visible_roots(roots, reasons, search, filter))
    |> assign(:off_count, map_size(reasons))
    |> assign(
      :flagged,
      Enum.filter(
        roots,
        &(&1.mozilla_removed and not &1.mozilla_kept and
            not Map.has_key?(reasons, &1.fingerprint_sha256))
      )
    )
    |> keep_selection()
  end

  # A selection holds only removed roots this tenant still trusts.
  defp keep_selection(socket) do
    %{roots: roots, off_reasons: reasons, selected: selected} = socket.assigns

    selectable =
      for root <- roots,
          root.mozilla_removed,
          not Map.has_key?(reasons, root.fingerprint_sha256),
          into: MapSet.new(),
          do: root.fingerprint_sha256

    assign(socket, :selected, MapSet.intersection(selected, selectable))
  end

  @impl true
  def handle_event("search", %{"search" => search}, socket),
    do: {:noreply, socket |> assign(:search, search) |> refilter()}

  def handle_event("filter", %{"filter" => filter}, socket)
      when filter in ~w(all off mozilla_removed),
      do: {:noreply, socket |> assign(:filter, filter) |> refilter()}

  # Selection only: no write, so no access check.
  def handle_event("review_flagged", _params, socket) do
    {:noreply,
     socket
     |> assign(:filter, "mozilla_removed")
     |> assign(:search, "")
     |> assign(:selected, MapSet.new(socket.assigns.flagged, & &1.fingerprint_sha256))
     |> refilter()}
  end

  def handle_event("toggle_select", %{"fingerprint" => fp}, socket) do
    selected = socket.assigns.selected

    selected =
      if MapSet.member?(selected, fp),
        do: MapSet.delete(selected, fp),
        else: MapSet.put(selected, fp)

    {:noreply, socket |> assign(:selected, selected) |> keep_selection()}
  end

  def handle_event("select_visible", _params, socket) do
    visible = for root <- socket.assigns.visible_roots, do: root.fingerprint_sha256
    {:noreply, socket |> assign(:selected, MapSet.new(visible)) |> keep_selection()}
  end

  def handle_event("clear_selection", _params, socket),
    do: {:noreply, assign(socket, :selected, MapSet.new())}

  # Keeps the server's form in step with what is typed (no write, so no
  # access check), so the reset after a block reaches the browser.
  def handle_event("block_change", %{"block" => params}, socket),
    do: {:noreply, assign(socket, :block_form, TrustedRoots.block_form(params))}

  # Every write. `TrustStore` writes without an actor, so this is the only
  # check: the tenant-admin role, read at the event, since the page stays
  # connected after a demotion until it reloads. A membership that could
  # not be read refuses too, in other words (`TenantAdminAccess.check/2`).
  def handle_event(event, params, socket) do
    %{current_user: user, tenant: tenant} = socket.assigns

    case TenantAdminAccess.check(user, tenant.id) do
      :granted ->
        write(event, params, socket)

      access ->
        Logger.warning(
          "TrustedRootsSection #{event} refused for user #{inspect(user && user.id)} in " <>
            "tenant #{inspect(tenant.id)}: #{TenantAdminAccess.reason(access)}"
        )

        notify_parent(
          {:error,
           PipelineWriteAccess.refusal_message(access, "change this tenant's trusted roots")}
        )

        {:noreply, socket}
    end
  end

  defp write("toggle_root", %{"fingerprint" => fingerprint}, socket) do
    %{tenant: tenant, root_off: root_off} = socket.assigns

    case {Map.get(root_off, fingerprint),
          Enum.find(socket.assigns.roots, &(&1.fingerprint_sha256 == fingerprint))} do
      {nil, nil} ->
        {:noreply, socket}

      {nil, root} ->
        result =
          TrustStore.tenant_distrust(tenant.id, %{
            kind: :root,
            fingerprint: root.fingerprint_sha256,
            label: root.label,
            subject: root.subject,
            created_by: who(socket)
          })

        done(socket, result, "#{root.label} is no longer trusted by this tenant.")

      {distrust, _root} ->
        result = TrustStore.tenant_trust(tenant.id, distrust.id, changed_by: who(socket))
        done(socket, result, "#{distrust.label} is trusted by this tenant again.")
    end
  end

  defp write("disable_selected", _params, socket) do
    %{tenant: tenant, selected: selected} = socket.assigns

    case TrustStore.tenant_disable_removed(tenant.id, MapSet.to_list(selected),
           changed_by: who(socket)
         ) do
      {:ok, labels} ->
        notify_parent(
          {:success,
           if(labels == [],
             do: "Nothing needed changing.",
             else: "This tenant no longer trusts #{Enum.join(labels, ", ")}."
           )}
        )

        {:noreply, socket |> assign(:selected, MapSet.new()) |> load()}

      {:error, error} ->
        Logger.error(
          "[TrustedRootsSection] turning off removed roots for tenant #{tenant.id} failed: " <>
            inspect(error)
        )

        notify_parent({:error, "Not saved: " <> TrustStore.describe_error(error) <> "."})
        {:noreply, socket}
    end
  end

  defp write("set_dropped_policy", %{"policy" => policy}, socket)
       when policy in ~w(inherit disable) do
    policy = String.to_existing_atom(policy)

    result =
      TrustStore.set_tenant_dropped_policy(socket.assigns.tenant.id, policy,
        changed_by: who(socket)
      )

    done(
      socket,
      result,
      if(policy == :disable,
        do: "A root Mozilla removed is now turned off for this tenant.",
        else: "A root Mozilla removed is now handled as the installation says."
      )
    )
  end

  defp write("block", %{"block" => params}, socket) do
    case TrustStore.tenant_distrust(
           socket.assigns.tenant.id,
           Map.put(TrustedRoots.block_params(params, who(socket)), :kind, :certificate)
         ) do
      {:ok, record} ->
        notify_parent({:success, "#{record.label} is blocked for this tenant."})

        {:noreply,
         socket
         |> load()
         |> assign(:block_form, TrustedRoots.block_form())
         |> assign(:block_error, nil)}

      {:error, error} ->
        Logger.warning(
          "[TrustedRootsSection] blocking a certificate was refused: #{inspect(error)}"
        )

        {:noreply,
         socket
         |> assign(:block_form, TrustedRoots.block_form(params))
         |> assign(:block_error, "Not blocked: " <> block_error(error) <> ".")}
    end
  end

  defp write("unblock", %{"id" => id}, socket) do
    result = TrustStore.tenant_trust(socket.assigns.tenant.id, id, changed_by: who(socket))
    done(socket, result, "Unblocked for this tenant.")
  end

  defp write(event, params, socket) do
    Logger.warning("[TrustedRootsSection] unexpected event #{event}: #{inspect(params)}")
    {:noreply, socket}
  end

  defp done(socket, result, message) do
    case result do
      {:ok, _} ->
        notify_parent({:success, message})
        {:noreply, load(socket)}

      :ok ->
        notify_parent({:success, message})
        {:noreply, load(socket)}

      {:error, error} ->
        Logger.error(
          "[TrustedRootsSection] a trust change for tenant #{socket.assigns.tenant.id} failed: #{inspect(error)}"
        )

        notify_parent(
          {:error, "The change was not saved: " <> TrustStore.describe_error(error) <> "."}
        )

        {:noreply, socket}
    end
  end

  # One row per certificate and tenant, whatever its kind: a root turned off
  # here is already distrusted, so blocking it again is refused.
  defp block_error(error) do
    if TrustStore.duplicate_error?(error),
      do: "this tenant already turns that certificate off or blocks it",
      else: TrustStore.describe_error(error)
  end

  defp notify_parent(message), do: send(self(), {:ssl_verification_tab_notify, message})

  defp who(socket), do: to_string(socket.assigns.current_user.email)

  @doc false
  def visible_roots(roots, off_reasons, search, filter) do
    needle = search |> String.trim() |> String.downcase()

    Enum.filter(roots, fn root ->
      shown?(root, off_reasons, filter) and
        (needle == "" or
           Enum.any?(
             [root.label, root.organization, root.fingerprint_sha256],
             &(is_binary(&1) and String.contains?(String.downcase(&1), needle))
           ))
    end)
  end

  defp shown?(_root, _reasons, "all"), do: true
  defp shown?(root, reasons, "off"), do: Map.has_key?(reasons, root.fingerprint_sha256)
  defp shown?(root, _reasons, "mozilla_removed"), do: root.mozilla_removed
end
