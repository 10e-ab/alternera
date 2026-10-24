defmodule ReactiveProxyWeb.Components.NotificationComponents do
  @moduledoc """
  The row both notification lists render: the installation-wide list in
  `/admin` (`ReactiveProxyWeb.Admin.NotificationsTab`) and a tenant's own
  list (`ReactiveProxyWeb.TenantShow.NotificationsTab`).

  The wrapping list, its id, the empty state and the pagination stay with
  each caller; only the row is shared, so the two surfaces cannot drift apart
  in how a severity, a recovery or an acknowledgement looks.
  """
  use Phoenix.Component
  import ReactiveProxyWeb.Components.Icon, only: [icon: 1]
  import ReactiveProxyWeb.CoreComponents, only: [recovered_badge: 1]

  @doc """
  One notification: severity icon, title, severity and category badges, the
  recovered and acknowledged pills, the message, its timestamps, an optional
  link, and the acknowledge and delete buttons.

  The buttons send `"acknowledge"` and `"delete"` with `phx-value-id` to
  `target`. `id_prefix` names the row (`"\#{id_prefix}-\#{id}"`), its
  recovered badge (`"…-resolved"`), acknowledged pill (`"…-acknowledged"`)
  and link (`"…-link"`); the buttons are `"acknowledge-notification-\#{id}"`
  and `"delete-notification-\#{id}"` on both surfaces.
  """
  attr :notification, :map, required: true
  attr :timezone, :string, required: true
  attr :target, :any, required: true, doc: "phx-target for the acknowledge and delete events"
  attr :id_prefix, :string, default: "notification"

  def notification_row(assigns) do
    ~H"""
    <div
      id={"#{@id_prefix}-#{@notification.id}"}
      class={[
        "px-6 py-4 flex items-start gap-4",
        (@notification.acknowledged || @notification.resolved_at) &&
          "bg-gray-50 dark:bg-gray-900/40"
      ]}
    >
      <%!-- Severity icon --%>
      <div class="flex-shrink-0 mt-0.5">
        <.icon
          name={severity_icon(@notification.severity)}
          class={["w-5 h-5", severity_icon_class(@notification.severity)]}
        />
      </div>

      <%!-- Content --%>
      <div class="flex-1 min-w-0">
        <div class="flex items-center gap-2 flex-wrap">
          <span class={["text-sm font-semibold", severity_text_class(@notification.severity)]}>
            {@notification.title}
          </span>
          <span class={[
            "inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium",
            severity_badge_class(@notification.severity)
          ]}>
            {format_severity(@notification.severity)}
          </span>
          <span class="inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium bg-gray-100 text-gray-600 dark:bg-gray-700 dark:text-gray-300">
            {format_category(@notification.category)}
          </span>
          <.recovered_badge
            id={"#{@id_prefix}-#{@notification.id}-resolved"}
            resolved_at={@notification.resolved_at}
          />
          <%= if @notification.acknowledged do %>
            <span
              id={"#{@id_prefix}-#{@notification.id}-acknowledged"}
              class="inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium bg-green-100 text-green-700 dark:bg-green-900/30 dark:text-green-400"
            >
              <.icon name="hero-check" class="w-3 h-3 mr-1" /> Acknowledged
            </span>
          <% end %>
        </div>
        <p class="mt-1 text-sm text-gray-700 dark:text-gray-300">{@notification.message}</p>
        <div class="mt-1 flex items-center gap-4 text-xs text-gray-500 dark:text-gray-300">
          <span>Created {format_datetime(@notification.inserted_at, @timezone)}</span>
          <span :if={@notification.resolved_at}>
            Recovered {format_datetime(@notification.resolved_at, @timezone)}
          </span>
          <%= if @notification.acknowledged do %>
            <span>
              Acknowledged {format_datetime(@notification.acknowledged_at, @timezone)}
              <%= if @notification.acknowledged_by do %>
                by {@notification.acknowledged_by.email}
              <% end %>
            </span>
          <% end %>
        </div>
        <.link
          :if={@notification.link}
          id={"#{@id_prefix}-#{@notification.id}-link"}
          navigate={@notification.link}
          class="mt-1 inline-flex items-center text-sm text-blue-600 hover:text-blue-800 dark:text-blue-400 dark:hover:text-blue-300"
        >
          {@notification.link_text || "View"} →
        </.link>
      </div>

      <%!-- Actions --%>
      <div class="flex-shrink-0 flex items-center gap-1">
        <%= if !@notification.acknowledged do %>
          <button
            id={"acknowledge-notification-#{@notification.id}"}
            phx-click="acknowledge"
            phx-value-id={@notification.id}
            phx-target={@target}
            class="p-1.5 rounded-md text-gray-400 hover:text-green-600 hover:bg-green-50 dark:hover:text-green-400 dark:hover:bg-green-900/20 transition-colors"
            title="Acknowledge"
            aria-label="Acknowledge notification"
          >
            <.icon name="hero-check" class="w-4 h-4" />
          </button>
        <% end %>
        <button
          id={"delete-notification-#{@notification.id}"}
          phx-click="delete"
          phx-value-id={@notification.id}
          phx-target={@target}
          data-confirm="Delete this notification?"
          class="p-1.5 rounded-md text-gray-400 hover:text-red-600 hover:bg-red-50 dark:hover:text-red-400 dark:hover:bg-red-900/20 transition-colors"
          title="Delete"
          aria-label="Delete notification"
        >
          <.icon name="hero-trash" class="w-4 h-4" />
        </button>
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
