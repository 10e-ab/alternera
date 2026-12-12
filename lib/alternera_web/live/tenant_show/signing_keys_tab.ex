defmodule AlterneraWeb.TenantShow.SigningKeysTab do
  @moduledoc """
  LiveComponent for the tenant's signing keys
  (`Alternera.Proxy.ClientIdentityToken`): the keys a Pass client identity step
  signs its `Alternera-Client` token with, and where an upstream finds
  them to check it. The token endpoint signs its access tokens with the
  same keys (`Proxy.AccessToken`).

  Rendered as a section of the Reverse Sites tab, after Trusted issuers. It
  shows the tenant's issuer (the token's `iss`) and key set URL, each with
  a copy button, the current key (its `kid`, algorithm and when it was
  made) or that there is none yet, and Rotate key, which retires the
  current key (it stays published for `ClientIdentityToken.retired_key_ttl_s/0`
  seconds) and makes the next.

  The tenant page itself is tenant admins' only.
  """

  use AlterneraWeb, :live_component
  require Logger

  alias Alternera.Proxy.ClientIdentityToken

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:key, nil)
     |> assign(:key_error, nil)}
  end

  @impl true
  def update(%{tenant: tenant}, socket) do
    socket =
      if Map.get(socket.assigns, :tenant_id) != tenant.id do
        socket
        |> assign(:tenant_id, tenant.id)
        |> assign(:issuer, ClientIdentityToken.issuer(tenant.id))
        |> assign(:key_set_url, ClientIdentityToken.key_set_url(tenant.id))
        |> load_key()
      else
        socket
      end

    {:ok, socket}
  end

  @impl true
  def handle_event("rotate_key", _params, socket) do
    tenant_id = socket.assigns.tenant_id

    case ClientIdentityToken.rotate(tenant_id) do
      {:ok, key} ->
        Logger.info("Rotated the signing key of tenant #{tenant_id}: now #{key.kid}")
        notify_parent({:success, "Signing key rotated"})
        {:noreply, socket |> assign(:key, key) |> assign(:key_error, nil)}

      {:error, message} ->
        Logger.error("Failed to rotate the signing key of tenant #{tenant_id}: #{message}")

        notify_parent({:error, "Could not rotate the signing key: #{message}"})
        {:noreply, socket}
    end
  end

  def handle_event(event, params, socket) do
    Logger.warning("SigningKeysTab ignored #{event}: #{inspect(Map.keys(params))}")
    {:noreply, socket}
  end

  # Render helpers

  def format_created(%DateTime{} = at), do: Calendar.strftime(at, "%Y-%m-%d %H:%M UTC")
  def format_created(%NaiveDateTime{} = at), do: Calendar.strftime(at, "%Y-%m-%d %H:%M UTC")
  def format_created(_other), do: "unknown"

  # Private helpers

  defp load_key(socket) do
    case ClientIdentityToken.current_key(socket.assigns.tenant_id) do
      {:ok, key} ->
        socket |> assign(:key, key) |> assign(:key_error, nil)

      {:error, message} ->
        Logger.error(
          "Failed to load the signing key of tenant #{socket.assigns.tenant_id}: #{message}"
        )

        socket |> assign(:key, nil) |> assign(:key_error, message)
    end
  end

  defp notify_parent(msg), do: send(self(), {:signing_keys_tab_notify, msg})

  @impl true
  def render(assigns) do
    ~H"""
    <div id="signing-keys-tab">
      <.alternera_section
        title="Signing keys"
        description="Alternera signs with these: the token endpoint's access tokens and the Alternera-Client token a Pass client identity step adds. Upstreams verify both with the key set below."
      >
        <:action>
          <.alternera_button
            type="button"
            id="rotate-client-identity-token-key"
            variant="secondary"
            phx-click="rotate_key"
            phx-target={@myself}
            data-confirm="Make a new signing key? The old one stops signing and stays published for a day, so tokens it signed keep working."
          >
            <.icon name="hero-arrow-path" class="w-4 h-4 mr-1" /> Rotate key
          </.alternera_button>
        </:action>

        <.callout :if={@key_error} id="client-identity-token-key-error" kind={:error} class="mb-4">
          Could not read the signing key: {@key_error}
        </.callout>

        <div class="space-y-4">
          <div>
            <span class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
              Issuer
            </span>
            <.code_block
              id="client-identity-token-issuer"
              title="Copy issuer"
              label="Issuer"
              phx-no-format
            >{@issuer}</.code_block>
            <p class="mt-1 text-xs text-gray-500 dark:text-gray-300">
              The token's iss.
            </p>
          </div>

          <div>
            <span class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
              Key set URL
            </span>
            <.code_block
              id="client-identity-token-key-set-url"
              title="Copy key set URL"
              label="Key set URL"
              phx-no-format
            >{@key_set_url}</.code_block>
            <p class="mt-1 text-xs text-gray-500 dark:text-gray-300">
              The public keys, current and recently retired, as a JSON Web Key Set.
            </p>
          </div>

          <div id="client-identity-token-current-key">
            <span class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
              Current key
            </span>
            <%= if @key do %>
              <.alternera_detail_list layout="grid" cols={3}>
                <:item label="Key id" class="font-mono break-all">{@key.kid}</:item>
                <:item label="Algorithm" class="font-mono">{@key.algorithm}</:item>
                <:item label="Created">{format_created(@key.inserted_at)}</:item>
              </.alternera_detail_list>
            <% else %>
              <p
                :if={!@key_error}
                id="client-identity-token-no-key"
                class="text-sm text-gray-600 dark:text-gray-400"
              >
                No key yet: one is made the first time a Pass client identity step signs.
              </p>
            <% end %>
          </div>
        </div>
      </.alternera_section>
    </div>
    """
  end
end
