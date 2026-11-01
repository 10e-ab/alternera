defmodule AlterneraProxyWeb.PipelinesLive.ReleasesTab do
  @moduledoc """
  The Releases tab of the Pipelines page
  (`/pipelines?pipelines_tab=releases`): the tenant's release control
  (`Pipelines.Releases`), what is saved but not released, who may preview
  it, and the log of releases with Roll back.

  The parent passes `tenant_id`, `current_user`, `timezone` and
  `write_access`. Writes are checked in every `handle_event`, and carry the
  user as the actor for the resources' policies. A new preview token is
  held in the assigns until the next one: only its hash is stored, so this
  render is the only time it is seen.
  """
  use AlterneraProxyWeb, :live_component

  import AlterneraProxyWeb.Components.EnabledSwitch, only: [switch_button: 1]

  require Ash.Query
  require Logger

  alias AlterneraProxy.Accounts.ProxyUser
  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Pipelines.Releases
  alias AlterneraProxyWeb.PipelineWriteAccess
  alias AlterneraProxyWeb.ProxyMonitor.Shared.FormatHelpers

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:tenant_id, nil)
     |> assign(:new_token, nil)
     |> assign(:chosen, MapSet.new())}
  end

  @impl true
  def update(assigns, socket) do
    tenant_changed? = assigns.tenant_id != socket.assigns.tenant_id

    socket =
      socket
      |> assign(:current_user, assigns.current_user)
      |> assign(:timezone, assigns.timezone)
      |> assign(:write_access, assigns.write_access)
      |> assign(:can_write, PipelineWriteAccess.granted?(assigns.write_access))
      |> assign(:tenant_id, assigns.tenant_id)

    {:ok, if(tenant_changed?, do: load(socket), else: socket)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="pipelines-releases-tab" class="w-full space-y-6">
      <div class="flex justify-between items-start gap-4">
        <p class="text-sm text-gray-600 dark:text-gray-300">
          With release control on, a saved or imported pipeline stays a candidate until you release it.
        </p>
        <.help_link topic={:pipeline_releases} />
      </div>

      <div :if={@tenant} class="alternera-card p-4 flex items-center justify-between gap-4">
        <div>
          <div class="text-sm font-medium text-gray-900 dark:text-gray-100">Release control</div>
          <p class="text-xs text-gray-500 dark:text-gray-300">
            {if @tenant.release_control,
              do: "Saves wait for a release.",
              else: "Saves go live at once."}
          </p>
        </div>
        <.switch_button
          id="pipelines-releases-control"
          checked={@tenant.release_control}
          disabled={!@can_write}
          phx-click="toggle_control"
          phx-target={@myself}
          data-confirm={
            if @tenant.release_control and @unreleased != [],
              do: "Everything saved goes live now, unreleased changes included. Turn it off?"
          }
        />
      </div>

      <%= if @tenant && @tenant.release_control do %>
        <.alternera_section title="Not released">
          <p :if={@unreleased == []} class="text-sm text-gray-500 dark:text-gray-300">
            Everything saved is released.
          </p>
          <.form
            :if={@unreleased != []}
            for={%{}}
            id="pipelines-releases-form"
            phx-submit="release"
            phx-change="choose"
            phx-target={@myself}
            class="space-y-3"
          >
            <table class="alternera-table alternera-table-plain text-sm">
              <thead>
                <tr>
                  <th class="w-8"></th>
                  <th>Pipeline</th>
                  <th>Released</th>
                  <th>Saved</th>
                </tr>
              </thead>
              <tbody>
                <tr :for={pipeline <- @unreleased} id={"pipelines-releases-row-#{pipeline.id}"}>
                  <td>
                    <input
                      type="checkbox"
                      class="alternera-check"
                      name="pipeline_ids[]"
                      value={pipeline.id}
                      checked={MapSet.member?(@chosen, pipeline.id)}
                      aria-label={"Release #{pipeline.name}"}
                    />
                  </td>
                  <td>
                    <.link
                      navigate={~p"/pipelines/#{pipeline.id}/flow"}
                      class="text-blue-600 dark:text-blue-300 hover:underline"
                    >
                      {pipeline.name}
                    </.link>
                  </td>
                  <td>
                    <%= if pipeline.released_revision do %>
                      {pipeline.released_revision}
                    <% else %>
                      <.alternera_badge color="blue">New</.alternera_badge>
                    <% end %>
                  </td>
                  <td>{pipeline.revision}</td>
                </tr>
              </tbody>
            </table>
            <div class="flex items-center gap-2">
              <input
                type="text"
                name="name"
                maxlength="200"
                placeholder="Release name (optional)"
                aria-label="Release name"
                class="alternera-input-sm w-72"
              />
              <button
                type="submit"
                id="pipelines-releases-release"
                disabled={!@can_write or MapSet.size(@chosen) == 0}
                class="alternera-btn alternera-btn-primary alternera-btn-sm"
                data-confirm="Everyone gets the chosen pipelines at their saved revision. Release?"
              >
                Release {MapSet.size(@chosen)}
              </button>
            </div>
          </.form>
        </.alternera_section>

        <.alternera_section title="Preview">
          <p class="text-sm text-gray-600 dark:text-gray-300 mb-3">
            A request with the token gets the saved pipelines; every other request gets the release. The token is removed before the request goes on.
          </p>
          <div :if={@new_token} class="mb-3 space-y-2">
            <.callout kind={:info}>Copy the token now: it is not shown again.</.callout>
            <.code_block id="pipelines-releases-token" phx-no-format>{Releases.header()}: {@new_token}</.code_block>
          </div>
          <div class="flex items-center gap-3 text-sm">
            <span id="pipelines-releases-token-state" class="text-gray-600 dark:text-gray-300">
              {token_state(@tenant, @timezone)}
            </span>
            <button
              :if={@can_write}
              type="button"
              id="pipelines-releases-new-token"
              phx-click="new_token"
              phx-target={@myself}
              class="alternera-btn alternera-btn-secondary alternera-btn-sm"
            >
              New token (24 hours)
            </button>
            <button
              :if={@can_write and @tenant.release_preview_expires_at}
              type="button"
              id="pipelines-releases-revoke-token"
              phx-click="revoke_token"
              phx-target={@myself}
              class="alternera-btn alternera-btn-danger-outline alternera-btn-sm"
            >
              Revoke
            </button>
          </div>

          <.form
            :if={@proxy_users_licensed and @proxy_users != []}
            for={%{}}
            id="pipelines-releases-proxy-users"
            phx-change="set_proxy_users"
            phx-target={@myself}
            class="mt-4"
          >
            <div class="text-sm font-medium text-gray-900 dark:text-gray-100 mb-1">
              Proxy users who always get the saved pipelines
            </div>
            <label :for={user <- @proxy_users} class="flex items-center gap-2 text-sm">
              <input
                type="checkbox"
                class="alternera-check"
                name="proxy_user_ids[]"
                value={user.id}
                checked={user.id in @tenant.release_preview_proxy_user_ids}
                disabled={!@can_write}
              />
              {user.display_name}
            </label>
          </.form>
        </.alternera_section>
      <% end %>

      <.alternera_section :if={@releases != []} title="Releases">
        <table class="alternera-table alternera-table-plain text-sm">
          <thead>
            <tr>
              <th>#</th>
              <th>Name</th>
              <th>When</th>
              <th>Pipelines</th>
              <th></th>
            </tr>
          </thead>
          <tbody>
            <tr :for={{release, index} <- Enum.with_index(@releases)} id={"release-#{release.id}"}>
              <td>{release.number}</td>
              <td>{release.name || "—"}</td>
              <td>{FormatHelpers.format_timestamp(release.inserted_at, @timezone)}</td>
              <td>{map_size(release.items)}</td>
              <td class="text-right">
                <span :if={index == 0} class="text-xs text-gray-500 dark:text-gray-300">current</span>
                <button
                  :if={index > 0 and @can_write and @tenant.release_control}
                  type="button"
                  id={"release-roll-back-#{release.id}"}
                  phx-click="roll_back"
                  phx-value-id={release.id}
                  phx-target={@myself}
                  data-confirm={"Everyone goes back to release #{release.number}. Roll back?"}
                  class="alternera-btn alternera-btn-danger-outline alternera-btn-xs"
                >
                  Roll back
                </button>
              </td>
            </tr>
          </tbody>
        </table>
      </.alternera_section>
    </div>
    """
  end

  @impl true
  def handle_event("toggle_control", _params, socket) do
    with_write(socket, "change release control", fn socket ->
      %{tenant: tenant, current_user: user} = socket.assigns

      result =
        if tenant.release_control,
          do: Releases.turn_off(tenant, user),
          else: Releases.turn_on(tenant, user)

      case result do
        {:ok, _tenant} -> socket |> assign(:new_token, nil) |> load()
        {:error, _logged} -> put_flash(socket, :error, "Release control could not be changed")
      end
    end)
  end

  def handle_event("choose", params, socket) do
    {:noreply, assign(socket, :chosen, MapSet.new(params["pipeline_ids"] || []))}
  end

  def handle_event("release", params, socket) do
    with_write(socket, "release pipelines", fn socket ->
      %{tenant_id: tenant_id, current_user: user} = socket.assigns
      name = params["name"] |> to_string() |> String.trim()

      case Releases.release(tenant_id, user,
             pipeline_ids: params["pipeline_ids"] || [],
             name: if(name != "", do: name)
           ) do
        {:ok, release} ->
          socket |> put_flash(:info, "Release #{release.number} is live") |> load()

        {:error, _logged} ->
          put_flash(socket, :error, "The pipelines could not be released")
      end
    end)
  end

  def handle_event("roll_back", %{"id" => id}, socket) do
    with_write(socket, "roll back a release", fn socket ->
      %{tenant_id: tenant_id, current_user: user} = socket.assigns

      case Releases.roll_back(tenant_id, id, user) do
        {:ok, release} ->
          socket |> put_flash(:info, "Release #{release.number} is live") |> load()

        {:error, _logged} ->
          put_flash(socket, :error, "The release could not be rolled back")
      end
    end)
  end

  def handle_event("new_token", _params, socket) do
    with_write(socket, "create a preview token", fn socket ->
      %{tenant: tenant, current_user: user} = socket.assigns

      case Releases.new_preview_token(tenant, user) do
        {:ok, token, tenant} -> socket |> assign(:tenant, tenant) |> assign(:new_token, token)
        {:error, _logged} -> put_flash(socket, :error, "The token could not be created")
      end
    end)
  end

  def handle_event("revoke_token", _params, socket) do
    with_write(socket, "revoke the preview token", fn socket ->
      %{tenant: tenant, current_user: user} = socket.assigns

      case Releases.revoke_preview_token(tenant, user) do
        {:ok, tenant} -> socket |> assign(:tenant, tenant) |> assign(:new_token, nil)
        {:error, _logged} -> put_flash(socket, :error, "The token could not be revoked")
      end
    end)
  end

  def handle_event("set_proxy_users", params, socket) do
    with_write(socket, "choose preview proxy users", fn socket ->
      %{tenant: tenant, current_user: user} = socket.assigns
      ids = params["proxy_user_ids"] || []

      if Licensing.feature_enabled?(:compiled_proxy_users) do
        case Releases.set_preview_proxy_users(tenant, ids, user) do
          {:ok, tenant} -> assign(socket, :tenant, tenant)
          {:error, _logged} -> put_flash(socket, :error, "The proxy users could not be saved")
        end
      else
        Logger.warning("[ReleasesTab] preview proxy users blocked: feature not licensed")
        socket
      end
    end)
  end

  defp with_write(socket, action, fun) do
    %{write_access: access, current_user: user, tenant_id: tenant_id} = socket.assigns

    if PipelineWriteAccess.granted?(access) do
      {:noreply, fun.(socket)}
    else
      PipelineWriteAccess.log_refusal("ReleasesTab #{action}", user, tenant_id, access)
      {:noreply, put_flash(socket, :error, PipelineWriteAccess.refusal_message(access, action))}
    end
  end

  defp load(socket) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    tenant = read_tenant(tenant_id, user)
    unreleased = list_or_empty(Releases.unreleased(tenant_id, user))

    socket
    |> assign(:tenant, tenant)
    |> assign(:unreleased, unreleased)
    |> assign(:chosen, MapSet.new(unreleased, & &1.id))
    |> assign(:releases, list_or_empty(Releases.list(tenant_id, user)))
    |> assign(:proxy_users_licensed, Licensing.feature_enabled?(:compiled_proxy_users))
    |> assign(:proxy_users, proxy_users(tenant_id, user))
  end

  defp list_or_empty({:ok, list}), do: list
  defp list_or_empty({:error, _logged}), do: []

  defp read_tenant(tenant_id, user) do
    case Ash.get(Tenant, tenant_id, actor: user) do
      {:ok, tenant} ->
        tenant

      {:error, error} ->
        Logger.error("Failed to read tenant #{tenant_id} for releases: #{inspect(error)}")
        nil
    end
  end

  defp proxy_users(tenant_id, user) do
    query = ProxyUser |> Ash.Query.filter(tenant_id == ^tenant_id)

    case Ash.read(query, actor: user, tenant: tenant_id) do
      {:ok, users} ->
        users

      {:error, error} ->
        Logger.error("Failed to read proxy users of #{tenant_id}: #{inspect(error)}")
        []
    end
  end

  defp token_state(%{release_preview_expires_at: nil}, _timezone), do: "No preview token."

  defp token_state(%{release_preview_expires_at: expires_at}, timezone) do
    verb =
      if DateTime.compare(expires_at, DateTime.utc_now()) == :gt, do: "Expires", else: "Expired"

    "#{verb} #{FormatHelpers.format_timestamp(expires_at, timezone)}."
  end
end
