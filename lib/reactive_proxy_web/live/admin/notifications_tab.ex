defmodule ReactiveProxyWeb.Admin.NotificationsTab do
  @moduledoc """
  Installation notifications tab for Admin — the rows in
  `ReactiveProxy.Accounts.Notification` whose `tenant_id` is `nil`.

  A `nil` tenant means the notification is a fact about the whole installation
  rather than about one tenant's data (the first producer is the daily
  certificate-expiry checker warning that the secure-ingress endpoint
  certificate — the proxy's own TLS identity on the shared proxy port — is
  nearing expiry). Those rows are invisible in the per-tenant notifications
  tab, and to the layout's notification banner, both of which filter by a
  concrete tenant id. This tab is where they surface.

  ## Authorization

  The authorization boundary for this tab is `ReactiveProxyWeb.AdminLive`'s
  `mount/3`, which admits only a `is_super_admin` user on an installation with
  the `:super_admin_bypass` license feature and redirects everyone else. This
  component is only ever rendered inside that LiveView, so a request that is
  not made by a super admin never reaches it.

  Data is then read with `ReactiveProxy.SystemActor.new()` — deliberately NOT
  with `@current_user`. `ReactiveProxy.Policies.SuperAdminCheck.match?/3`
  requires BOTH `actor.is_super_admin` AND the `:super_admin_bypass` license
  feature, so reading as the current user would make this tab's contents
  depend on a licensing flag rather than on who is asking: a genuine super
  admin would be authorized exactly like an ordinary user for this resource,
  and — since `exists(tenant.memberships, ...)` has nothing to traverse when
  `tenant_id` is `nil` — would silently see an empty list instead of the
  operator warnings this tab exists to show. That the enclosing LiveView
  happens to gate on the same license today is not the reason the read is
  correct; keeping the read independent of policy licensing is.
  `ReactiveProxyWeb.CertificateController.download_endpoint_cert/2` reads the
  comparable installation-wide resource the same way, for the same reason.
  **Do not "fix" this to `actor: @current_user`** — that reintroduces the
  licensing dependency; tighten the enclosing LiveView instead if the boundary
  must change.

  Queries pass no `tenant:` option at all: `Notification`'s multitenancy block
  sets `global? true`, which is what makes an untenanted read legal. Because
  such a read can also see tenant-scoped rows, every query here — including
  the single-record fetches behind acknowledge and delete — pins
  `is_nil(tenant_id)` so this surface can only ever touch installation-scoped
  rows.
  """

  use ReactiveProxyWeb, :live_component

  import ReactiveProxyWeb.NotificationHelpers

  require Ash.Query
  require Logger

  alias ReactiveProxy.Accounts.Notification
  alias ReactiveProxy.Monitoring.SystemNotifications
  alias ReactiveProxy.SystemActor
  alias ReactiveProxyWeb.Live.Shared.Pagination

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:all_notifications, [])
     |> assign(:revision, nil)
     |> assign(:initialized, false)
     |> assign(:notifications_pending_count, 0)
     |> Pagination.assign_page(:notifications, [], 1)}
  end

  @impl true
  def update(assigns, socket) do
    revision = assigns[:notifications_revision]

    socket =
      socket
      |> assign(:current_user, assigns.current_user)
      |> assign(:timezone, assigns[:timezone] || "UTC")

    # `revision` moves whenever an installation notification is raised,
    # resolved or acknowledged anywhere — including by the monitors, in
    # another session. A component cannot subscribe to PubSub itself, so the
    # parent's assign is how the change reaches this list.
    socket =
      if socket.assigns.initialized and revision == socket.assigns.revision do
        socket
      else
        socket
        |> assign(:initialized, true)
        |> assign(:revision, revision)
        |> load_notifications()
      end

    {:ok, socket}
  end

  @impl true
  def handle_event("notifications_page", %{"page" => page}, socket) do
    {:noreply,
     Pagination.assign_page(
       socket,
       :notifications,
       socket.assigns.all_notifications,
       Pagination.parse_page(page)
     )}
  end

  def handle_event("acknowledge", %{"id" => notification_id}, socket) do
    user_id = socket.assigns.current_user.id

    case fetch_installation_notification(notification_id) do
      {:ok, notification} ->
        case Ash.update(notification, %{acknowledged_by_id: user_id},
               action: :acknowledge,
               actor: SystemActor.new()
             ) do
          {:ok, _updated} ->
            broadcast_change()
            {:noreply, load_notifications(socket)}

          {:error, error} ->
            Logger.error(
              "Failed to acknowledge installation notification #{notification_id}: #{inspect(error)}"
            )

            {:noreply, notify_error(socket, "Failed to acknowledge notification")}
        end

      {:error, reason} ->
        {:noreply, notify_error(socket, reason)}
    end
  end

  def handle_event("delete", %{"id" => notification_id}, socket) do
    case fetch_installation_notification(notification_id) do
      {:ok, notification} ->
        case Ash.destroy(notification, actor: SystemActor.new()) do
          :ok ->
            broadcast_change()
            {:noreply, load_notifications(socket)}

          {:error, error} ->
            Logger.error(
              "Failed to delete installation notification #{notification_id}: #{inspect(error)}"
            )

            {:noreply, notify_error(socket, "Failed to delete notification")}
        end

      {:error, reason} ->
        {:noreply, notify_error(socket, reason)}
    end
  end

  # Acknowledging or deleting here removes the row from every super admin's
  # banner too, so it has to leave this session.
  defp broadcast_change, do: SystemNotifications.broadcast_change(nil)

  defp load_notifications(socket) do
    query =
      Notification
      |> Ash.Query.filter(is_nil(tenant_id))
      |> Ash.Query.sort(inserted_at: :desc)
      |> Ash.Query.load(:acknowledged_by)

    case Ash.read(query, actor: SystemActor.new()) do
      {:ok, notifications} ->
        notifications = Enum.sort_by(notifications, &Notification.display_order/1, :desc)
        paginate(socket, notifications)

      {:error, error} ->
        Logger.error("Failed to load installation-scoped notifications: #{inspect(error)}")

        socket
        |> paginate([])
        |> notify_error("Failed to load installation notifications")
    end
  end

  # `is_nil(tenant_id)` is part of the lookup, not just the list query: an
  # untenanted read on a `global? true` resource would otherwise happily
  # return (and let this tab mutate) a tenant's own notification by id.
  defp fetch_installation_notification(notification_id) do
    query =
      Notification
      |> Ash.Query.filter(is_nil(tenant_id))
      |> Ash.Query.filter(id == ^notification_id)

    case Ash.read_one(query, actor: SystemActor.new()) do
      {:ok, %Notification{} = notification} ->
        {:ok, notification}

      {:ok, nil} ->
        Logger.warning(
          "Installation notification #{inspect(notification_id)} not found (or not installation-scoped)"
        )

        {:error, "That notification no longer exists"}

      {:error, error} ->
        Logger.error(
          "Failed to look up installation notification #{inspect(notification_id)}: #{inspect(error)}"
        )

        {:error, "Failed to look up notification"}
    end
  end

  # The full list is kept so acknowledging a row on page 3 re-slices against
  # every notification rather than against the ten currently on screen.
  defp paginate(socket, notifications, page \\ nil) do
    page = page || Map.get(socket.assigns, :notifications_page, 1)

    socket
    |> assign(:all_notifications, notifications)
    |> assign(:notifications_pending_count, Enum.count(notifications, &Notification.pending?/1))
    |> Pagination.assign_page(:notifications, notifications, page)
  end

  defp severity_icon(:error), do: "hero-exclamation-circle"
  defp severity_icon(:warning), do: "hero-exclamation-triangle"
  defp severity_icon(:info), do: "hero-information-circle"
  defp severity_icon(_), do: "hero-bell"

  defp severity_icon_class(:error), do: "text-red-500 dark:text-red-400"
  defp severity_icon_class(:warning), do: "text-amber-500 dark:text-amber-400"
  defp severity_icon_class(:info), do: "text-blue-500 dark:text-blue-400"
  defp severity_icon_class(_), do: "text-gray-500 dark:text-gray-300"

  defp severity_text_class(:error), do: "text-red-800 dark:text-red-200"
  defp severity_text_class(:warning), do: "text-amber-800 dark:text-amber-200"
  defp severity_text_class(:info), do: "text-blue-800 dark:text-blue-200"
  defp severity_text_class(_), do: "text-gray-800 dark:text-gray-200"

  defp severity_badge_class(:error),
    do: "bg-red-100 text-red-700 dark:bg-red-900/30 dark:text-red-400"

  defp severity_badge_class(:warning),
    do: "bg-amber-100 text-amber-700 dark:bg-amber-900/30 dark:text-amber-400"

  defp severity_badge_class(:info),
    do: "bg-blue-100 text-blue-700 dark:bg-blue-900/30 dark:text-blue-400"

  defp severity_badge_class(_),
    do: "bg-gray-100 text-gray-700 dark:bg-gray-700 dark:text-gray-300"

  defp format_severity(:error), do: "Error"
  defp format_severity(:warning), do: "Warning"
  defp format_severity(:info), do: "Info"
  defp format_severity(other), do: Phoenix.Naming.humanize(to_string(other))

  defp format_category(:certificate_expiry), do: "Certificate Expiry"
  defp format_category(:system), do: "System"
  defp format_category(:security), do: "Security"
  defp format_category(other), do: Phoenix.Naming.humanize(to_string(other))

  defp format_datetime(nil, _timezone), do: ""

  defp format_datetime(datetime, timezone) do
    case DateTime.shift_zone(datetime, timezone) do
      {:ok, shifted} -> Calendar.strftime(shifted, "%b %d, %Y at %I:%M %p")
      {:error, _} -> Calendar.strftime(datetime, "%b %d, %Y at %I:%M %p UTC")
    end
  end
end
