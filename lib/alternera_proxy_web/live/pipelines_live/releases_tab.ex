defmodule AlterneraProxyWeb.PipelinesLive.ReleasesTab do
  @moduledoc """
  The Releases tab of the Pipelines page
  (`/pipelines?pipelines_tab=releases`): the tenant's release control
  (`Pipelines.Releases`), what is saved but not released, from which a
  release is made, who may preview, and the releases: a ready one is
  previewed, activated, exported or deleted, the others exported or rolled
  back to. With the Workbench on, Compare opens a comparison as a tab
  (`Workbench.ReleaseCompareItem`): a ready release or an earlier one against
  what is live (what Activate or Roll back changes), the active one against
  the release before it, and what is not released against what is live.

  The parent passes `tenant_id`, `current_user`, `timezone` and
  `write_access`. Writes are checked in every `handle_event`, and carry the
  user as the actor for the resources' policies. A new preview token is
  held in the assigns until the next one: only its hash is stored, so this
  render is the only time it is seen.
  """
  use AlterneraProxyWeb, :live_component

  import AlterneraProxyWeb.Components.EnabledSwitch, only: [switch_button: 1]

  # A component's own flash reaches the page only with a redirect, so its
  # outcomes are toasts (which also set the flash).
  import AlterneraProxyWeb.NotificationHelpers,
    only: [notify_success: 2, notify_error: 2, notify_info: 2]

  require Ash.Query
  require Logger

  alias AlterneraProxy.Accounts.ProxyUser
  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.ErrorMessage
  alias AlterneraProxy.ExportImport.Exporter
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.MaskingAccess
  alias AlterneraProxy.Pipelines.ApiDefinitions.ApiVersions
  alias AlterneraProxy.Pipelines.ApiDefinitions.DraftLinks
  alias AlterneraProxy.Pipelines.Releases
  alias AlterneraProxy.Pipelines.Semver
  alias AlterneraProxy.Pipelines.Triggers.Transfer
  alias AlterneraProxy.Pipelines.VariableManifest
  alias AlterneraProxy.Testing.ManifestVariables
  alias AlterneraProxyWeb.Components.VariableManifestForm
  alias AlterneraProxyWeb.PipelineWriteAccess
  alias AlterneraProxyWeb.ProxyMonitor.Shared.FormatHelpers
  alias AlterneraProxyWeb.Workbench
  alias AlterneraProxyWeb.Workbench.ReleaseCompareItem

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:tenant_id, nil)
     |> assign(:new_token, nil)
     |> assign(:chosen, MapSet.new())
     |> assign(:ready, [])
     |> assign(:add_to, nil)
     |> assign(:compare_with, "live")
     |> assign(:variable_checks, %{})
     |> assign(:variables_for, nil)
     |> assign(:added, [])
     |> assign(:call_graph, %{})
     |> assign(:proxy_user_filter, "")
     |> assign(:version, nil)
     |> assign(:version_errors, [])
     |> assign(:refusal, nil)
     |> assign(:control_refusal, nil)
     |> assign(:draft_links, %{})
     |> assign(:draft_links_of, nil)
     |> assign(:api_overview, [])
     |> assign(:api_names, %{})}
  end

  @impl true
  # Release settings changed elsewhere (`Releases` broadcasts it, the page
  # forwards it): the switches follow. A change of control changes what is
  # unreleased and the release list too, so that reads everything again;
  # the requirement alone keeps the pipelines the user has chosen. A
  # release made live anywhere (`:released`) reads everything again.
  def update(%{settings_changed: :released}, socket), do: {:ok, load(socket)}

  def update(%{settings_changed: :settings}, socket) do
    %{tenant_id: tenant_id, current_user: user, tenant: shown} = socket.assigns

    socket =
      case read_tenant(tenant_id, user) do
        nil ->
          socket

        %{release_control: control} = tenant when control == shown.release_control ->
          socket
          |> assign(:tenant, tenant)
          |> assign_draft_links(tenant, socket.assigns.unreleased)

        _changed ->
          load(socket)
      end

    {:ok, socket}
  end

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
    <div id="pipelines-releases-tab" class="w-full space-y-6" data-palette-section="Releases">
      <div class="flex justify-between items-start gap-4">
        <p class="text-sm text-gray-600 dark:text-gray-300">
          With release control on, a saved or imported pipeline stays a candidate until a release holding it is activated.
        </p>
        <.help_link topic={:pipeline_releases} />
      </div>

      <div :if={@tenant} class="alternera-card alternera-card-rows">
        <div class="p-4 flex items-center justify-between gap-4">
          <div>
            <div
              id="pipelines-releases-control-label"
              class="text-sm font-medium text-gray-900 dark:text-gray-100"
            >
              Release control
            </div>
            <p class="text-xs text-gray-500 dark:text-gray-300">
              {if @tenant.release_control,
                do: "Saves wait for a release to be activated.",
                else: "Saves go live at once."}
            </p>
          </div>
          <.switch_button
            id="pipelines-releases-control"
            aria-labelledby="pipelines-releases-control-label"
            checked={@tenant.release_control}
            disabled={!@can_write}
            phx-click="toggle_control"
            phx-value-on={to_string(!@tenant.release_control)}
            phx-target={@myself}
            data-confirm={
              if @tenant.release_control and @unreleased != [],
                do: "Everything saved goes live now, unreleased changes included. Turn it off?"
            }
          />
        </div>
      </div>

      <.callout :if={@control_refusal} id="pipelines-releases-control-refusal" kind={:error}>
        <:title>{@control_refusal.title}</:title>
        {@control_refusal.message}
      </.callout>

      <%= if @tenant && @tenant.release_control do %>
        <.alternera_section title="Not released">
          <p :if={@unreleased == []} class="text-sm text-gray-500 dark:text-gray-300">
            Everything saved is released.
          </p>
          <.form
            :if={@unreleased != []}
            for={%{}}
            id="pipelines-releases-form"
            phx-submit="create_release"
            phx-change="choose"
            phx-target={@myself}
            class="space-y-3"
          >
            <table class="alternera-table alternera-table-plain text-sm">
              <thead>
                <tr>
                  <th class="w-8">
                    <input
                      type="checkbox"
                      id="pipelines-releases-all"
                      name="all"
                      value="true"
                      class="alternera-check"
                      checked={all_chosen?(@chosen, @unreleased ++ @added)}
                      aria-label="Include all"
                      title="Tick or untick them all"
                    />
                  </th>
                  <th>Pipeline</th>
                  <th>Released</th>
                  <th>Saved</th>
                </tr>
              </thead>
              <tbody>
                <tr
                  :for={pipeline <- @unreleased ++ @added}
                  id={"pipelines-releases-row-#{pipeline.id}"}
                >
                  <td>
                    <input
                      type="checkbox"
                      class="alternera-check"
                      name="pipeline_ids[]"
                      value={pipeline.id}
                      checked={MapSet.member?(@chosen, pipeline.id)}
                      aria-label={"Include #{pipeline.name}"}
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
            <% outside = Releases.calls_outside(@call_graph, @chosen) %>
            <.callout :if={outside != []} kind={:warning}>
              <:title>Calls outside this release</:title>
              <div id="pipelines-releases-calls-outside">
                <p :for={call <- outside}>
                  {Enum.join(call.by, ", ")} calls {call.called.name}.
                </p>
                <p class="mt-1">
                  They run what is live when activated here, and are not in an exported file.
                </p>
                <button
                  type="button"
                  id="pipelines-releases-add-calls"
                  phx-click="add_calls"
                  phx-target={@myself}
                  class="alternera-btn alternera-btn-secondary alternera-btn-xs mt-2"
                >
                  Add to this release
                </button>
              </div>
            </.callout>
            <% draft_links = chosen_draft_links(@draft_links, @unreleased, @chosen) %>
            <.callout
              :if={draft_links != []}
              id="pipelines-releases-draft-links"
              kind={:warning}
            >
              <:title>A release of these is refused: steps read no released API version</:title>
              <ul class="list-disc pl-5">
                <li :for={link <- draft_links}>{link}</li>
              </ul>
              <p class="mt-1">
                A release uses released API versions only. Release the API and make a version active, or leave the step's version empty to follow the Active version.
              </p>
            </.callout>
            <div
              :if={api_rows(@api_overview) != []}
              id="pipelines-releases-api-versions"
              class="text-sm"
            >
              <div class="font-medium text-gray-900 dark:text-gray-100">
                API versions this release uses
              </div>
              <ul class="mt-1 space-y-0.5 text-gray-700 dark:text-gray-200">
                <li
                  :for={row <- api_rows(@api_overview)}
                  id={"pipelines-releases-api-version-#{row.id}"}
                >
                  {api_row_text(row)}
                </li>
              </ul>
            </div>
            <% drafts = Enum.filter(api_rows(@api_overview), &(&1.active && &1.draft_changed)) %>
            <.callout :if={drafts != []} id="pipelines-releases-api-drafts" kind={:warning}>
              <:title>Draft changes this release leaves out</:title>
              <p :for={row <- drafts} id={"pipelines-releases-api-draft-#{row.id}"}>
                {row.name}: the draft has changes that are not in {row.active}. This release will not include them.
              </p>
            </.callout>
            <.callout :if={@refusal} id="pipelines-releases-refusal" kind={:error}>
              <:title>{@refusal.title}</:title>
              {@refusal.message}
            </.callout>
            <div class="flex flex-wrap items-start gap-2">
              <div id="pipelines-releases-version-field">
                <div class="flex items-center gap-1">
                  <input
                    type="text"
                    id="pipelines-releases-version"
                    name="version"
                    value={@version}
                    maxlength="40"
                    placeholder="1.0.0"
                    aria-label="Release version"
                    aria-invalid={@version_errors != [] && "true"}
                    aria-describedby={@version_errors != [] && "pipelines-releases-version-errors"}
                    title="MAJOR.MINOR.PATCH, unique among the releases"
                    class={[
                      "alternera-input-sm w-28 font-mono",
                      @version_errors != [] && "alternera-input-error"
                    ]}
                  />
                  <button
                    :for={part <- ~w(patch minor major)}
                    type="button"
                    id={"pipelines-releases-version-#{part}"}
                    phx-click="suggest_version"
                    phx-value-part={part}
                    phx-target={@myself}
                    title={"Fill in the next #{part}: #{next_version(@releases, part)}"}
                    class="alternera-btn alternera-btn-secondary alternera-btn-xs"
                  >
                    {String.capitalize(part)}
                  </button>
                </div>
                <p
                  :if={@version_errors != []}
                  id="pipelines-releases-version-errors"
                  class="mt-1 text-xs text-red-600 dark:text-red-400"
                >
                  {Enum.join(@version_errors, "; ")}
                </p>
              </div>
              <input
                type="text"
                name="name"
                maxlength="200"
                placeholder="Release name (optional)"
                aria-label="Release name"
                class="alternera-input-sm w-72"
              />
              <input
                type="text"
                name="note"
                maxlength="5000"
                placeholder="Note (optional)"
                aria-label="Release note"
                class="alternera-input-sm flex-1"
              />
              <button
                type="submit"
                id="pipelines-releases-create"
                disabled={!@can_write or MapSet.size(@chosen) == 0}
                class="alternera-btn alternera-btn-primary alternera-btn-sm"
              >
                Create release ({MapSet.size(@chosen)})
              </button>
            </div>
            <div :if={@ready != []} class="flex items-center gap-2">
              <select
                name="add_to"
                id="pipelines-releases-add-to"
                aria-label="Ready release to add the ticked pipelines to"
                class="alternera-input-sm w-72"
              >
                <option :for={release <- @ready} value={release.id} selected={release.id == @add_to}>
                  {Releases.label(release)}
                </option>
              </select>
              <button
                type="button"
                id="pipelines-releases-add"
                phx-click="add_to_release"
                phx-target={@myself}
                disabled={!@can_write or MapSet.size(@chosen) == 0}
                title="Pin the ticked pipelines, as saved now, in this ready release"
                class="alternera-btn alternera-btn-secondary alternera-btn-sm"
              >
                Add to release ({MapSet.size(@chosen)})
              </button>
            </div>
            <div class="flex flex-wrap items-center justify-between gap-2">
              <p class="text-xs text-gray-500 dark:text-gray-300">
                A release pins these pipelines as they are saved now. Nothing goes live until you activate it.
              </p>
              <div :if={@workbench?} class="flex items-center gap-2">
                <button
                  type="button"
                  id="pipelines-releases-compare-selected"
                  phx-click="compare_selected"
                  phx-target={@myself}
                  disabled={MapSet.size(@chosen) == 0}
                  title="What releasing the ticked pipelines would change, against the side chosen beside it"
                  class="alternera-btn alternera-btn-secondary alternera-btn-xs"
                >
                  Compare selected ({MapSet.size(@chosen)}) with
                </button>
                <select
                  name="compare_with"
                  id="pipelines-releases-compare-with"
                  aria-label="What to compare the ticked pipelines with"
                  class="alternera-input-xs w-56"
                >
                  <option
                    :for={{label, value} <- compare_with_options(@releases, @current_id)}
                    value={value}
                    selected={value == @compare_with}
                  >
                    {label}
                  </option>
                </select>
              </div>
            </div>
          </.form>
        </.alternera_section>

        <.alternera_section title="Preview">
          <.form
            for={%{}}
            id="pipelines-releases-preview-target"
            phx-change="set_preview_target"
            phx-target={@myself}
            class="mb-3 flex items-center gap-3 text-sm"
          >
            <label for="pipelines-releases-preview-choice" class="text-gray-600 dark:text-gray-300">
              Preview traffic gets
            </label>
            <.input
              type="select"
              id="pipelines-releases-preview-choice"
              name="release_id"
              value={@tenant.release_preview_release_id || ""}
              options={preview_options(@releases, @current_id)}
              control_size="sm"
              class="w-72"
              disabled={!@can_write}
            />
          </.form>
          <p class="text-sm text-gray-600 dark:text-gray-300 mb-3">
            Every other request gets what is live. The token is removed before the request goes on.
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
              New token (30 days)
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
              Proxy users who always get the preview
            </div>
            <input
              type="text"
              id="pipelines-releases-proxy-user-filter"
              name="proxy_user_filter"
              value={@proxy_user_filter}
              phx-debounce="150"
              autocomplete="off"
              placeholder="Filter proxy users"
              aria-label="Filter proxy users"
              class="alternera-input-sm w-72 mb-2"
            />
            <%!-- Filtered rows are hidden, not left out: a checkbox that is
                 not rendered would not post, and would lose its user. --%>
            <div
              id="pipelines-releases-proxy-user-list"
              class="h-56 overflow-y-auto border border-gray-200 dark:border-gray-700 rounded-md divide-y divide-gray-100 dark:divide-gray-700"
            >
              <p
                :if={not Enum.any?(@proxy_users, &matches_filter?(&1, @proxy_user_filter))}
                id="pipelines-releases-proxy-users-none"
                class="px-3 py-2 text-sm text-gray-500 dark:text-gray-300"
              >
                No proxy users match the filter.
              </p>
              <label
                :for={user <- @proxy_users}
                id={"pipelines-releases-proxy-user-#{user.id}"}
                class={[
                  "items-center gap-2 px-3 py-2 text-sm",
                  if(matches_filter?(user, @proxy_user_filter), do: "flex", else: "hidden")
                ]}
              >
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
            </div>
          </.form>
        </.alternera_section>
      <% end %>

      <.alternera_section :if={@releases != []} title="Releases">
        <table class="alternera-table alternera-table-plain text-sm">
          <thead>
            <tr>
              <th>#</th>
              <th>Version</th>
              <th>Name</th>
              <th>Status</th>
              <th>When</th>
              <th>Pipelines</th>
              <th><span class="sr-only">Actions</span></th>
            </tr>
          </thead>
          <tbody>
            <tr
              :for={release <- @releases}
              id={"release-#{release.id}"}
              data-palette-scope={String.capitalize(ref(release))}
            >
              <td>{release.number}</td>
              <td id={"release-version-#{release.id}"} class="font-mono">
                {release.version || "—"}
              </td>
              <td>
                {release.name || "—"}
                <span
                  :if={release.imported_from}
                  class="ml-1 text-xs text-gray-500 dark:text-gray-300"
                >
                  imported
                </span>
                <div
                  :if={release.api_versions not in [nil, %{}]}
                  id={"release-apis-#{release.id}"}
                  class="text-xs text-gray-500 dark:text-gray-300"
                >
                  APIs: {api_versions_text(release, @api_names)}
                </div>
              </td>
              <td id={"release-status-#{release.id}"}>
                <.alternera_badge :if={status(release, @current_id) == :ready} color="blue">
                  Ready
                </.alternera_badge>
                <.alternera_badge
                  :if={missing_count(@variable_checks, release) > 0}
                  id={"release-needs-variables-#{release.id}"}
                  color="orange"
                  title="Activate is refused until these tenant variables are defined"
                >
                  {needs_text(missing_count(@variable_checks, release))}
                </.alternera_badge>
                <.alternera_badge :if={status(release, @current_id) == :active} color="green">
                  Active
                </.alternera_badge>
                <.alternera_badge :if={status(release, @current_id) == :earlier} color="gray">
                  Earlier
                </.alternera_badge>
              </td>
              <td>
                {FormatHelpers.format_timestamp(
                  release.activated_at || release.inserted_at,
                  @timezone
                )}
              </td>
              <td>{map_size(release.selection)}</td>
              <td class="text-right space-x-1 whitespace-nowrap">
                <% compare = compare_sides(release, @current_id, @previous_id) %>
                <button
                  :if={@workbench? and compare}
                  type="button"
                  id={"release-compare-#{release.id}"}
                  phx-click="compare"
                  phx-value-from={elem(compare, 0)}
                  phx-value-to={elem(compare, 1)}
                  phx-target={@myself}
                  title={compare_title(release, @current_id)}
                  class="alternera-btn alternera-btn-secondary alternera-btn-xs"
                >
                  Compare
                </button>
                <%= if status(release, @current_id) == :ready and @can_write and @tenant.release_control and
                         missing_count(@variable_checks, release) > 0 do %>
                  <button
                    type="button"
                    id={"release-variables-#{release.id}"}
                    phx-click="open_variables"
                    phx-value-id={release.id}
                    phx-target={@myself}
                    class="alternera-btn alternera-btn-primary alternera-btn-xs"
                  >
                    Activate…
                  </button>
                <% end %>
                <%= if status(release, @current_id) == :ready and @can_write and @tenant.release_control and
                         missing_count(@variable_checks, release) == 0 do %>
                  <button
                    type="button"
                    id={"release-activate-#{release.id}"}
                    phx-click="activate"
                    phx-value-id={release.id}
                    phx-target={@myself}
                    data-confirm={"Everyone gets #{ref(release)}'s pipelines. Activate?"}
                    class="alternera-btn alternera-btn-primary alternera-btn-xs"
                  >
                    Activate
                  </button>
                <% end %>
                <button
                  type="button"
                  id={"release-export-#{release.id}"}
                  phx-click="export"
                  phx-value-id={release.id}
                  phx-target={@myself}
                  class="alternera-btn alternera-btn-secondary alternera-btn-xs"
                >
                  Export
                </button>
                <button
                  :if={status(release, @current_id) == :ready and @can_write}
                  type="button"
                  id={"release-delete-#{release.id}"}
                  phx-click="discard"
                  phx-value-id={release.id}
                  phx-target={@myself}
                  data-confirm={"Delete #{ref(release)}? The saved pipelines stay."}
                  class="alternera-btn alternera-btn-danger-outline alternera-btn-xs"
                >
                  Delete
                </button>
                <button
                  :if={
                    status(release, @current_id) == :earlier and @can_write and
                      @tenant.release_control
                  }
                  type="button"
                  id={"release-roll-back-#{release.id}"}
                  phx-click="roll_back"
                  phx-value-id={release.id}
                  phx-target={@myself}
                  data-confirm={roll_back_confirm(release, @api_names)}
                  class="alternera-btn alternera-btn-danger-outline alternera-btn-xs"
                >
                  Roll back
                </button>
              </td>
            </tr>
          </tbody>
        </table>
      </.alternera_section>

      <% panel = variables_panel(assigns) %>
      <%!-- Below the releases list, out of view of the row's Activate…:
           it brings itself into view when it opens, and again for another
           release (the id carries it), not on a save. --%>
      <div
        :if={panel}
        id={"release-variables-panel-#{panel.release.id}"}
        class="scroll-mt-20"
        phx-mounted={JS.dispatch("alternera:scroll-into-view")}
      >
        <.alternera_section
          title={"#{Releases.label(panel.release)} needs tenant variables"}
          description="Its pipelines reference these. Activate is refused while any is missing or of the other kind; a differing value is yours to update or keep."
        >
          <VariableManifestForm.variables_form
            id="release-variables-form"
            items={panel.items}
            unseen={panel.unseen}
            submit="save_variables"
            target={@myself}
          >
            <:actions>
              <button
                type="button"
                id="release-variables-close"
                phx-click="close_variables"
                phx-target={@myself}
                class="alternera-btn alternera-btn-outline mr-auto"
              >
                Close
              </button>
              <button
                type="submit"
                id="release-variables-save"
                class="alternera-btn alternera-btn-secondary"
              >
                Save variables
              </button>
              <button
                type="button"
                id="release-variables-activate"
                phx-click="activate"
                phx-value-id={panel.release.id}
                phx-target={@myself}
                disabled={VariableManifest.missing(panel.items) != []}
                title={
                  if VariableManifest.missing(panel.items) != [],
                    do: "Fill in the missing variables first"
                }
                data-confirm={"Everyone gets #{ref(panel.release)}'s pipelines. Activate?"}
                class="alternera-btn alternera-btn-primary"
              >
                Activate
              </button>
            </:actions>
          </VariableManifestForm.variables_form>
        </.alternera_section>
      </div>
    </div>
    """
  end

  @impl true
  # A switch sends the state it asks for (`on`), and the handler reads the
  # tenant afresh: the API or an agent may have switched it since the tab
  # drew it, and turning control on again would make another release.
  def handle_event("toggle_control", params, socket) do
    with_write(socket, "change release control", fn socket ->
      %{tenant_id: tenant_id, current_user: user} = socket.assigns
      on = wanted(params, !socket.assigns.tenant.release_control)

      result =
        case read_tenant(tenant_id, user) do
          nil -> {:error, "the tenant could not be read"}
          %{release_control: ^on} = tenant -> {:ok, tenant}
          tenant when on -> Releases.turn_on(tenant, user)
          tenant -> Releases.turn_off(tenant, user)
        end

      case result do
        {:ok, _tenant} ->
          socket |> assign(:new_token, nil) |> assign(:control_refusal, nil) |> load()

        {:error, error} ->
          {_version, message} = refusal_messages(error)

          assign(
            socket,
            :control_refusal,
            refusal("Release control could not be changed", message)
          )
      end
    end)
  end

  def handle_event("choose", params, socket) do
    %{unreleased: unreleased, added: added} = socket.assigns

    chosen =
      case {params["_target"], params["all"]} do
        {["all"], "true"} -> MapSet.new(unreleased ++ added, & &1.id)
        {["all"], _unticked} -> MapSet.new()
        _row -> MapSet.new(params["pipeline_ids"] || [])
      end

    {:noreply,
     socket
     |> assign(:chosen, chosen)
     |> assign(:version, Map.get(params, "version", socket.assigns.version))
     |> assign(:add_to, params["add_to"] || socket.assigns.add_to)
     |> assign(:compare_with, params["compare_with"] || socket.assigns.compare_with)}
  end

  def handle_event("add_to_release", _params, socket) do
    with_write(socket, "add to a release", fn socket ->
      %{tenant_id: tenant_id, current_user: user, chosen: chosen, add_to: id} = socket.assigns

      if is_nil(id) or MapSet.size(chosen) == 0 do
        socket
      else
        case Releases.change_selection(tenant_id, id, user, add: MapSet.to_list(chosen)) do
          {:ok, release} ->
            socket
            |> notify_success(
              "#{Releases.label(release)} now holds #{map_size(release.selection)}"
            )
            |> load()

          {:error, error} ->
            {_version, message} = refusal_messages(error)

            socket
            |> assign(:version_errors, [])
            |> assign(
              :refusal,
              refusal("The pipelines could not be added to the release", message)
            )
        end
      end
    end)
  end

  def handle_event("add_calls", _params, socket) do
    %{call_graph: graph, chosen: chosen, unreleased: unreleased, added: added} = socket.assigns
    called = graph |> Releases.calls_outside(chosen) |> Enum.map(& &1.called)
    listed = MapSet.new(unreleased ++ added, &to_string(&1.id))

    {:noreply,
     socket
     |> assign(:added, added ++ Enum.reject(called, &MapSet.member?(listed, to_string(&1.id))))
     |> assign(:chosen, Enum.into(called, chosen, & &1.id))}
  end

  def handle_event("create_release", params, socket) do
    with_write(socket, "create a release", fn socket ->
      %{tenant_id: tenant_id, current_user: user} = socket.assigns

      version = text(params["version"])

      case Releases.create(tenant_id, user,
             pipeline_ids: params["pipeline_ids"] || [],
             version: version,
             name: text(params["name"]),
             note: text(params["note"])
           ) do
        {:ok, release} ->
          socket |> notify_success("#{Releases.label(release)} is ready") |> load()

        # Logged by `Releases.create/3`; the version field shows its own
        # errors, the callout every other reason in full.
        {:error, error} ->
          {version_errors, message} = refusal_messages(error)

          socket
          |> assign(:version, version)
          |> assign(:version_errors, version_errors)
          |> assign(:refusal, refusal("The release could not be created", message))
      end
    end)
  end

  def handle_event("suggest_version", %{"part" => part}, socket) do
    {:noreply,
     socket
     |> assign(:version, next_version(socket.assigns.releases, part))
     |> assign(:version_errors, [])}
  end

  def handle_event("compare_selected", _params, socket) do
    if MapSet.size(socket.assigns.chosen) == 0 do
      {:noreply, socket}
    else
      key =
        ReleaseCompareItem.workbench_key(
          socket.assigns.compare_with,
          ReleaseCompareItem.pick_side(socket.assigns.chosen)
        )

      {:noreply, Workbench.open_or_queue(socket, key)}
    end
  end

  def handle_event("compare", %{"from" => from, "to" => to}, socket) do
    {:noreply, Workbench.open_or_queue(socket, ReleaseCompareItem.workbench_key(from, to))}
  end

  def handle_event("activate", %{"id" => id}, socket) do
    with_write(socket, "activate a release", fn socket ->
      %{tenant: tenant, current_user: user} = socket.assigns

      case Releases.activate(tenant, id, user) do
        {:ok, release} ->
          socket
          |> assign(:variables_for, nil)
          |> notify_success("#{Releases.label(release)} is live")
          |> load()

        # The variables changed since the page was drawn: the forms open.
        {:error, {:missing_variables, missing}} ->
          socket
          |> load()
          |> assign(:variables_for, id)
          |> notify_error("The release #{VariableManifest.missing_text(missing)}")

        {:error, {:trigger_kinds, clashes}} ->
          notify_error(
            socket,
            "The release could not be activated: " <> Transfer.clash_text(clashes)
          )

        # A draft link refused (a release uses released API versions), or
        # another check of the release: its reason, as Create release says.
        {:error, %Ash.Error.Invalid{} = error} ->
          {_version, message} = refusal_messages(error)
          notify_error(socket, activation_refused(message))

        {:error, _logged} ->
          notify_error(socket, "The release could not be activated")
      end
    end)
  end

  def handle_event("open_variables", %{"id" => id}, socket),
    do: {:noreply, socket |> assign(:variables_for, id) |> refresh_check(id)}

  def handle_event("close_variables", _params, socket),
    do: {:noreply, assign(socket, :variables_for, nil)}

  def handle_event("save_variables", params, socket) do
    with_write(socket, "save tenant variables", fn socket ->
      %{tenant_id: tenant_id, current_user: user, variables_for: id} = socket.assigns
      {items, _unseen} = Map.get(socket.assigns.variable_checks, id, {[], []})
      writes = VariableManifest.writes(items, Map.get(params, "variables", %{}))
      result = ManifestVariables.apply(tenant_id, user, writes)

      socket = refresh_check(socket, id)

      case result do
        %{failed: []} when writes == [] ->
          notify_info(socket, "Nothing to save: every field is empty or unticked")

        %{failed: []} ->
          notify_success(socket, "Variables saved")

        %{failed: failed} ->
          notify_error(
            socket,
            Enum.map_join(failed, "; ", &"#{&1.name} was not saved: #{&1.message}")
          )
      end
    end)
  end

  def handle_event("discard", %{"id" => id}, socket) do
    with_write(socket, "delete a release", fn socket ->
      %{tenant: tenant, current_user: user} = socket.assigns

      case Releases.discard(tenant, id, user) do
        :ok -> socket |> notify_success("Release deleted") |> load()
        {:error, _logged} -> notify_error(socket, "The release could not be deleted")
      end
    end)
  end

  def handle_event("set_preview_target", %{"release_id" => id}, socket) do
    with_write(socket, "aim the preview", fn socket ->
      %{tenant: tenant, current_user: user} = socket.assigns

      case Releases.set_preview_release(tenant, text(id), user) do
        {:ok, tenant} -> assign(socket, :tenant, tenant)
        {:error, _logged} -> notify_error(socket, "The preview could not be changed")
      end
    end)
  end

  def handle_event("export", %{"id" => id}, socket) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns
    scope = MaskingAccess.scope(user, tenant_id)

    with {:ok, release} <- Releases.get(tenant_id, id, user),
         {:ok, exported} <- Exporter.export_release(release, scope) do
      {:noreply,
       push_event(socket, "download", %{
         filename: "release-#{release.version || release.number}.yaml",
         content: exported |> Exporter.to_yaml() |> Base.encode64(),
         content_type: "application/x-yaml"
       })}
    else
      {:error, _logged} ->
        {:noreply, notify_error(socket, "The release could not be exported")}
    end
  end

  def handle_event("roll_back", %{"id" => id}, socket) do
    with_write(socket, "roll back a release", fn socket ->
      %{tenant_id: tenant_id, current_user: user} = socket.assigns

      case Releases.roll_back(tenant_id, id, user) do
        {:ok, release} ->
          socket |> notify_success("#{Releases.label(release)} is live") |> load()

        {:error, _logged} ->
          notify_error(socket, "The release could not be rolled back")
      end
    end)
  end

  def handle_event("new_token", _params, socket) do
    with_write(socket, "create a preview token", fn socket ->
      %{tenant: tenant, current_user: user} = socket.assigns

      case Releases.new_preview_token(tenant, user) do
        {:ok, token, tenant} -> socket |> assign(:tenant, tenant) |> assign(:new_token, token)
        {:error, _logged} -> notify_error(socket, "The token could not be created")
      end
    end)
  end

  def handle_event("revoke_token", _params, socket) do
    with_write(socket, "revoke the preview token", fn socket ->
      %{tenant: tenant, current_user: user} = socket.assigns

      case Releases.revoke_preview_token(tenant, user) do
        {:ok, tenant} -> socket |> assign(:tenant, tenant) |> assign(:new_token, nil)
        {:error, _logged} -> notify_error(socket, "The token could not be revoked")
      end
    end)
  end

  def handle_event(
        "set_proxy_users",
        %{"_target" => ["proxy_user_filter"], "proxy_user_filter" => filter},
        socket
      ) do
    {:noreply, assign(socket, :proxy_user_filter, filter)}
  end

  def handle_event("set_proxy_users", params, socket) do
    with_write(socket, "choose preview proxy users", fn socket ->
      %{tenant: tenant, current_user: user} = socket.assigns
      ids = params["proxy_user_ids"] || []

      if Licensing.feature_enabled?(:compiled_proxy_users) do
        case Releases.set_preview_proxy_users(tenant, ids, user) do
          {:ok, tenant} -> assign(socket, :tenant, tenant)
          {:error, _logged} -> notify_error(socket, "The proxy users could not be saved")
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
      {:noreply, notify_error(socket, PipelineWriteAccess.refusal_message(access, action))}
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
    |> assign(:added, [])
    |> assign_call_graph(tenant_id, user)
    |> assign_releases(list_or_empty(Releases.list(tenant_id, user)))
    |> assign_version_suggestion()
    |> assign(:proxy_users_licensed, Licensing.feature_enabled?(:compiled_proxy_users))
    |> assign(:proxy_users, proxy_users(tenant_id, user))
    |> assign(:workbench?, Workbench.enabled?())
    |> assign_api_overview(tenant_id)
    |> assign_draft_links(tenant, unreleased)
  end

  # Every API's Active and Live version, and whether its draft holds
  # changes the Active one does not (`ApiVersions.overview/1`): the versions
  # a new release takes, and the names the releases' recorded versions are
  # shown by. Read when the tab loads, and again after each change it makes.
  defp assign_api_overview(socket, tenant_id) do
    case ApiVersions.overview(tenant_id) do
      {:ok, rows} ->
        socket
        |> assign(:api_overview, rows)
        |> assign(:api_names, Map.new(rows, &{&1.id, &1.name}))

      # Logged by `overview/1`.
      :error ->
        socket |> assign(:api_overview, []) |> assign(:api_names, %{})
    end
  end

  # The APIs a new release would record or that live traffic reads.
  defp api_rows(overview), do: Enum.filter(overview, &(&1.active || &1.live))

  defp api_row_text(%{name: name, active: nil, live: live}),
    do: "#{name}: no Active version (live now: #{live})"

  defp api_row_text(%{name: name, active: active, live: active}),
    do: "#{name} #{active} (live now)"

  defp api_row_text(%{name: name, active: active, live: nil}),
    do: "#{name} #{active} (none live now)"

  defp api_row_text(%{name: name, active: active, live: live}),
    do: "#{name} #{active} (live now: #{live})"

  # A release's recorded API versions in a line, by name.
  defp api_versions_text(release, names) do
    release.api_versions
    |> ApiVersions.named(names)
    |> Enum.map_join(", ", &"#{&1.api_definition} #{&1.version}")
  end

  defp roll_back_confirm(%{api_versions: versions} = release, _names)
       when versions in [nil, %{}],
       do: "Everyone goes back to #{ref(release)}. Roll back?"

  defp roll_back_confirm(release, names),
    do:
      "Everyone goes back to #{ref(release)} and its API versions: " <>
        "#{api_versions_text(release, names)}. Roll back?"

  # What the unreleased pipelines read from a draft API definition or
  # schema (`DraftLinks.by_pipeline/2`), told before a release is made. Read
  # again only when the unreleased revisions change, since every pipeline
  # revision is read for it and the tab reloads after most events.
  defp assign_draft_links(socket, %Tenant{release_control: true, id: tenant_id}, unreleased) do
    set = Map.new(unreleased, &{&1.id, &1.revision})

    # The Active versions decide what is refused too: one made active
    # since lifts a refusal.
    key = {set, Map.new(socket.assigns.api_overview, &{&1.id, &1.active})}

    if socket.assigns.draft_links_of == key do
      socket
    else
      socket
      |> assign(:draft_links, draft_links(tenant_id, set))
      |> assign(:draft_links_of, key)
    end
  end

  defp assign_draft_links(socket, _tenant, _unreleased),
    do: socket |> assign(:draft_links, %{}) |> assign(:draft_links_of, nil)

  defp draft_links(tenant_id, set) do
    case DraftLinks.by_pipeline(tenant_id, set) do
      {:ok, by_pipeline} ->
        by_pipeline

      {:error, reason} ->
        Logger.warning(
          "[ReleasesTab] the API links of tenant #{tenant_id}'s unreleased pipelines " <>
            "could not be checked: #{inspect(reason)}"
        )

        %{}
    end
  end

  # The ticked pipelines' draft links, in the order of the list.
  defp chosen_draft_links(by_pipeline, unreleased, chosen) do
    for pipeline <- unreleased,
        MapSet.member?(chosen, pipeline.id),
        link <- Map.get(by_pipeline, pipeline.id, []),
        do: link
  end

  # A fresh form suggests the next minor; the errors of an earlier try go.
  defp assign_version_suggestion(socket) do
    socket
    |> assign(:version, next_version(socket.assigns.releases, "minor"))
    |> assign(:version_errors, [])
    |> assign(:refusal, nil)
  end

  defp next_version(releases, part) when part in ~w(patch minor major) do
    releases
    |> Enum.map(& &1.version)
    |> Enum.reject(&is_nil/1)
    |> Semver.next(String.to_existing_atom(part))
  end

  # A refused create or add: the messages about the version, for the field,
  # and one sentence for everything else (nil when there is nothing else),
  # each in the words of the check that refused it (a draft link names
  # every pipeline and step).
  defp refusal_messages(%Ash.Error.Invalid{errors: errors}) do
    {version, others} = Enum.split_with(errors, &match?(%{field: :version}, &1))

    message =
      case others |> Enum.map(&other_message/1) |> Enum.uniq() do
        [] -> nil
        messages -> Enum.map_join(messages, " ", &sentence/1)
      end

    {Enum.map(version, &ErrorMessage.field_message/1), message}
  end

  defp refusal_messages(error), do: {[], sentence(ErrorMessage.human(error))}

  defp activation_refused(nil), do: "The release could not be activated"
  defp activation_refused(message), do: "The release could not be activated: " <> message

  defp refusal(_title, nil), do: nil
  defp refusal(title, message), do: %{title: title, message: message}

  defp other_message(%{field: field} = error) when not is_nil(field),
    do: "#{field} #{ErrorMessage.field_message(error)}"

  defp other_message(error), do: ErrorMessage.field_message(error)

  # Backend messages are lower case and unpunctuated, for joining.
  defp sentence(message) do
    {first, rest} = String.split_at(message, 1)
    text = String.upcase(first) <> rest
    if String.ends_with?(text, [".", "!", "?"]), do: text, else: text <> "."
  end

  # A release in a sentence: by its version, else by its number (one made
  # live at once, or before releases had versions, has none).
  defp ref(%{version: version}) when is_binary(version), do: "release #{version}"
  defp ref(%{number: number}), do: "release #{number}"

  defp matches_filter?(user, filter) do
    String.contains?(
      String.downcase(user.display_name),
      filter |> String.trim() |> String.downcase()
    )
  end

  defp assign_call_graph(socket, tenant_id, user) do
    case Releases.call_graph(tenant_id, user) do
      {:ok, graph} -> assign(socket, :call_graph, graph)
      {:error, _logged} -> assign(socket, :call_graph, %{})
    end
  end

  defp assign_releases(socket, releases) do
    current =
      releases
      |> Enum.filter(& &1.activated_at)
      |> Enum.max_by(& &1.activated_at, DateTime, fn -> nil end)

    previous =
      releases
      |> Enum.filter(&(&1.activated_at && (current == nil or &1.id != current.id)))
      |> Enum.max_by(& &1.activated_at, DateTime, fn -> nil end)

    ready = Enum.filter(releases, &is_nil(&1.activated_at))

    # Each ready release against the tenant's variables now: a badge, and
    # the forms Activate offers (`Releases.variable_check/1`).
    checks =
      for release <- ready, into: %{} do
        case Releases.variable_check(release) do
          {:ok, items, unseen} -> {release.id, {items, unseen}}
          {:error, _logged} -> {release.id, {[], []}}
        end
      end

    add_to =
      if Enum.any?(ready, &(&1.id == socket.assigns.add_to)),
        do: socket.assigns.add_to,
        else: Enum.at(Enum.map(ready, & &1.id), 0)

    socket
    |> assign(:releases, releases)
    |> assign(:variable_checks, checks)
    |> assign(:ready, ready)
    |> assign(:add_to, add_to)
    |> assign(:current_id, current && current.id)
    |> assign(:previous_id, previous && previous.id)
  end

  # The two sides Compare opens for a release's row: a ready or an earlier
  # release against what is live, the active one against the one before it
  # (none for the first).
  defp compare_sides(release, current_id, previous_id) do
    case status(release, current_id) do
      :active -> if previous_id, do: {previous_id, release.id}
      _ready_or_earlier -> {"live", release.id}
    end
  end

  defp compare_title(release, current_id) do
    case status(release, current_id) do
      :ready -> "What activating it changes"
      :active -> "What it changed"
      :earlier -> "What rolling back to it changes"
    end
  end

  defp missing_count(checks, release) do
    case Map.get(checks, release.id) do
      {items, _unseen} -> length(VariableManifest.missing(items))
      nil -> 0
    end
  end

  defp needs_text(1), do: "Needs 1 variable"
  defp needs_text(n), do: "Needs #{n} variables"

  defp refresh_check(socket, id) do
    with %{} = release <- Enum.find(socket.assigns.ready, &(&1.id == id)),
         {:ok, items, unseen} <- Releases.variable_check(release) do
      assign(
        socket,
        :variable_checks,
        Map.put(socket.assigns.variable_checks, id, {items, unseen})
      )
    else
      _gone_or_logged -> socket
    end
  end

  # The open panel's release and its items, nil when none is open or the
  # release is no longer ready.
  defp variables_panel(%{variables_for: nil}), do: nil

  defp variables_panel(%{variables_for: id, ready: ready, variable_checks: checks}) do
    with %{} = release <- Enum.find(ready, &(&1.id == id)),
         {items, unseen} <- Map.get(checks, id) do
      %{release: release, items: items, unseen: unseen}
    end
  end

  defp status(%{activated_at: nil}, _current_id), do: :ready
  defp status(%{id: id}, id), do: :active
  defp status(_release, _current_id), do: :earlier

  defp all_chosen?(chosen, pipelines),
    do: pipelines != [] and Enum.all?(pipelines, &MapSet.member?(chosen, &1.id))

  defp compare_with_options(releases, current_id) do
    [{"Live", "live"}, {"Saved", "saved"}] ++
      Enum.map(releases, fn release ->
        suffix =
          case status(release, current_id) do
            :ready -> " (ready)"
            :active -> " (active)"
            :earlier -> ""
          end

        {Releases.label(release) <> suffix, release.id}
      end)
  end

  defp preview_options(releases, current_id) do
    ready = Enum.filter(releases, &(status(&1, current_id) == :ready))
    [{"The saved pipelines", ""} | Enum.map(ready, &{Releases.label(&1), &1.id})]
  end

  defp text(value) do
    case value |> to_string() |> String.trim() do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp list_or_empty({:ok, list}), do: list
  defp list_or_empty({:error, _logged}), do: []

  defp wanted(%{"on" => "true"}, _default), do: true
  defp wanted(%{"on" => "false"}, _default), do: false
  defp wanted(_params, default), do: default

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
