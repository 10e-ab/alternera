defmodule ReactiveProxyWeb.PipelinesLive.Plugins.AuthorizeEditor do
  @moduledoc """
  Editor for an Authorize step (`ReactiveProxy.Plugins.Authorize`). The
  step has no settings: the editor says what it does, links to the
  tenant's Authorization tab where the profiles are kept, and says that a
  Request step's own Authorize is the one that renews a token on a 401.

  Assigns from the pipeline editor: `id`, `prefix` and `tenant_id` (the
  link is plain text without one); it ignores the others.
  """
  use ReactiveProxyWeb, :live_component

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
        >
          the tenant's Authorization tab
        </.link><span :if={!@tenant_id}>the tenant's Authorization tab</span>. No profile for the host, or no token, fails the step with auth_failed; the request is not sent. The recording keeps the header redacted.
      </p>
      <p class="text-xs text-gray-500 dark:text-gray-400">
        The token cannot be renewed on a 401: the step runs before the upstream answers. A Request step's own Authorize makes one more call with a new token.
      </p>
    </div>
    """
  end
end
