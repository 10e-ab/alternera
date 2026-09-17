defmodule ReactiveProxyWeb.TenantShow.NotificationsTab do
  @moduledoc """
  LiveComponent for viewing all notifications (including acknowledged) for a tenant.
  """

  use ReactiveProxyWeb, :live_component
  require Logger
  require Ash.Query
  import Ash.Expr

  alias ReactiveProxy.Accounts.Notification
  alias ReactiveProxyWeb.Live.Shared.Pagination

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:all_notifications, [])
     |> assign(:notifications_pending_count, 0)
     |> Pagination.assign_page(:notifications, [], 1)}
  end

  @impl true
  def update(%{tenant: tenant, current_user: current_user} = assigns, socket) do
    socket =
      socket
      |> assign(:tenant, tenant)
      |> assign(:current_user, current_user)
      |> assign(:timezone, assigns[:timezone] || "UTC")

    socket =
      if socket.assigns[:loaded_tenant_id] != tenant.id do
        socket
        |> assign(:loaded_tenant_id, tenant.id)
        |> load_notifications()
      else
        socket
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
    actor = ReactiveProxy.SystemActor.new()
    tenant_id = socket.assigns.tenant.id
    user_id = socket.assigns.current_user.id

    case Ash.get(Notification, notification_id, actor: actor, tenant: tenant_id) do
      {:ok, notification} ->
        case Ash.update(notification, %{acknowledged_by_id: user_id},
               action: :acknowledge,
               actor: actor,
               tenant: tenant_id
             ) do
          {:ok, _updated} ->
            Phoenix.PubSub.broadcast(
              ReactiveProxy.PubSub,
              "notifications:#{tenant_id}",
              {:notifications_updated, tenant_id}
            )

            {:noreply, load_notifications(socket)}

          {:error, error} ->
            Logger.error(
              "Failed to acknowledge notification #{notification_id}: #{inspect(error)}"
            )

            {:noreply, socket}
        end

      {:error, error} ->
        Logger.error("Failed to find notification #{notification_id}: #{inspect(error)}")
        {:noreply, socket}
    end
  end

  def handle_event("delete", %{"id" => notification_id}, socket) do
    actor = ReactiveProxy.SystemActor.new()
    tenant_id = socket.assigns.tenant.id

    case Ash.get(Notification, notification_id, actor: actor, tenant: tenant_id) do
      {:ok, notification} ->
        case Ash.destroy(notification, actor: actor, tenant: tenant_id) do
          :ok ->
            Phoenix.PubSub.broadcast(
              ReactiveProxy.PubSub,
              "notifications:#{tenant_id}",
              {:notifications_updated, tenant_id}
            )

            {:noreply, load_notifications(socket)}

          {:error, error} ->
            Logger.error("Failed to delete notification #{notification_id}: #{inspect(error)}")
            {:noreply, socket}
        end

      {:error, error} ->
        Logger.error("Failed to find notification #{notification_id}: #{inspect(error)}")
        {:noreply, socket}
    end
  end

  defp load_notifications(socket) do
    tenant_id = socket.assigns.tenant.id
    actor = ReactiveProxy.SystemActor.new()

    notifications =
      case Ash.read(
             Notification
             |> Ash.Query.filter(expr(tenant_id == ^tenant_id))
             |> Ash.Query.sort(inserted_at: :desc)
             |> Ash.Query.load(:acknowledged_by),
             actor: actor,
             tenant: tenant_id
           ) do
        {:ok, results} ->
          Enum.sort_by(results, &Notification.display_order/1, :desc)

        {:error, error} ->
          Logger.error("Failed to load notifications for tenant #{tenant_id}: #{inspect(error)}")
          []
      end

    # The full list is kept so acknowledging a row on page 3 re-slices against
    # every notification rather than against the ten currently on screen.
    socket
    |> assign(:all_notifications, notifications)
    |> assign(:notifications_pending_count, Enum.count(notifications, &Notification.pending?/1))
    |> Pagination.assign_page(
      :notifications,
      notifications,
      Map.get(socket.assigns, :notifications_page, 1)
    )
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div>
      <div class="bg-white dark:bg-gray-800 border border-gray-300 dark:border-gray-700 shadow-sm rounded-lg overflow-hidden">
        <div class="px-6 py-4 border-b border-gray-200 dark:border-gray-700">
          <div class="flex items-center justify-between">
            <div>
              <h2 class="text-lg font-semibold text-gray-900 dark:text-white flex items-center gap-2">
                Notifications <.help_link topic={:tenant_notifications} />
              </h2>
              <p class="text-sm text-gray-500 dark:text-gray-300">
                All notifications for this tenant, including dismissed ones.
              </p>
            </div>
            <span
              id="tenant-notifications-count"
              title="Pending notifications"
              class="inline-flex items-center px-2.5 py-0.5 rounded-full text-xs font-medium bg-gray-100 text-gray-800 dark:bg-gray-700 dark:text-gray-300"
            >
              {@notifications_pending_count} pending
            </span>
          </div>
        </div>

        <%= if @notifications_total_count == 0 do %>
          <div id="tenant-notifications-empty" class="px-6 py-12 text-center">
            <.icon name="hero-bell-slash" class="mx-auto h-12 w-12 text-gray-400" />
            <h3 class="mt-2 text-sm font-medium text-gray-900 dark:text-white">No notifications</h3>
            <p class="mt-1 text-sm text-gray-500 dark:text-gray-300">
              No notifications have been generated for this tenant.
            </p>
          </div>
        <% else %>
          <div
            id="tenant-notifications-list"
            class="divide-y divide-gray-200 dark:divide-gray-700"
          >
            <div
              :for={notification <- @notifications}
              id={"tenant-notification-#{notification.id}"}
              class={[
                "px-6 py-4 flex items-start gap-4",
                (notification.acknowledged || notification.resolved_at) &&
                  "bg-gray-50 dark:bg-gray-900/40"
              ]}
            >
              <%!-- Severity icon --%>
              <div class="flex-shrink-0 mt-0.5">
                <.icon
                  name={severity_icon(notification.severity)}
                  class={[
                    "w-5 h-5",
                    severity_icon_class(notification.severity)
                  ]}
                />
              </div>

              <%!-- Content --%>
              <div class="flex-1 min-w-0">
                <div class="flex items-center gap-2 flex-wrap">
                  <span class={[
                    "text-sm font-semibold",
                    severity_text_class(notification.severity)
                  ]}>
                    {notification.title}
                  </span>
                  <span class={[
                    "inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium",
                    severity_badge_class(notification.severity)
                  ]}>
                    {format_severity(notification.severity)}
                  </span>
                  <span class="inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium bg-gray-100 text-gray-600 dark:bg-gray-700 dark:text-gray-300">
                    {format_category(notification.category)}
                  </span>
                  <.recovered_badge
                    id={"tenant-notification-#{notification.id}-resolved"}
                    resolved_at={notification.resolved_at}
                  />
                  <%= if notification.acknowledged do %>
                    <span class="inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium bg-green-100 text-green-700 dark:bg-green-900/30 dark:text-green-400">
                      <.icon name="hero-check" class="w-3 h-3 mr-1" /> Acknowledged
                    </span>
                  <% end %>
                </div>
                <p class="mt-1 text-sm text-gray-700 dark:text-gray-300">{notification.message}</p>
                <div class="mt-1 flex items-center gap-4 text-xs text-gray-500 dark:text-gray-300">
                  <span>Created {format_datetime(notification.inserted_at, @timezone)}</span>
                  <span :if={notification.resolved_at}>
                    Recovered {format_datetime(notification.resolved_at, @timezone)}
                  </span>
                  <%= if notification.acknowledged do %>
                    <span>
                      Acknowledged {format_datetime(notification.acknowledged_at, @timezone)}
                      <%= if notification.acknowledged_by do %>
                        by {notification.acknowledged_by.email}
                      <% end %>
                    </span>
                  <% end %>
                </div>
                <.link
                  :if={notification.link}
                  navigate={notification.link}
                  class="mt-1 inline-flex items-center text-sm text-blue-600 hover:text-blue-800 dark:text-blue-400 dark:hover:text-blue-300"
                >
                  {notification.link_text || "View"} →
                </.link>
              </div>

              <%!-- Actions --%>
              <div class="flex-shrink-0 flex items-center gap-1">
                <%= if !notification.acknowledged do %>
                  <button
                    phx-click="acknowledge"
                    phx-value-id={notification.id}
                    phx-target={@myself}
                    class="p-1.5 rounded-md text-gray-400 hover:text-green-600 hover:bg-green-50 dark:hover:text-green-400 dark:hover:bg-green-900/20 transition-colors"
                    title="Acknowledge"
                  >
                    <.icon name="hero-check" class="w-4 h-4" />
                  </button>
                <% end %>
                <button
                  phx-click="delete"
                  phx-value-id={notification.id}
                  phx-target={@myself}
                  data-confirm="Delete this notification?"
                  class="p-1.5 rounded-md text-gray-400 hover:text-red-600 hover:bg-red-50 dark:hover:text-red-400 dark:hover:bg-red-900/20 transition-colors"
                  title="Delete"
                >
                  <.icon name="hero-trash" class="w-4 h-4" />
                </button>
              </div>
            </div>
          </div>

          <.reactive_pagination
            current_page={@notifications_page}
            total_pages={@notifications_total_pages}
            total_count={@notifications_total_count}
            per_page={Pagination.per_page()}
            page_event="notifications_page"
            target={@myself}
          />
        <% end %>
      </div>
    </div>
    """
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
