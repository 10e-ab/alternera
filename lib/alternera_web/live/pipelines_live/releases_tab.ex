defmodule AlterneraWeb.PipelinesLive.ReleasesTab do
  @moduledoc """
  The Releases tab of the Pipelines page
  (`/pipelines?pipelines_tab=releases`): the tenant's release control
  (`Pipelines.Releases`), what is saved but not released, from which a
  release is made, who may preview, and the releases: a ready one is
  previewed, activated, exported or deleted, the others exported or rolled
  back to. Compare opens a comparison as a Workbench tab
  (`Workbench.ReleaseCompareItem`): a ready release or an earlier one against
  what is live (what Activate or Roll back changes), the active one against
  the release before it, and what is not released against what is live.

  The parent passes `tenant_id`, `current_user`, `timezone` and
  `write_access`. Writes are checked in every `handle_event`, and carry the
  user as the actor for the resources' policies. With the `environments`
  licence, Make live in… puts a ready release live in a named environment
  that serves releases (`Pipelines.EnvironmentReleases`), the Environments
  strip shows what each environment runs in the tenant's order (the
  default one, "Live", last), each release says where it is live, Promote
  makes it live in the next environment, and Roll back in… goes back to it
  in one it was live in before.

  Alert rules are not part of a release (`Alerts.OwnRule` works at once in
  the environment it watches), so a ready release is checked against the
  rules of each environment it can go live in (`Alerts.ReleaseCheck`): one
  that touches rules there says "Touches N alert rules", and its Activate…,
  Make live in… or Promote opens a section under the list with each rule,
  what it watches now and with the release, and Also watch, Leave it for
  now and Open the rule. Nothing there stops the action; its button reads
  "… anyway" while a rule is not looked after. Afterwards a callout names
  the rules that match no call there now.
  """
  use AlterneraWeb, :live_component

  import AlterneraWeb.Components.EnabledSwitch, only: [switch_button: 1]
  import AlterneraWeb.Components.EnvironmentTag, only: [environment_tag: 1]

  # A component's own flash reaches the page only with a redirect, so its
  # outcomes are toasts (which also set the flash).
  import AlterneraWeb.NotificationHelpers,
    only: [notify_success: 2, notify_error: 2, notify_info: 2]

  require Logger

  alias Alternera.Accounts.Tenant
  alias Alternera.Alerts.DraftRules
  alias Alternera.Alerts.ReleaseCheck
  alias Alternera.Alerts.Settings, as: AlertSettings
  alias Alternera.ErrorMessage
  alias Alternera.ExportImport.Exporter
  alias Alternera.ExportImport.Picks
  alias Alternera.ExportImport.ReleaseDirectory
  alias Alternera.Intakes.GoingLive
  alias Alternera.Intakes.ReleaseGate
  alias Alternera.Licensing
  alias Alternera.MaskingAccess
  alias Alternera.Pipelines.ApiDefinitions.ApiVersions
  alias Alternera.Pipelines.ApiDefinitions.DraftLinks
  alias Alternera.Pipelines.EnvironmentGit
  alias Alternera.Pipelines.EnvironmentGitPoll
  alias Alternera.Pipelines.EnvironmentReleases
  alias Alternera.Pipelines.Releases
  alias Alternera.Pipelines.Semver
  alias Alternera.Pipelines.Triggers.Transfer
  alias Alternera.Pipelines.VariableManifest
  alias Alternera.Testing.Environment
  alias Alternera.Testing.ManifestVariables
  alias AlterneraWeb.AlertRuleChanges
  alias AlterneraWeb.Components.VariableManifestForm
  alias AlterneraWeb.PipelineWriteAccess
  alias AlterneraWeb.ProxyMonitor.Shared.FormatHelpers
  alias AlterneraWeb.SystemsLive.Components, as: SystemsComponents
  alias AlterneraWeb.Workbench
  alias AlterneraWeb.Workbench.ReleaseCompareItem

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:tenant_id, nil)
     |> assign(:chosen, MapSet.new())
     |> assign(:ready, [])
     |> assign(:add_to, nil)
     |> assign(:compare_with, "live")
     |> assign(:variable_checks, %{})
     |> assign(:unconfirmed, %{})
     |> assign(:variables_for, nil)
     |> assign(:added, [])
     |> assign(:call_graph, %{})
     |> assign(:environments, [])
     |> assign(:overview, [])
     |> assign(:current_environment_id, nil)
     |> assign(:been_live, %{})
     |> assign(:version, nil)
     |> assign(:version_errors, [])
     |> assign(:refusal, nil)
     |> assign(:control_refusal, nil)
     |> assign(:draft_links, %{})
     |> assign(:draft_links_of, nil)
     |> assign(:api_overview, [])
     |> assign(:api_names, %{})
     |> assign(:alert_checks, %{})
     |> assign(:alert_panel, nil)
     |> assign(:alert_left, MapSet.new())
     |> assign(:alert_after, nil)
     |> assign(:can_admin_alerts, false)
     |> assign(:release_rules, %{})
     |> assign(:can_make_rules_live, false)}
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
      |> assign(:current_environment_id, Map.get(assigns, :current_environment_id))
      |> assign_can_control(tenant_changed?)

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
            disabled={!@can_control}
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
              <div class="flex flex-wrap items-center gap-2 max-w-full">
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
                  class="alternera-input-xs w-56 max-w-full"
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
      <% end %>

      <.alternera_section
        :if={@overview != []}
        title="Environments"
        description="What each environment runs now, in the order Promote follows."
      >
        <:action><.help_link topic={:environment_promotion} /></:action>
        <ol
          id="pipelines-releases-environments"
          class="grid grid-cols-[repeat(auto-fill,minmax(10rem,1fr))] gap-2 text-sm"
        >
          <li
            :for={column <- @overview}
            id={"release-environment-#{column_id(column)}"}
            class={[
              "alternera-card px-3 py-2 min-w-0",
              picked?(column, @current_environment_id) && "alternera-environment-current"
            ]}
            aria-current={picked?(column, @current_environment_id) && "true"}
          >
            <div class="flex items-center justify-between gap-2">
              <.environment_tag environment={%{name: column.name, color: column.color}} />
              <.alternera_badge
                :if={picked?(column, @current_environment_id)}
                id="release-environment-picked"
                color="blue"
                title="The environment the header's picker has chosen"
              >
                Picked
              </.alternera_badge>
            </div>
            <div class="mt-1 text-xs text-gray-500 dark:text-gray-300">
              {column_runs(column)}
            </div>
            <div
              :if={compile_text(column, @overview)}
              id={"release-environment-compile-#{column_id(column)}"}
              class="text-xs text-gray-500 dark:text-gray-300"
              title={column.compile.error}
            >
              {compile_text(column, @overview)}
            </div>
            <%!-- The newest release's writes: to the next environment's
                  branch, and back to this one's own (a hotfix), with
                  `EnvironmentGit`. --%>
            <div
              :for={{kind, write} <- [git: column[:git], write_back: column[:write_back]]}
              :if={write}
              id={"release-environment-#{git_write_id(kind)}-#{column_id(column)}"}
              class={[
                "text-xs break-words",
                if(write.state == :failed,
                  do: "text-amber-700 dark:text-amber-300",
                  else: "text-gray-500 dark:text-gray-300"
                )
              ]}
              title={write.error}
            >
              <.icon
                :if={write.state == :failed}
                name="hero-exclamation-triangle"
                class="w-3.5 h-3.5 align-text-bottom"
              />
              {git_text(kind, write, column)}
            </div>
            <%!-- What this installation last read from the environment's own
                  branch (`EnvironmentGitPoll`). --%>
            <div
              :if={column[:git_read] && column.git_read.state != :seen}
              id={"release-environment-git-read-#{column_id(column)}"}
              class={[
                "text-xs break-words",
                if(git_read_attention?(column.git_read),
                  do: "text-amber-700 dark:text-amber-300",
                  else: "text-gray-500 dark:text-gray-300"
                )
              ]}
              title={git_read_title(column.git_read)}
            >
              <.icon
                :if={git_read_attention?(column.git_read)}
                name="hero-exclamation-triangle"
                class="w-3.5 h-3.5 align-text-bottom"
              />
              {git_read_text(column.git_read)}
              <button
                :if={@can_write and column.git_read.state == :failed}
                id={"release-environment-read-again-#{column_id(column)}"}
                type="button"
                class="ml-1 underline hover:no-underline"
                phx-click="read_again"
                phx-value-environment={column.key}
                phx-target={@myself}
              >
                Read again
              </button>
            </div>
            <div
              :if={
                column[:git_read] && column.git_read.state in [:imported, :skipped] &&
                  column.git_read.replaced != []
              }
              id={"release-environment-git-replaced-#{column_id(column)}"}
              class="text-xs break-words text-amber-700 dark:text-amber-300"
              title="Each edit stays in its pipeline's history."
            >
              <.icon name="hero-exclamation-triangle" class="w-3.5 h-3.5 align-text-bottom" />
              Replaced edits made here to {Enum.join(column.git_read.replaced, ", ")}
            </div>
            <%!-- A remote environment's branch holds a release made on
                  another installation (a hotfix): Import takes it in as a
                  ready release (`EnvironmentGitPoll.take_in/4`). --%>
            <div
              :if={column[:elsewhere]}
              id={"release-environment-elsewhere-#{column_id(column)}"}
              class="text-xs break-words text-amber-700 dark:text-amber-300"
            >
              <.icon name="hero-exclamation-triangle" class="w-3.5 h-3.5 align-text-bottom" />
              {elsewhere_text(column)}
              <button
                :if={@can_write}
                id={"release-environment-take-in-#{column_id(column)}"}
                type="button"
                class="ml-1 underline hover:no-underline"
                phx-click="take_in"
                phx-value-environment={column.key}
                phx-value-commit={column.git_read.commit}
                phx-target={@myself}
                data-confirm={take_in_confirm(column, @overview)}
              >
                Import
              </button>
            </div>
          </li>
        </ol>
      </.alternera_section>

      <.callout
        :if={@alert_after}
        kind={:warning}
        id="release-alerts-after"
      >
        <:title>These alert rules match no call in {@alert_after.where} now</:title>
        {Enum.join(@alert_after.names, ", ")}. Rules says so beside each; a rule is changed there, never by a release.
        <.link navigate={~p"/alerts/rules"} class="alternera-link ml-1">Rules</.link>
      </.callout>

      <.alternera_section :if={@releases != []} title="Releases">
        <div class="overflow-x-auto">
          <table class="alternera-table alternera-table-plain text-sm min-w-[40rem]">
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
                  <% live_in = EnvironmentReleases.live_in(@overview, release.id) %>
                  <div
                    :if={live_in != []}
                    id={"release-live-in-#{release.id}"}
                    class="mt-0.5 flex flex-wrap items-center gap-x-2 text-xs text-gray-500 dark:text-gray-300"
                  >
                    Live in
                    <.environment_tag
                      :for={column <- live_in}
                      environment={%{name: column.name, color: column.color}}
                    />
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
                  <% touches = touches(@alert_checks, release.id, "live") %>
                  <.alternera_badge
                    :if={status(release, @current_id) == :ready and touches > 0}
                    id={"release-touches-alerts-#{release.id}"}
                    color="orange"
                    title="Rules in Live watch something the release changes. Nothing stops Activate."
                  >
                    {touches_text(touches)}
                  </.alternera_badge>
                  <% rules = Map.get(@release_rules, release.id, []) %>
                  <div :if={rules != []} id={"release-changes-alerts-#{release.id}"} class="mt-1">
                    <.alternera_badge color="amber">
                      Changes {AlertRuleChanges.count(length(rules))}
                    </.alternera_badge>
                    <small class="block text-gray-500 dark:text-gray-300">
                      {Enum.map_join(rules, ", ", & &1.name)}{if not @can_make_rules_live,
                        do: ". Only a tenant admin can make it live."}
                    </small>
                  </div>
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
                <td>
                  <%!-- The actions wrap on a narrow screen rather than widen the page. --%>
                  <div class="flex flex-wrap items-center justify-end gap-1">
                    <% compare = compare_sides(release, @current_id, @previous_id) %>
                    <button
                      :if={compare}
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
                         (missing_count(@variable_checks, release) > 0 or touches(@alert_checks, release.id, "live") > 0) do %>
                      <button
                        type="button"
                        id={"release-variables-#{release.id}"}
                        phx-click="open_activate"
                        phx-value-id={release.id}
                        phx-target={@myself}
                        class="alternera-btn alternera-btn-primary alternera-btn-xs"
                      >
                        Activate…
                      </button>
                    <% end %>
                    <%= if status(release, @current_id) == :ready and @can_write and @tenant.release_control and
                         missing_count(@variable_checks, release) == 0 and touches(@alert_checks, release.id, "live") == 0 do %>
                      <button
                        type="button"
                        id={"release-activate-#{release.id}"}
                        phx-click="activate"
                        phx-value-id={release.id}
                        phx-target={@myself}
                        data-confirm={activate_confirm(release, @unconfirmed)}
                        class="alternera-btn alternera-btn-primary alternera-btn-xs"
                      >
                        Activate
                      </button>
                    <% end %>
                    <% target = promote_target(@overview, release, @tenant) %>
                    <% promote_touches =
                      target && touches(@alert_checks, release.id, column_key(target)) %>
                    <button
                      :if={@can_write and target != nil and promote_touches == 0}
                      type="button"
                      id={"release-promote-#{release.id}"}
                      phx-click="promote"
                      phx-value-id={release.id}
                      phx-target={@myself}
                      data-confirm={promote_confirm(release, target, @variable_checks, @unconfirmed)}
                      class="alternera-btn alternera-btn-secondary alternera-btn-xs"
                    >
                      Promote to {target.name}
                    </button>
                    <button
                      :if={@can_write and target != nil and promote_touches > 0}
                      type="button"
                      id={"release-promote-#{release.id}"}
                      phx-click="open_alert_check"
                      phx-value-id={release.id}
                      phx-value-key={column_key(target)}
                      phx-value-action="promote"
                      phx-target={@myself}
                      title={touches_text(promote_touches) <> " in #{target.name}"}
                      class="alternera-btn alternera-btn-secondary alternera-btn-xs"
                    >
                      Promote to {target.name}…
                    </button>
                    <% back_in = roll_back_environments(@overview, @been_live, release) %>
                    <.actions_menu
                      :if={@can_write and back_in != []}
                      id={"release-roll-back-in-#{release.id}"}
                      palette_scope={Releases.label(release)}
                      class="relative inline-block"
                      trigger_class="alternera-btn alternera-btn-secondary alternera-btn-xs"
                      fixed
                    >
                      <:trigger>Roll back in…</:trigger>
                      <:group>
                        <button
                          :for={column <- back_in}
                          type="button"
                          id={"release-roll-back-#{release.id}-#{column.key}"}
                          phx-click="roll_back_in"
                          phx-value-id={release.id}
                          phx-value-environment={column.key}
                          phx-target={@myself}
                          data-confirm={"#{column.name} goes back to #{ref(release)}'s pipelines as they were when it was live there. Roll back?"}
                          class="alternera-menu-item"
                        >
                          {column.name}
                        </button>
                      </:group>
                    </.actions_menu>
                    <.actions_menu
                      :if={
                        status(release, @current_id) == :ready and @can_write and @environments != []
                      }
                      id={"release-make-live-in-#{release.id}"}
                      palette_scope={Releases.label(release)}
                      class="relative inline-block"
                      trigger_class="alternera-btn alternera-btn-secondary alternera-btn-xs"
                      fixed
                    >
                      <:trigger>Make live in…</:trigger>
                      <:group>
                        <%= for environment <- @environments do %>
                          <button
                            :if={touches(@alert_checks, release.id, environment.id) == 0}
                            type="button"
                            id={"release-make-live-#{release.id}-#{environment.id}"}
                            phx-click="make_live_in"
                            phx-value-id={release.id}
                            phx-value-environment={environment.id}
                            phx-target={@myself}
                            data-confirm={make_live_confirm(environment, release, @git_writes?)}
                            class="alternera-menu-item"
                          >
                            {environment.name}
                          </button>
                          <button
                            :if={touches(@alert_checks, release.id, environment.id) > 0}
                            type="button"
                            id={"release-make-live-#{release.id}-#{environment.id}"}
                            phx-click="open_alert_check"
                            phx-value-id={release.id}
                            phx-value-key={environment.id}
                            phx-value-action="make_live"
                            phx-target={@myself}
                            class="alternera-menu-item"
                          >
                            {environment.name}… ({touches_text(
                              touches(@alert_checks, release.id, environment.id)
                            )})
                          </button>
                        <% end %>
                      </:group>
                    </.actions_menu>
                    <.actions_menu
                      :if={@can_write}
                      id={"release-export-menu-#{release.id}"}
                      palette_scope={Releases.label(release)}
                      class="relative inline-block"
                      trigger_class="alternera-btn alternera-btn-secondary alternera-btn-xs"
                      fixed
                    >
                      <:trigger>Export…</:trigger>
                      <:group>
                        <button
                          type="button"
                          id={"release-export-#{release.id}"}
                          phx-click="export"
                          phx-value-id={release.id}
                          phx-target={@myself}
                          class="alternera-menu-item"
                        >
                          One YAML file
                        </button>
                        <button
                          type="button"
                          id={"release-export-directory-#{release.id}"}
                          phx-click="export"
                          phx-value-id={release.id}
                          phx-value-layout="directory"
                          phx-target={@myself}
                          class="alternera-menu-item"
                        >
                          Directory, as a ZIP
                        </button>
                      </:group>
                    </.actions_menu>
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
                  </div>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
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
                data-confirm={activate_confirm(panel.release, @unconfirmed)}
                class="alternera-btn alternera-btn-primary"
              >
                Activate
              </button>
            </:actions>
          </VariableManifestForm.variables_form>
        </.alternera_section>
      </div>

      <% alerts = alert_panel(assigns) %>
      <div
        :if={alerts}
        id={"release-alerts-panel-#{alerts.release.id}"}
        class="scroll-mt-20"
        phx-mounted={JS.dispatch("alternera:scroll-into-view")}
      >
        <.alternera_section
          title={"#{Releases.label(alerts.release)} and the alert rules in #{alerts.where}"}
          description="These rules watch something the release changes. A release never changes a rule: change them here, or go ahead and look after them later. Nothing here stops it."
        >
          <div class="overflow-x-auto">
            <table class="alternera-table alternera-table-plain text-sm" id="release-alerts-table">
              <thead>
                <tr>
                  <th>Rule</th>
                  <th>Watches now</th>
                  <th>With {ref(alerts.release)}</th>
                  <th><span class="sr-only">What to do</span></th>
                </tr>
              </thead>
              <tbody>
                <tr :for={finding <- alerts.check.findings} id={"release-alert-#{finding.id}"}>
                  <td>
                    <b>{finding.name}</b>
                    <small class="block text-gray-500 dark:text-gray-300">
                      {if finding.kind == :own, do: "Your rule", else: "A step in the flow"} · in {finding.pipeline_name}
                    </small>
                  </td>
                  <td>{finding.now}</td>
                  <td>
                    <.alternera_badge color={mark_colour(finding.mark)}>
                      {mark_text(finding.mark)}
                    </.alternera_badge>
                    <span class="block text-xs text-gray-600 dark:text-gray-300 mt-0.5">{finding.after}</span>
                  </td>
                  <td>
                    <div class="flex flex-wrap items-center justify-end gap-1">
                      <span
                        :if={finding.kind == :step}
                        class="text-xs text-gray-500 dark:text-gray-300"
                      >
                        Part of the release. Nothing to do.
                      </span>
                      <%= if finding.kind == :own and finding.mark in [:no_call, :cannot_tell] and
                             not MapSet.member?(@alert_left, finding.id) do %>
                        <button
                          :if={finding.also_watch && @can_admin_alerts}
                          type="button"
                          id={"release-alert-also-#{finding.id}"}
                          phx-click="alert_also_watch"
                          phx-value-rule={finding.id}
                          phx-target={@myself}
                          class="alternera-btn alternera-btn-primary alternera-btn-xs"
                        >
                          {finding.also_watch.label}
                        </button>
                        <button
                          type="button"
                          id={"release-alert-leave-#{finding.id}"}
                          phx-click="alert_leave"
                          phx-value-rule={finding.id}
                          phx-target={@myself}
                          class="alternera-btn alternera-btn-secondary alternera-btn-xs"
                        >
                          Leave it for now
                        </button>
                      <% end %>
                      <span
                        :if={MapSet.member?(@alert_left, finding.id) and finding.mark != :keeps}
                        class="text-xs text-gray-500 dark:text-gray-300"
                      >
                        Left for now
                      </span>
                      <.link
                        :if={finding.kind == :own}
                        id={"release-alert-open-#{finding.id}"}
                        navigate={~p"/alerts/rules?#{[rule: finding.id]}"}
                        class="alternera-btn alternera-btn-outline alternera-btn-xs"
                      >
                        Open the rule
                      </.link>
                    </div>
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
          <p
            :if={alerts.check.untouched > 0}
            id="release-alerts-untouched"
            class="mt-3 text-xs text-gray-500 dark:text-gray-300"
          >
            {untouched_text(alerts.check.untouched)}
          </p>
          <div class="mt-4 flex flex-wrap justify-end gap-2">
            <button
              type="button"
              id="release-alerts-cancel"
              phx-click="close_alert_check"
              phx-target={@myself}
              class="alternera-btn alternera-btn-outline mr-auto"
            >
              Cancel
            </button>
            <button
              type="button"
              id="release-alerts-go"
              phx-click={alerts.event}
              phx-value-id={alerts.release.id}
              phx-value-environment={alerts.key}
              phx-target={@myself}
              disabled={alerts.blocked != nil}
              title={alerts.blocked}
              data-confirm={alerts.confirm}
              class="alternera-btn alternera-btn-primary"
            >
              {alerts.verb}{if unhandled?(alerts.check, @alert_left), do: " anyway"}
            </button>
          </div>
        </.alternera_section>
      </div>
    </div>
    """
  end

  # Release control is a setting of the tenant, a tenant admin's: read once
  # for a tenant, not on every update of the tab.
  defp assign_can_control(socket, tenant_changed?) do
    if tenant_changed? or not is_map_key(socket.assigns, :can_control) do
      %{current_user: user, tenant_id: tenant_id} = socket.assigns
      assign(socket, :can_control, SystemsComponents.can_admin?(user, tenant_id, nil))
    else
      socket
    end
  end

  @impl true
  # A switch sends the state it asks for (`on`), and the handler reads the
  # tenant afresh: the API or an agent may have switched it since the tab
  # drew it, and turning control on again would make another release.
  def handle_event("toggle_control", params, socket) do
    with_write(socket, "change release control", fn socket ->
      %{tenant_id: tenant_id, current_user: user} = socket.assigns
      on = wanted(params, !socket.assigns.tenant.release_control)

      # A tenant setting: the role is read again, as the switch may have
      # been drawn for a member who was an admin then.
      result =
        case SystemsComponents.can_admin?(user, tenant_id, nil) && read_tenant(tenant_id, user) do
          false -> {:error, "release control is switched by a tenant admin"}
          nil -> {:error, "the tenant could not be read"}
          %{release_control: ^on} = tenant -> {:ok, tenant}
          tenant when on -> Releases.turn_on(tenant, user)
          tenant -> Releases.turn_off(tenant, user)
        end

      case result do
        {:ok, _tenant} ->
          socket |> assign(:control_refusal, nil) |> load()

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
          |> after_alerts(id, "live", "Live")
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

        # A request it is built against waits for a decider's yes.
        {:error, {:waits_for_yes, waits}} ->
          notify_error(
            socket,
            "The release could not be activated: " <> ReleaseGate.text(waits)
          )

        # Alert rules changed in a draft, which a tenant admin makes live.
        {:error, {:goes_live, text}} ->
          notify_error(socket, "The release could not be activated: " <> text)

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

  # Activate… opens what Activate needs a look at: the variables the
  # release needs, the alert rules in Live it touches, or both.
  def handle_event("open_activate", %{"id" => id}, socket) do
    release = Enum.find(socket.assigns.ready, &(&1.id == id))
    missing? = release && missing_count(socket.assigns.variable_checks, release) > 0
    touches? = touches(socket.assigns.alert_checks, id, "live") > 0

    {:noreply,
     socket
     |> assign(:variables_for, if(missing?, do: id))
     |> assign(:alert_panel, if(touches?, do: %{id: id, key: "live", action: "activate"}))
     |> assign(:alert_left, MapSet.new())
     |> refresh_check(id)}
  end

  def handle_event("open_alert_check", %{"id" => id, "key" => key, "action" => action}, socket)
      when action in ["make_live", "promote"] do
    {:noreply,
     socket
     |> assign(:alert_panel, %{id: id, key: key, action: action})
     |> assign(:alert_left, MapSet.new())}
  end

  def handle_event("close_alert_check", _params, socket),
    do: {:noreply, socket |> assign(:alert_panel, nil) |> assign(:alert_left, MapSet.new())}

  def handle_event("alert_leave", %{"rule" => id}, socket),
    do: {:noreply, assign(socket, :alert_left, MapSet.put(socket.assigns.alert_left, id))}

  # Also watch changes the rule at once, as a tenant admin changes it on
  # Rules, so that it matches before and after the release.
  def handle_event("alert_also_watch", %{"rule" => id}, socket) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    with %{} = finding <- open_finding(socket.assigns, id),
         %{conditions: conditions} <- finding.also_watch,
         {:ok, _rule} <-
           AlertSettings.update_own_rule(finding.rule, user, %{conditions: conditions}) do
      {:noreply,
       socket
       |> assign_alert_checks(tenant_id)
       |> notify_success("\"#{finding.name}\" now also watches the call the release makes")}
    else
      {:error, error} ->
        Logger.error(
          "Release check: Also watch on rule #{id} of tenant #{tenant_id} failed: #{inspect(error)}"
        )

        {:noreply, notify_error(socket, "The rule was not changed: #{ErrorMessage.human(error)}")}

      _gone ->
        {:noreply, notify_error(socket, "The rule is no longer one the release touches")}
    end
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

  # Only an environment the menu lists: one of the tenant's that takes
  # releases, as read at the last load.
  def handle_event("make_live_in", %{"id" => id, "environment" => environment_id}, socket) do
    with_write(socket, "make a release live in an environment", fn socket ->
      %{tenant_id: tenant_id, current_user: user, environments: environments} = socket.assigns

      if Enum.any?(environments, &(&1.id == environment_id)) do
        make_live_in(socket, id, environment_id)
      else
        Logger.warning(
          "Refused to make release #{id} live in environment #{inspect(environment_id)} of " <>
            "tenant #{tenant_id}: not one that takes releases (user #{user && user.id})"
        )

        notify_error(socket, "That environment does not take releases")
      end
    end)
  end

  def handle_event("take_in", %{"environment" => environment_id, "commit" => commit}, socket) do
    with_write(socket, "import a release from an environment's git branch", fn socket ->
      %{tenant_id: tenant_id, overview: overview, current_user: user} = socket.assigns

      if Enum.any?(overview, &(&1.key == environment_id and &1[:elsewhere] != nil)) do
        case EnvironmentGitPoll.take_in(tenant_id, environment_id, user, commit) do
          {:ok, number} ->
            socket |> notify_success("Imported as ready release #{number}") |> load()

          {:error, message} ->
            notify_error(socket, "The release was not imported: " <> message)
        end
      else
        Logger.warning(
          "Refused to import from environment #{inspect(environment_id)}'s branch for tenant " <>
            "#{tenant_id}: it holds no release made elsewhere"
        )

        notify_error(socket, "That environment's branch holds no release to import")
      end
    end)
  end

  def handle_event("read_again", %{"environment" => environment_id}, socket) do
    with_write(socket, "read an environment's git branch again", fn socket ->
      %{tenant_id: tenant_id, overview: overview} = socket.assigns

      if Enum.any?(overview, &(&1.key == environment_id and &1[:git_read] != nil)) do
        case EnvironmentGitPoll.read_again(tenant_id, environment_id) do
          :ok -> notify_info(socket, "Reading the branch again")
          {:error, _logged} -> notify_error(socket, "The branch could not be read again")
        end
      else
        Logger.warning(
          "Refused to read environment #{inspect(environment_id)}'s branch again for tenant " <>
            "#{tenant_id}: it has no branch read here"
        )

        notify_error(socket, "That environment has no branch read here")
      end
    end)
  end

  def handle_event("promote", %{"id" => id}, socket) do
    with_write(socket, "promote a release", fn socket ->
      %{tenant: tenant, current_user: user} = socket.assigns

      case EnvironmentReleases.promote(tenant, id, user) do
        {:ok, column} ->
          socket
          |> after_alerts(id, column_key(column), column.name)
          |> notify_success("The release is live in #{column.name}")
          |> load()

        {:error, reason} ->
          Logger.warning("Release #{id} of tenant #{tenant.id} not promoted: #{inspect(reason)}")
          socket |> refresh_check(id) |> notify_error(promote_refused(reason))
      end
    end)
  end

  # Only an environment the menu lists: one that takes releases, as read
  # at the last load; `roll_back/4` refuses one the release was never
  # live in.
  def handle_event("roll_back_in", %{"id" => id, "environment" => environment_id}, socket) do
    with_write(socket, "roll back a release in an environment", fn socket ->
      %{tenant_id: tenant_id, current_user: user, environments: environments} = socket.assigns

      if Enum.any?(environments, &(&1.id == environment_id)) do
        name = environment_name(environments, environment_id)

        case EnvironmentReleases.roll_back(tenant_id, id, environment_id, user) do
          {:ok, _activation} ->
            socket |> notify_success("#{name} is back on the release") |> load()

          {:error, reason} ->
            Logger.warning(
              "Release #{id} not rolled back in environment #{environment_id}: #{inspect(reason)}"
            )

            notify_error(
              socket,
              "#{name} could not go back to the release: #{reason_text(reason)}"
            )
        end
      else
        Logger.warning(
          "Refused to roll release #{id} back in environment #{inspect(environment_id)} of " <>
            "tenant #{tenant_id}: not one that takes releases (user #{user && user.id})"
        )

        notify_error(socket, "That environment does not take releases")
      end
    end)
  end

  def handle_event("export", %{"id" => id} = params, socket) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns
    scope = MaskingAccess.scope(user, tenant_id)

    with true <- Picks.may_export?(user, tenant_id),
         {:ok, release} <- Releases.get(tenant_id, id, user),
         {:ok, exported} <- Exporter.export_release(release, scope),
         {:ok, download} <- download(exported, release, params["layout"]) do
      {:noreply, push_event(socket, "download", download)}
    else
      false ->
        Logger.warning(
          "Refused to export release #{id} of tenant #{tenant_id} (user #{user && user.id})"
        )

        {:noreply, notify_error(socket, Picks.export_refusal())}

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
    |> assign(:environments, release_environments(tenant_id, user))
    |> assign(:git_writes?, EnvironmentGit.writes?(tenant_id))
    |> assign_overview(tenant_id)
    |> assign_alert_checks(tenant_id)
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

  # Only in that environment: the default one, its triggers and its
  # compiled set stay as they are (`EnvironmentReleases.activate/4`).
  defp make_live_in(socket, id, environment_id) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns
    name = environment_name(socket.assigns.environments, environment_id)

    case EnvironmentReleases.activate(tenant_id, id, environment_id, user) do
      {:ok, _activation} ->
        socket
        |> after_alerts(id, environment_id, name)
        |> notify_success(made_live_text(socket.assigns, environment_id, name))
        |> load()

      {:error, {:missing_variables, missing}} ->
        socket
        |> refresh_check(id)
        |> notify_error("The release #{VariableManifest.missing_text(missing)}")

      {:error, {:waits_for_yes, waits}} ->
        notify_error(
          socket,
          "The release could not be made live in #{name}: " <>
            ReleaseGate.text(waits)
        )

      {:error, {:goes_live, text}} ->
        notify_error(socket, made_live_refused(name, text))

      # The licence lapsed since the tab drew the button (logged by
      # `EnvironmentReleases`).
      {:error, :not_licensed} ->
        notify_error(
          socket,
          "The release could not be made live in #{name}: #{reason_text(:not_licensed)}"
        )

      {:error, %Ash.Error.Invalid{} = error} ->
        Logger.warning(
          "Release #{id} not made live in environment #{environment_id}: #{inspect(error)}"
        )

        {_version, message} = refusal_messages(error)
        notify_error(socket, made_live_refused(name, message))

      {:error, error} ->
        Logger.warning(
          "Release #{id} not made live in environment #{environment_id}: #{inspect(error)}"
        )

        notify_error(socket, "The release could not be made live in #{name}")
    end
  end

  # What each environment runs, with the `environments` licence and an
  # environment besides the default one; and where each release was live.
  defp assign_overview(socket, tenant_id) do
    with true <- Licensing.feature_enabled?(:environments),
         {:ok, [_named, _default | _] = columns} <- EnvironmentReleases.overview(tenant_id),
         {:ok, been_live} <- EnvironmentReleases.been_live_in(tenant_id) do
      socket |> assign(:overview, columns) |> assign(:been_live, been_live)
    else
      # Unlicensed, no named environment, or a failed read (logged).
      _none -> socket |> assign(:overview, []) |> assign(:been_live, %{})
    end
  end

  # The header picker's environment (`EnvironmentPicker`): "none" is the
  # default one.
  defp picked?(%{key: :default}, current), do: current == "none"
  defp picked?(%{key: key}, current), do: key == current

  defp column_id(%{key: :default}), do: "default"
  defp column_id(%{key: id}), do: id

  defp column_runs(%{source: :saves}), do: "Follows saves"

  defp column_runs(%{location: :remote, branch: branch, release: release, elsewhere: elsewhere})
       when is_binary(branch) do
    cond do
      release -> "#{upcase_first(ref(release))} on #{branch}"
      elsewhere -> "On #{branch}: not made here"
      true -> "Nothing written to #{branch} yet"
    end
  end

  defp column_runs(%{follows_default: true}), do: "Follows Live"
  defp column_runs(%{source: :default, release: nil}), do: "Saved pipelines"
  defp column_runs(%{release: nil}), do: "—"
  defp column_runs(%{release: release}), do: upcase_first(ref(release))

  # How a named environment runs its own release (`EnvironmentCompiles`);
  # nil while it runs interpreted with no compile to speak of.
  defp compile_text(%{compile: %{state: :compiling}}, _overview), do: "Compiling…"

  defp compile_text(%{compile: %{state: :failed}}, _overview),
    do: "Not compiled: runs interpreted"

  defp compile_text(%{compile: %{state: :compiled, version: version}} = column, overview) do
    case Enum.filter(overview, &(&1.key != column.key and compiled_version(&1) == version)) do
      [] -> "Compiled v#{version}"
      others -> "Compiled v#{version}, shared with #{Enum.map_join(others, ", ", & &1.name)}"
    end
  end

  defp compile_text(_column, _overview), do: nil

  # How the release was written to the next environment's git branch, or
  # back to the environment's own (`EnvironmentGit`); the column shows
  # nothing when there was none.
  defp git_text(kind, write, column) do
    to = if kind == :write_back and column[:location] != :remote, do: "back to", else: "to"

    case write do
      %{state: :writing, branch: branch} ->
        "Writing #{to} #{branch}…"

      %{state: :written, branch: branch, commit: commit} ->
        "Written #{to} #{branch} at #{short(commit)}"

      %{state: :failed, branch: nil} ->
        "Not written #{to} git"

      %{state: :failed, branch: branch} ->
        "Not written #{to} #{branch}"
    end
  end

  defp git_write_id(:git), do: "git"
  defp git_write_id(:write_back), do: "write-back"

  defp git_read_text(%{state: :imported, error: nil} = read),
    do: "Imported from #{read.branch} at #{short(read.commit)}"

  defp git_read_text(%{state: :imported} = read),
    do: "Imported from #{read.branch} at #{short(read.commit)}, not made live"

  defp git_read_text(%{state: :skipped} = read),
    do: "Up to date with #{read.branch} at #{short(read.commit)}"

  defp git_read_text(%{state: :held} = read),
    do: "Held: #{short(read.commit)} waits on #{read.branch}"

  defp git_read_text(%{state: :failed} = read),
    do: "Not imported from #{read.branch} at #{short(read.commit)}"

  defp git_read_title(%{error: error}), do: error

  defp git_read_attention?(%{state: state, error: error}),
    do: state in [:held, :failed] or (state == :imported and error != nil)

  defp short(commit), do: String.slice(commit || "", 0, 7)

  defp compiled_version(%{compile: %{state: :compiled, version: version}}), do: version
  defp compiled_version(_column), do: nil

  # Promote's environment, while the release is ready or live somewhere;
  # the default one only under release control.  defp promote_target([], _release, _tenant), do: nil

  # An earlier release live nowhere is not offered: rolling back is how to
  # go back to it.
  defp promote_target(overview, release, tenant) do
    live? = EnvironmentReleases.live_in(overview, release.id) != []

    case EnvironmentReleases.promote_target(overview, release.id) do
      _target when not is_nil(release.activated_at) and not live? -> nil
      %{source: :default} when not tenant.release_control -> nil
      target -> target
    end
  end

  defp activate_confirm(release, unconfirmed),
    do:
      "Everyone gets #{ref(release)}'s pipelines.#{unconfirmed_text(unconfirmed[release.id])} Activate?"

  @doc """
  What the question before something goes live says of the requests (`titles`,
  `Intakes.GoingLive.unconfirmed/3`) that the one who asked has not confirmed;
  empty without any. The Pipelines list's Promote asks with it too.
  """
  @spec unconfirmed_text([String.t()] | nil) :: String.t()
  def unconfirmed_text(titles) do
    case titles || [] do
      [] -> ""
      [title] -> " Nobody has confirmed yet that \"#{title}\" works as asked."
      titles -> " Nobody has confirmed yet that these work as asked: #{Enum.join(titles, ", ")}."
    end
  end

  defp promote_confirm(release, target, checks, unconfirmed) do
    base =
      "#{target.name} gets #{ref(release)}'s pipelines." <>
        if(target.key == :default, do: unconfirmed_text(unconfirmed[release.id]), else: "")

    case missing_count(checks, release) do
      0 -> base <> " Promote?"
      n -> base <> " " <> needs_text(n) <> " not defined yet, so it may be refused. Promote?"
    end
  end

  # The environments that take releases that the release was live in
  # before and that serve another now.
  defp roll_back_environments([], _been_live, _release), do: []

  defp roll_back_environments(overview, been_live, release) do
    was = Map.get(been_live, release.id, MapSet.new())

    Enum.filter(overview, fn column ->
      column.source == :releases and MapSet.member?(was, column.key) and
        not ((column.release && column.release.id == release.id) and not column.follows_default)
    end)
  end

  defp promote_refused({:missing_variables, missing}),
    do: "The release #{VariableManifest.missing_text(missing)}"

  defp promote_refused(reason), do: "The release could not be promoted: #{reason_text(reason)}"

  defp reason_text(:no_next_environment), do: "it is live in the last environment"
  defp reason_text(:release_control_off), do: "Live needs release control on"
  defp reason_text(:never_active_here), do: "it was never live there"
  defp reason_text(:not_releases), do: "the environment follows saves"
  defp reason_text(:not_licensed), do: "named environments need the environments licence"
  defp reason_text({:missing_variables, missing}), do: VariableManifest.missing_text(missing)
  defp reason_text({:trigger_kinds, clashes}), do: Transfer.clash_text(clashes)
  defp reason_text({:waits_for_yes, waits}), do: ReleaseGate.text(waits)
  defp reason_text({:goes_live, text}), do: text

  defp reason_text(%Ash.Error.Invalid{} = error) do
    case refusal_messages(error) do
      {_version, nil} -> "it was refused"
      {_version, message} -> message
    end
  end

  defp reason_text(_logged), do: "see the error log"

  defp made_live_refused(name, nil), do: "The release could not be made live in #{name}"

  defp made_live_refused(name, message),
    do: "The release could not be made live in #{name}: " <> message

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

  # The first letter up, the rest as given: a version or a name keeps its
  # capitals (`String.capitalize/1` lowercases them).
  defp upcase_first(text) do
    {first, rest} = String.split_at(text, 1)
    String.upcase(first) <> rest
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
    |> assign(:unconfirmed, unconfirmed(ready, current))
    |> assign(:ready, ready)
    |> assign(:add_to, add_to)
    |> assign(:current_id, current && current.id)
    |> assign(:previous_id, previous && previous.id)
  end

  defp unconfirmed([], _current), do: %{}

  defp unconfirmed([%{tenant_id: tenant_id} | _] = ready, current),
    do: GoingLive.unconfirmed(tenant_id, ready, (current && current.items) || %{})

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

  # A remote environment with a branch is not made live from here: the
  # release is written to its branch, for its own installation to take.
  defp sent?(%{location: :remote, git_branch: branch}) when is_binary(branch), do: true
  defp sent?(_environment), do: false

  # Without a git connection (or the licence) nothing is written: the
  # activation is the only record that the release went there.
  defp make_live_confirm(environment, release, writes?) do
    cond do
      sent?(environment) and writes? ->
        "#{upcase_first(ref(release))} is written to #{environment.git_branch} for " <>
          "#{environment.name}'s installation to take in. Send it?"

      sent?(environment) ->
        "No git connection is set up, so #{ref(release)} is not written to " <>
          "#{environment.git_branch}: it is only recorded as sent to #{environment.name}. " <>
          "Record it?"

      true ->
        "#{environment.name} gets #{ref(release)}'s pipelines. Make it live there?"
    end
  end

  defp made_live_text(%{environments: environments, git_writes?: writes?}, id, name) do
    case Enum.find(environments, &(&1.id == id)) do
      %{git_branch: branch} = environment when is_binary(branch) ->
        cond do
          sent?(environment) and writes? ->
            "The release is being written to #{branch} for #{name}"

          sent?(environment) ->
            "The release is recorded as sent to #{name}; nothing was written"

          true ->
            "The release is live in #{name}"
        end

      _other ->
        "The release is live in #{name}"
    end
  end

  defp elsewhere_text(%{elsewhere: info, branch: branch}) do
    origin = EnvironmentGitPoll.release_origin(info)

    "#{upcase_first(EnvironmentGitPoll.release_label(info))} on #{branch}" <>
      if(origin, do: ", #{origin},", else: "") <> " was not made here"
  end

  # Importing saves its pipelines over this tenant's: an environment here
  # that follows saves runs them at once.
  defp take_in_confirm(column, overview) do
    saves = for %{source: :saves, name: name} <- overview, do: name

    "Imports #{EnvironmentGitPoll.release_label(column.elsewhere)} from #{column.branch} as a " <>
      "ready release, saving its pipelines over the ones here." <>
      case saves do
        [] -> ""
        [one] -> " #{one} follows saves and runs them at once."
        many -> " #{Enum.join(many, ", ")} follow saves and run them at once."
      end <> " Import it?"
  end

  defp environment_name(environments, id) do
    case Enum.find(environments, &(&1.id == id)) do
      %{name: name} -> name
      nil -> "the environment"
    end
  end

  # The environments a ready release can be made live in: those that take
  # releases, with the `environments` licence (`EnvironmentReleases`).
  # ── alert rules ─────────────────────────────────────────────────────

  # Each ready release against the alert rules of Live and of every
  # environment it can be made live in, as each runs now.
  defp assign_alert_checks(socket, tenant_id) do
    %{ready: ready, environments: environments, overview: overview} = socket.assigns

    targets =
      [{"live", nil, :live}] ++
        for environment <- environments,
            do: {environment.id, environment.id, before_side(overview, environment.id)}

    socket
    |> assign(:alert_checks, ReleaseCheck.for_releases(tenant_id, ready, targets))
    |> assign(:release_rules, release_rules(tenant_id, ready, socket.assigns.current_user))
    |> assign(
      :can_make_rules_live,
      DraftRules.may_make_live?(socket.assigns.current_user, tenant_id)
    )
    |> assign(
      :can_admin_alerts,
      SystemsComponents.can_admin?(socket.assigns.current_user, tenant_id, nil)
    )
  end

  # The alert rules changed in requests' drafts that go live with each ready
  # release, by its id.
  defp release_rules(_tenant_id, [], _user), do: %{}

  defp release_rules(tenant_id, ready, user) do
    ids = ready |> Enum.flat_map(&Map.keys(&1.selection)) |> Enum.uniq()

    case DraftRules.waiting(tenant_id, ids, user) do
      {:ok, entries} ->
        rows = Enum.map(entries, & &1.row)
        Map.new(ready, &{&1.id, DraftRules.of_release(rows, &1.selection)})

      # Logged by `DraftRules.waiting/3`; the release itself still asks.
      {:error, _error} ->
        %{}
    end
  end

  # What an environment serves now: its own release when it runs one,
  # else what is live.
  defp before_side(overview, environment_id) do
    case Enum.find(overview, &(&1.key == environment_id)) do
      %{release: %{activated_at: %DateTime{}} = release, follows_default: false} -> release
      _none -> :live
    end
  end

  defp column_key(%{key: :default}), do: "live"
  defp column_key(%{key: key}), do: key

  defp touches(checks, release_id, key) do
    case Map.get(checks, {release_id, key}) do
      nil -> 0
      check -> ReleaseCheck.needing_a_look(check)
    end
  end

  defp touches_text(1), do: "Touches 1 alert rule"
  defp touches_text(n), do: "Touches #{n} alert rules"

  defp untouched_text(1), do: "1 other rule about these pipelines is not touched."
  defp untouched_text(n), do: "#{n} other rules about these pipelines are not touched."

  defp mark_text(:no_call), do: "Will match no call"
  defp mark_text(:cannot_tell), do: "Cannot tell"
  defp mark_text(:keeps), do: "Keeps matching"
  defp mark_text(:raises_differently), do: "Raises differently"

  defp mark_colour(:no_call), do: "orange"
  defp mark_colour(:keeps), do: "sky"
  defp mark_colour(_other), do: "gray"

  defp unhandled?(check, left) do
    Enum.any?(
      check.findings,
      &(&1.kind == :own and &1.mark in [:no_call, :cannot_tell] and
          not MapSet.member?(left, &1.id))
    )
  end

  defp open_finding(%{alert_panel: %{id: id, key: key}, alert_checks: checks}, rule_id) do
    with %{findings: findings} <- Map.get(checks, {id, key}),
         do: Enum.find(findings, &(&1.kind == :own and &1.id == rule_id))
  end

  defp open_finding(_assigns, _rule_id), do: nil

  # The open section: the release, the check and the action's button.
  defp alert_panel(%{alert_panel: nil}), do: nil

  defp alert_panel(%{alert_panel: %{id: id, key: key, action: action}} = assigns) do
    with %{} = release <- Enum.find(assigns.ready, &(&1.id == id)),
         %{} = check <- Map.get(assigns.alert_checks, {id, key}) do
      where = where_name(assigns, key)

      Map.merge(
        %{release: release, check: check, key: key, where: where},
        action_button(action, release, where, assigns)
      )
    end
  end

  defp action_button("activate", release, _where, assigns) do
    missing? = missing_count(assigns.variable_checks, release) > 0

    %{
      event: "activate",
      verb: "Activate",
      confirm: activate_confirm(release, assigns.unconfirmed),
      blocked: if(missing?, do: "Fill in the missing variables first")
    }
  end

  defp action_button("make_live", release, where, assigns) do
    environment = Enum.find(assigns.environments, &(&1.name == where))

    %{
      event: "make_live_in",
      verb: "Make live in #{where}",
      confirm: environment && make_live_confirm(environment, release, assigns.git_writes?),
      blocked: nil
    }
  end

  defp action_button("promote", release, where, assigns) do
    target = promote_target(assigns.overview, release, assigns.tenant)

    %{
      event: "promote",
      verb: "Promote to #{where}",
      confirm:
        target && promote_confirm(release, target, assigns.variable_checks, assigns.unconfirmed),
      blocked: nil
    }
  end

  defp where_name(_assigns, "live"), do: "Live"

  defp where_name(assigns, key) do
    Enum.find_value(assigns.environments, key, &(&1.id == key && &1.name))
  end

  # After an action, the rules the check found would match no call there.
  defp after_alerts(socket, release_id, key, where) do
    names =
      case Map.get(socket.assigns.alert_checks, {release_id, key}) do
        nil -> []
        check -> for f <- check.findings, f.kind == :own and f.mark == :no_call, do: f.name
      end

    socket
    |> assign(:alert_panel, nil)
    |> assign(:alert_left, MapSet.new())
    |> assign(:alert_after, if(names != [], do: %{where: where, names: names}))
  end

  defp release_environments(tenant_id, user) do
    if Licensing.feature_enabled?(:environments) do
      case Environment.by_tenant(tenant_id, actor: user, tenant: tenant_id) do
        {:ok, environments} ->
          Enum.filter(environments, &(&1.source == :releases))

        {:error, error} ->
          Logger.error("Failed to read the environments of #{tenant_id}: #{inspect(error)}")
          []
      end
    else
      []
    end
  end

  # A release's file, or its directory (`ReleaseDirectory`) zipped in a
  # folder named after it, for the Download hook.
  defp download(exported, release, "directory") do
    name = "release-#{release.version || release.number}"

    with {:ok, zip} <- exported |> ReleaseDirectory.files() |> ReleaseDirectory.zip(name) do
      {:ok,
       %{filename: name <> ".zip", content: Base.encode64(zip), content_type: "application/zip"}}
    end
  end

  defp download(exported, release, _file) do
    {:ok,
     %{
       filename: "release-#{release.version || release.number}.yaml",
       content: exported |> Exporter.to_yaml() |> Base.encode64(),
       content_type: "application/x-yaml"
     }}
  end
end
