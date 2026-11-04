defmodule AlterneraProxyWeb.TenantShow.TokenEndpointSection do
  @moduledoc """
  LiveComponent for the tenant's token endpoint (`Proxy.AccessToken`,
  `AlterneraProxyWeb.TokenController`): where clients ask for an access
  token, and how long one stays valid (`Tenant.access_token_lifetime_s`).

  Rendered as a section of the Reverse Sites tab, after Trusted issuers: a
  site accepts the tokens when `tenant_token` is among its sign-in methods.
  It shows the endpoint URL with a copy button and the lifetime, saved
  through `:update_reverse_proxy`.

  Licensing: the endpoint and changing the lifetime need the `client_auth`
  licence. Without it the URL and the lifetime show read-only with a
  notice; the resource policy is the gate.
  """

  use AlterneraProxyWeb, :live_component
  require Logger

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Proxy.AccessToken

  @impl true
  def mount(socket), do: {:ok, assign(socket, :lifetime_error, nil)}

  @impl true
  def update(%{tenant: tenant, current_user: current_user}, socket) do
    socket =
      socket
      |> assign(:current_user, current_user)
      |> assign(:client_auth_licensed, AlterneraProxy.Licensing.feature_enabled?(:client_auth))

    socket =
      if Map.get(socket.assigns, :tenant_id) != tenant.id do
        socket
        |> assign(:tenant_id, tenant.id)
        |> assign(:tenant_record, tenant)
        |> assign(:endpoint_url, AccessToken.endpoint_url(tenant.id))
        |> assign(:lifetime, tenant.access_token_lifetime_s)
      else
        socket
      end

    {:ok, socket}
  end

  @impl true
  def handle_event("save_lifetime", %{"access_token_lifetime_s" => value}, socket) do
    tenant = socket.assigns.tenant_record

    tenant
    |> Ash.Changeset.for_update(:update_reverse_proxy, %{access_token_lifetime_s: value},
      actor: socket.assigns.current_user
    )
    |> Ash.update()
    |> case do
      {:ok, %Tenant{} = updated} ->
        notify_parent({:tenant_updated, updated})
        notify_parent({:success, "Token lifetime saved"})

        {:noreply,
         socket
         |> assign(:tenant_record, updated)
         |> assign(:lifetime, updated.access_token_lifetime_s)
         |> assign(:lifetime_error, nil)}

      {:error, error} ->
        Logger.error(
          "Failed to update access_token_lifetime_s for tenant #{tenant.id}: #{inspect(error)}"
        )

        {:noreply,
         socket
         |> assign(:lifetime, value)
         |> assign(:lifetime_error, AlterneraProxy.ErrorMessage.human(error))}
    end
  end

  def handle_event(event, params, socket) do
    Logger.warning("TokenEndpointSection ignored #{event}: #{inspect(Map.keys(params))}")
    {:noreply, socket}
  end

  defp notify_parent(msg), do: send(self(), {:token_endpoint_section_notify, msg})

  @impl true
  def render(assigns) do
    ~H"""
    <div id="token-endpoint-section">
      <.alternera_section
        title="Token endpoint"
        description="Clients trade a proxy user's id and one of its API keys for a short-lived access token, for the sites that accept this tenant's tokens."
      >
        <.callout
          :if={!@client_auth_licensed}
          id="token-endpoint-unlicensed"
          kind={:info}
          class="mb-4"
        >
          The token endpoint needs the client auth licence. Without it, it issues no token and
          sites sign no one in with one.
        </.callout>

        <div class="space-y-4">
          <div>
            <span class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
              Token URL
            </span>
            <.code_block
              id="token-endpoint-url"
              title="Copy token URL"
              label="Token URL"
              phx-no-format
            >{@endpoint_url}</.code_block>
            <p class="mt-1 text-xs text-gray-500 dark:text-gray-300">
              POST grant_type=client_credentials, with the proxy user's id as client_id and an API
              key as client_secret.
            </p>
          </div>

          <.form
            for={%{}}
            id="token-lifetime-form"
            phx-submit="save_lifetime"
            phx-target={@myself}
            class="flex flex-wrap items-end gap-3"
          >
            <.alternera_input
              id="token-lifetime"
              label="Token lifetime (seconds)"
              type="number"
              name="access_token_lifetime_s"
              value={@lifetime}
              min={60}
              max={3600}
              disabled={!@client_auth_licensed}
              error={@lifetime_error}
              class="w-40"
              help="60 to 3600. A client asks again when its token runs out."
            />
            <.alternera_button
              type="submit"
              id="save-token-lifetime"
              variant="secondary"
              disabled={!@client_auth_licensed}
            >
              Save
            </.alternera_button>
          </.form>
        </div>
      </.alternera_section>
    </div>
    """
  end
end
