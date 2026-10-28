defmodule AlterneraProxyWeb.PipelinesLive.Plugins.AuthorizeEditor do
  @moduledoc """
  Editor for an Authorize step (`AlterneraProxy.Plugins.Authorize`). The
  step has no settings: the editor says what it does, links to the
  tenant's Authorization tab where the profiles are kept, and says that the
  proxy renews the token once when the upstream answers 401
  (`AlterneraProxy.Proxy.AuthRenewal`).

  Assigns from the pipeline editor: `id`, `prefix` and `tenant_id` (the
  link is plain text without one); it ignores the others.
  """
  use AlterneraProxyWeb, :live_component

  @impl true
  def update(assigns, socket) do
    {:ok,
     socket
     |> assign(assigns)
     |> assign_new(:tenant_id, fn -> nil end)
     |> assign(:prefix, assigns[:prefix] || socket.assigns[:prefix])}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div
      id={"#{@prefix}-authorize-note"}
      data-step-editor="authorize"
      class="text-sm text-gray-600 dark:text-gray-300 space-y-1"
    >
      <p>
        Puts the token of the tenant's auth profile for the request's host in its Authorization header: the profile a replay to that URL uses, from
        <.link
          :if={@tenant_id}
          id={"#{@prefix}-authorize-profiles"}
          navigate={~p"/tenants/#{@tenant_id}?tenants_tab=authorization"}
          class="text-blue-600 hover:underline dark:text-blue-400"
        >the tenant's Authorization tab</.link><span :if={!@tenant_id}>the tenant's Authorization tab</span>. No profile for the host, or no token, fails the step with auth_failed; the request is not sent. The recording keeps the header redacted.
      </p>
      <p class="text-xs text-gray-500 dark:text-gray-400">
        When the upstream answers 401, the proxy fetches a new token and sends the request once more, if it still has all of it: no body, or a body it held. A 401 to the new token goes to the client.
      </p>
    </div>
    """
  end
end
