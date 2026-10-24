defmodule ReactiveProxyWeb.TenantShow.NotificationsTab do
  @moduledoc """
  LiveComponent for viewing all notifications (including acknowledged) for a tenant.
  """

  use ReactiveProxyWeb, :live_component
  require Logger
  require Ash.Query
  import Ash.Expr
  import ReactiveProxyWeb.Components.NotificationComponents, only: [notification_row: 1]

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
            <.notification_row
              :for={notification <- @notifications}
              notification={notification}
              timezone={@timezone}
              target={@myself}
              id_prefix="tenant-notification"
            />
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
end
