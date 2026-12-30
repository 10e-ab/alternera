defmodule AlterneraWeb.AlertsCount do
  @moduledoc """
  The count beside **Alerts** in the sidebar (plan 072 phase 6): the
  tenant's open alerts that nobody has. Read once at mount
  (`Alerts.Book.unattended_count/1`, one indexed count) and again on each
  change broadcast on the tenant's alerts topic, which a connected page
  subscribes to here. Every page passes `alerts_count={assigns[:alerts_count]}`
  to `Layouts.app`.

  The hook halts the `{:alert, id}` message, except on a page that assigns
  `handles_alert_messages: true` (the alert pages), which handles it
  itself. An assign, not a list of the views: the router depends on this
  module at compile time, and naming a LiveView here would put the router
  in a compile cycle through it.
  """

  import Phoenix.Component
  import Phoenix.LiveView

  alias Alternera.Alerts.Book
  alias Alternera.TenantFeatures

  def on_mount(:default, _params, _session, socket) do
    case tenant_id(socket) do
      nil ->
        {:cont, assign(socket, :alerts_count, 0)}

      tenant_id ->
        if connected?(socket) do
          Phoenix.PubSub.subscribe(Alternera.PubSub, Book.topic(tenant_id))
        end

        {:cont,
         socket
         |> assign(:alerts_count, count(tenant_id))
         |> attach_hook(:alerts_count, :handle_info, &changed/2)}
    end
  end

  defp changed({:alert, _id}, socket) do
    socket = assign(socket, :alerts_count, count(tenant_id(socket)))
    if socket.assigns[:handles_alert_messages], do: {:cont, socket}, else: {:halt, socket}
  end

  defp changed(_message, socket), do: {:cont, socket}

  # None is read for a tenant that does not use Alerts: its header has no
  # Alerts to put the count beside.
  defp count(tenant_id),
    do: if(TenantFeatures.off?(tenant_id, :alerts), do: 0, else: Book.unattended_count(tenant_id))

  defp tenant_id(socket) do
    case socket.assigns[:current_user] do
      %{current_tenant_id: tenant_id} when is_binary(tenant_id) -> tenant_id
      _ -> nil
    end
  end
end
