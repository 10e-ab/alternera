defmodule AlterneraWeb.ExportLive do
  @moduledoc """
  The Export page: tick what of a tenant to export, and download it as
  one ZIP that the Import page reads. Everything Export all carries can
  be ticked: the pipelines, tests, recipes, schemas, API definitions,
  requests, systems, people and specs one by one, the settings by section, and
  the rest by group (environments, variables, usage plans, trusted
  issuers, reverse sites, clients, dismissed hosts, resource records, request types, alerts, alert rules).

  The pipelines and tests stand in trees grouped as the Pipelines and
  Tests trees are by default (`Components.PickTree`); a pipeline a ticked
  one calls comes along (`ExportLive.Selection`). The page lists what the
  pipelines need from the environment, the tenant variables, and offers
  to leave the plain ones' values out. Secrets never leave, clients
  travel by name only, and auth profiles are not exported.

  A ticked request brings its conversation, documents, tasks and request
  type, and ticks the pipelines it links to; a ticked system its
  conversation, documents and the tasks set on it; a ticked person their
  conversation and documents; a ticked spec its scenarios, its links and
  the tests that prove them by name, and the page says which of the
  things it points at are not exported (`Selection.missing_links/2`). The Clients group is offered to an actor
  who may read clients, the Trusted issuers group to a tenant admin, the Resource records group when the build can
  export them (`ResourceRecords.exportable?/0`).

  Download posts the ids to `ExportController.export_selection/2`, which
  reads each as the user may read it and masks the tests as Export all
  does. `?select=pipelines`, `tests` or `everything` opens the page with
  those ticked (the Pipelines and Tests pages' Export buttons).
  """

  use AlterneraWeb, :live_view

  require Logger

  alias Alternera.Accounts.EffectiveRole
  alias Alternera.Accounts.Tenant
  alias Alternera.ExportImport.Exporter
  alias Alternera.ExportImport.ResourceRecords
  alias Alternera.Intakes.Flow
  alias Alternera.Intakes.Intake
  alias Alternera.Landscape.ExternalSystem
  alias Alternera.Landscape.Person
  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Recipes
  alias Alternera.Pipelines.Schema
  alias Alternera.Pipelines.Triggers.Transfer
  alias Alternera.Settings
  alias Alternera.Specs.Library, as: Specs
  alias Alternera.Testing.Test, as: TestResource
  alias AlterneraWeb.Components.PickTree
  alias AlterneraWeb.ExportLive.Selection
  alias AlterneraWeb.ImportLive.RecordPick
  alias AlterneraWeb.LiveUserAuth

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_required}

  @events ~w(pick_pipeline pick_pipeline_group pick_pipelines_all pipeline_view
             pipeline_group_toggle pipeline_groups_open pick_test pick_test_group pick_tests_all
             test_view test_group_toggle test_groups_open pick_recipe pick_recipes_all
             pick_schema pick_schemas_all pick_api_definition pick_api_definitions_all
             pick_section pick_sections_all pick_request pick_requests_all pick_system
             pick_systems_all pick_person pick_people_all pick_spec pick_specs_all
             pick_group pick_groups_all
             variable_values select_everything select_nothing)

  @impl true
  def mount(_params, _session, socket) do
    current_user = socket.assigns[:current_user]

    {:ok,
     socket
     |> assign(:page_title, "Export")
     |> assign(:current_scope, current_user)
     |> assign(:export_tenant_id, nil)
     |> assign(:export_tenant_name, nil)
     |> assign(:selection, nil)
     |> assign(included: nil, called_by: %{}, linked_from: %{}, missing_calls: [])
     |> assign(manifest: nil, summary: nil)
     |> assign(:error, nil)}
  end

  @impl true
  def handle_params(params, _url, socket) do
    user = socket.assigns.current_user
    tenant_id = params["tenant_id"] || user.current_tenant_id

    case LiveUserAuth.resolve_tenant_from_params(%{"tenant_id" => tenant_id}, user) do
      {:ok, tenant} ->
        {:noreply,
         socket
         |> assign(:export_tenant_id, tenant.id)
         |> assign(:export_tenant_name, tenant.name)
         |> load(tenant, user, params["select"])}

      {:error, reason} ->
        message =
          case reason do
            :no_access -> "You do not have access to this tenant"
            :disabled -> "This tenant is disabled"
            :not_found -> "Tenant not found"
          end

        Logger.warning(
          "User #{user.id} refused export of tenant #{inspect(tenant_id)}: #{message}"
        )

        {:noreply, socket |> put_flash(:error, message) |> push_navigate(to: ~p"/import")}
    end
  end

  # Import into the tenant being exported from, not the user's stored
  # default, which may be another one.
  defp import_path(nil), do: ~p"/import"
  defp import_path(tenant_id), do: ~p"/import?tenant_id=#{tenant_id}"

  # Every record read as the user may read it, as the download reads them.
  defp load(socket, %Tenant{} = tenant, user, select) do
    with {:ok, pipelines} <- read(Pipeline, user, tenant.id),
         {:ok, tests} <- read_tests(user, tenant.id),
         {:ok, recipes} <- Recipes.list(tenant.id),
         {:ok, schemas} <- Schema.list_for_tenant(tenant.id, actor: user, tenant: tenant.id),
         {:ok, definitions} <-
           ApiDefinition.list_for_tenant(tenant.id, actor: user, tenant: tenant.id),
         {:ok, requests} <- read_requests(user, tenant.id),
         {:ok, systems} <- read_systems(user, tenant.id),
         {:ok, people} <- read_people(user, tenant.id),
         {:ok, specs} <- read_specs(user, tenant.id) do
      # Each pipeline with its triggers' documents, whose variables the
      # selection's manifest lists as the download's does. The manifest
      # reads no client, so their names are not read (`%{}`).
      triggers = Transfer.documents(Enum.map(pipelines, & &1.id), tenant.id, %{})

      pipelines =
        Enum.map(pipelines, &Map.put(&1, :triggers, Map.get(triggers, to_string(&1.id), [])))

      selection =
        %{
          pipelines: Enum.sort_by(pipelines, &{&1.priority, &1.name}),
          tests: Enum.sort_by(tests, & &1.name),
          recipes: Enum.sort_by(recipes, & &1.title),
          schemas: schemas,
          api_definitions: definitions,
          sections: settings_sections(tenant),
          requests: Enum.sort_by(requests, &String.downcase(&1.title)),
          systems: Enum.sort_by(systems, &String.downcase(&1.name)),
          people: Enum.sort_by(people, &String.downcase(&1.name)),
          specs: specs,
          groups: groups(user, tenant.id)
        }
        |> Selection.new(
          pipeline_keys: Settings.get_default_pipeline_organize_by(tenant.id),
          test_keys: Settings.get_default_test_organize_by(tenant.id)
        )
        |> preselect(select)

      socket |> assign_selection(selection) |> assign(error: nil)
    else
      {:error, error} ->
        Logger.error("Export page: could not read tenant #{tenant.id}: #{inspect(error)}")

        assign(socket,
          selection: nil,
          error: "The tenant's records could not be read."
        )
    end
  end

  # The selection with what it exports, worked out here once per change
  # rather than on every render.
  defp assign_selection(socket, selection) do
    derived = Selection.derive(selection)

    assign(socket,
      selection: selection,
      included: derived.included,
      called_by: derived.called_by,
      linked_from: derived.linked_from,
      missing_calls: derived.missing_calls,
      missing_links: Selection.missing_links(selection, derived.included),
      manifest: derived.manifest,
      summary: summary(selection, derived.included)
    )
  end

  defp read(resource, user, tenant_id), do: Ash.read(resource, actor: user, tenant: tenant_id)

  defp read_tests(user, tenant_id) do
    TestResource
    |> Ash.Query.select([:id, :name, :type, :host_pattern, :labels])
    |> Ash.read(actor: user, tenant: tenant_id)
  end

  # A request with what the page shows of it and the pipelines it links
  # to or its flows name, which a tick brings along.
  defp read_requests(user, tenant_id) do
    Intake
    |> Ash.Query.select([:id, :title, :status, :build_number, :flows])
    |> Ash.Query.load([:links, intake_type: [:name]])
    |> Ash.read(actor: user, tenant: tenant_id)
    |> case do
      {:ok, requests} ->
        {:ok,
         Enum.map(requests, fn request ->
           linked = for %{kind: :pipeline, target_id: id} <- request.links, do: to_string(id)
           named = for %{"pipeline_id" => id} <- request.flows || [], is_binary(id), do: id

           %{
             id: request.id,
             title: request.title,
             type: request.intake_type.name,
             status: Flow.label(request.status, request.build_number),
             pipeline_ids: Enum.uniq(linked ++ named)
           }
         end)}

      error ->
        error
    end
  end

  defp read_systems(user, tenant_id) do
    ExternalSystem
    |> Ash.Query.select([:id, :name, :key])
    |> Ash.read(actor: user, tenant: tenant_id)
  end

  # A person with the systems they have a part in: the import refuses a
  # person whose part names a system it does not find.
  defp read_people(user, tenant_id) do
    Person
    |> Ash.Query.select([:id, :name])
    |> Ash.Query.load(roles: [:external_system])
    |> Ash.read(actor: user, tenant: tenant_id)
    |> case do
      {:ok, people} ->
        {:ok,
         Enum.map(people, fn person ->
           systems =
             person.roles
             |> Enum.map(&%{id: &1.external_system.id, name: &1.external_system.name})
             |> Enum.uniq()

           %{id: person.id, name: person.name, systems: systems}
         end)}

      error ->
        error
    end
  end

  # A spec with what it points at that still exists: a tick does not
  # bring those, and the page says which are not exported.
  defp read_specs(user, tenant_id) do
    with {:ok, specs} <- Specs.list(tenant_id, user) do
      {:ok,
       Enum.map(specs, fn entry ->
         links =
           for link <- entry.participants ++ entry.pipelines ++ entry.api_definitions,
               link.exists?,
               do: %{kind: link.kind, id: link.id, name: link.name}

         %{
           id: entry.spec.id,
           name: entry.spec.name,
           scenarios: entry.counts |> Map.values() |> Enum.sum(),
           links: links
         }
       end)}
    end
  end

  # What else Export all carries, by group, under the names
  # `ExportController.export_selection/2` reads. The clients are offered
  # to an actor their read policy admits (the controller's
  # `reads_clients?/2`), the trusted issuers to a tenant admin
  # (`reads_trusted_issuers?/2`), the resource records when the build can export
  # them.
  defp groups(user, tenant_id) do
    clients? = EffectiveRole.one_of?(user, tenant_id, [:tenant_admin, :test_admin])
    issuers? = EffectiveRole.one_of?(user, tenant_id, [:tenant_admin])

    [
      {"environments", "Environments", "The environments and their settings", true},
      {"variables", "Variables", "The tenant's variables; a secret travels without its value",
       true},
      {"usage_plans", "Usage plans", "The usage plans: rates and quotas", true},
      {"trusted_issuers", "Trusted issuers",
       "The identity providers reverse sites trust; an auth profile travels by name only",
       issuers?},
      {"reverse_sites", "Reverse sites", "The reverse sites with their hostnames", true},
      {"clients", "Clients", "The clients, without their credentials", clients?},
      {"dismissed_hosts", "Dismissed hosts", "The hosts dismissed as no system", true},
      {"resources", "Resource records", "The records of the resource packages",
       ResourceRecords.exportable?()},
      {"request_types", "Request types",
       "Every request type, with every version. A ticked request brings its own type without this.",
       true},
      {"other_tasks", "Other tasks",
       "The tasks on neither a request nor a system. A request's and a system's tasks travel with them.",
       true},
      {"alerts", "Alerts and Solved before", "The alerts and the Solved before entries", true},
      {"alert_rules", "Alert rules", "The alert rules' settings", true}
    ]
    |> Enum.filter(&elem(&1, 3))
    |> Enum.map(fn {name, label, hint, _shown} -> %{name: name, label: label, hint: hint} end)
  end

  defp settings_sections(tenant) do
    tenant
    |> Exporter.export_settings()
    |> Map.drop(["format_version", "resource_type"])
    |> Map.keys()
    |> Enum.sort()
  end

  defp preselect(selection, "pipelines"), do: Selection.select(selection, :pipelines)
  defp preselect(selection, "tests"), do: Selection.select(selection, :tests)
  defp preselect(selection, "everything"), do: Selection.select(selection, :everything)
  defp preselect(selection, _none), do: selection

  @impl true
  def handle_event(event, params, %{assigns: %{selection: %{} = selection}} = socket)
      when event in @events do
    case Selection.handle(event, params, selection) do
      {:ok, selection} ->
        {:noreply, assign_selection(socket, selection)}

      :error ->
        Logger.warning("Export: ignoring #{inspect(event)} (#{inspect(params)})")
        {:noreply, socket}
    end
  end

  def handle_event(event, params, socket) do
    Logger.warning("Export: ignoring #{inspect(event)} (#{inspect(params)}) with nothing loaded")
    {:noreply, socket}
  end

  # ---- Render --------------------------------------------------------------

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      current_scope={@current_scope}
      current_user={@current_user}
      user_tenants={@user_tenants}
      environment_picker={assigns[:environment_picker]}
      default_tenant_id={@default_tenant_id}
      static_changed?={@static_changed?}
      alerts_count={assigns[:alerts_count]}
      current_uri="/export"
    >
      <div class="w-full">
        <div class="mb-6 flex flex-wrap items-start gap-3">
          <div class="flex-1">
            <h1 class="text-2xl font-bold text-gray-900 dark:text-white">
              Export <.help_link topic={:import_export} />
            </h1>
            <p :if={@export_tenant_name} class="mt-1 text-sm text-gray-600 dark:text-gray-300">
              Exporting from
              <span class="font-medium text-gray-900 dark:text-white">{@export_tenant_name}</span>
              — tick what to export, then download it as a ZIP that Import reads.
            </p>
          </div>
          <.link
            id="export-import-link"
            data-palette-section="Actions"
            navigate={import_path(@export_tenant_id)}
            class="alternera-btn alternera-btn-secondary alternera-btn-sm"
          >
            <.icon name="hero-arrow-up-tray" class="w-3.5 h-3.5 mr-1" /> Import
          </.link>
        </div>

        <.callout :if={@error} kind={:error} class="mb-6">{@error}</.callout>

        <div :if={@selection} class="space-y-6 pb-24">
          <div class="flex flex-wrap items-center gap-2" data-palette-section="Selection">
            <button
              type="button"
              id="export-select-everything"
              phx-click="select_everything"
              class="alternera-btn alternera-btn-secondary alternera-btn-sm"
            >
              Tick everything
            </button>
            <button
              type="button"
              id="export-select-nothing"
              phx-click="select_nothing"
              class="alternera-btn alternera-btn-secondary alternera-btn-sm"
            >
              Untick everything
            </button>
          </div>

          <.pipelines_section
            selection={@selection}
            included={@included}
            called_by={@called_by}
            linked_from={@linked_from}
            missing_calls={@missing_calls}
          />
          <.variables_section selection={@selection} manifest={@manifest} />
          <.tests_section selection={@selection} />
          <.recipes_section selection={@selection} />
          <.schemas_section selection={@selection} />
          <.api_definitions_section selection={@selection} />
          <.requests_section selection={@selection} />
          <.systems_section selection={@selection} />
          <.people_section selection={@selection} />
          <.specs_section selection={@selection} missing={@missing_links} />
          <.settings_section selection={@selection} />
          <.groups_section selection={@selection} />
        </div>

        <div
          :if={@selection}
          id="export-bar"
          class="alternera-card sticky bottom-4 z-10 flex flex-wrap items-center gap-3 px-4 py-3"
        >
          <span id="export-summary" class="text-sm text-gray-700 dark:text-gray-200">
            {@summary}
          </span>
          <span class="flex-1"></span>
          <form id="export-form" action={~p"/export/selection"} method="post">
            <input type="hidden" name="_csrf_token" value={Plug.CSRFProtection.get_csrf_token()} />
            <input type="hidden" name="tenant_id" value={@export_tenant_id} />
            <input
              type="hidden"
              name="variable_values"
              value={to_string(@selection.variable_values)}
            />
            <input :for={id <- Enum.sort(@included)} type="hidden" name="pipelines[]" value={id} />
            <input
              :for={id <- Enum.sort(@selection.tests_picked)}
              type="hidden"
              name="tests[]"
              value={id}
            />
            <input
              :for={id <- Enum.sort(@selection.recipes_picked)}
              type="hidden"
              name="recipes[]"
              value={id}
            />
            <input
              :for={id <- Enum.sort(@selection.schemas_picked)}
              type="hidden"
              name="schemas[]"
              value={id}
            />
            <input
              :for={id <- Enum.sort(@selection.api_definitions_picked)}
              type="hidden"
              name="api_definitions[]"
              value={id}
            />
            <input
              :for={section <- Enum.sort(@selection.sections_picked)}
              type="hidden"
              name="settings[]"
              value={section}
            />
            <input
              :for={id <- Enum.sort(@selection.requests_picked)}
              type="hidden"
              name="requests[]"
              value={id}
            />
            <input
              :for={id <- Enum.sort(@selection.systems_picked)}
              type="hidden"
              name="systems[]"
              value={id}
            />
            <input
              :for={id <- Enum.sort(@selection.people_picked)}
              type="hidden"
              name="people[]"
              value={id}
            />
            <input
              :for={id <- Enum.sort(@selection.specs_picked)}
              type="hidden"
              name="specs[]"
              value={id}
            />
            <input
              :for={group <- Enum.sort(@selection.groups_picked)}
              type="hidden"
              name="groups[]"
              value={group}
            />
            <button
              type="submit"
              id="export-download"
              disabled={Selection.empty?(@selection)}
              class="alternera-btn alternera-btn-primary"
            >
              <.icon name="hero-arrow-down-tray" class="w-4 h-4 mr-1" /> Download ZIP
            </button>
          </form>
        </div>
      </div>
    </Layouts.app>
    """
  end

  defp summary(selection, included) do
    parts =
      [
        {MapSet.size(included), "pipeline(s)"},
        {MapSet.size(selection.tests_picked), "test(s)"},
        {MapSet.size(selection.recipes_picked), "recipe(s)"},
        {MapSet.size(selection.schemas_picked), "schema(s)"},
        {MapSet.size(selection.api_definitions_picked), "API definition(s)"},
        {MapSet.size(selection.requests_picked), "request(s)"},
        {MapSet.size(selection.systems_picked), "system(s)"},
        {MapSet.size(selection.people_picked), "person(s)"},
        {MapSet.size(selection.specs_picked), "spec(s)"},
        {MapSet.size(selection.sections_picked), "settings section(s)"},
        {MapSet.size(selection.groups_picked), "other group(s)"}
      ]
      |> Enum.reject(fn {count, _noun} -> count == 0 end)
      |> Enum.map(fn {count, noun} -> "#{count} #{noun}" end)

    if parts == [], do: "Nothing ticked yet.", else: "Exports " <> Enum.join(parts, ", ") <> "."
  end

  # ---- Pipelines -----------------------------------------------------------

  attr :selection, :map, required: true
  attr :included, :any, required: true
  attr :called_by, :map, required: true
  attr :linked_from, :map, required: true
  attr :missing_calls, :list, required: true

  defp pipelines_section(assigns) do
    nodes = Selection.pipeline_tree(assigns.selection)

    assigns =
      assign(assigns,
        nodes: nodes,
        grouped?: match?([{:group, _} | _], nodes),
        all?:
          assigns.selection.pipelines != [] and
            MapSet.size(assigns.included) == length(assigns.selection.pipelines)
      )

    ~H"""
    <div id="export-pipelines">
      <.alternera_section title="Pipelines" padding="compact">
        <p
          :if={@selection.pipelines == []}
          id="export-pipelines-none"
          class="text-sm text-gray-500 dark:text-gray-300"
        >
          This tenant has no pipelines.
        </p>
        <div :if={@selection.pipelines != []}>
          <div class="mb-3 flex flex-wrap items-center gap-2 text-sm">
            <label class="inline-flex items-center gap-2 text-gray-600 dark:text-gray-300">
              <input
                type="checkbox"
                id="export-pipelines-all"
                checked={@all?}
                phx-click="pick_pipelines_all"
                class="alternera-check"
              /> Tick the pipelines to export. A pipeline a ticked one calls comes along,
              and one a ticked request links to.
            </label>
            <span class="flex-1"></span>
            <span id="export-pipelines-count" class="text-xs text-gray-500 dark:text-gray-400">
              {MapSet.size(@included)} of {length(@selection.pipelines)} exported
            </span>
          </div>
          <PickTree.view_bar
            id="export-pipelines-view"
            view={@selection.pipeline_view}
            grouped={@grouped?}
            keys={Selection.pipeline_tree_keys(@selection)}
            view_event="pipeline_view"
            open_event="pipeline_groups_open"
          />
          <div class="divide-y divide-gray-200 dark:divide-gray-700">
            <.pipeline_nodes
              nodes={@nodes}
              selection={@selection}
              included={@included}
              called_by={@called_by}
              linked_from={@linked_from}
            />
          </div>
        </div>
        <.callout
          :if={@missing_calls != []}
          id="export-missing-calls"
          kind={:warning}
          class="mt-3"
        >
          <ul class="list-disc pl-5 space-y-1">
            <li :for={{caller, callee} <- @missing_calls}>
              {caller} calls {callee}, which is not exported: on import the call finds a
              pipeline named {callee} there, or nothing.
            </li>
          </ul>
        </.callout>
      </.alternera_section>
    </div>
    """
  end

  attr :nodes, :list, required: true
  attr :selection, :map, required: true
  attr :included, :any, required: true
  attr :called_by, :map, required: true
  attr :linked_from, :map, required: true

  defp pipeline_nodes(assigns) do
    ~H"""
    <%= for node <- @nodes do %>
      <%= case node do %>
        <% {:item, pipeline} -> %>
          <.pipeline_row
            pipeline={pipeline}
            ticked={MapSet.member?(@included, Selection.id(pipeline))}
            callers={Map.get(@called_by, Selection.id(pipeline))}
            requests={Map.get(@linked_from, Selection.id(pipeline))}
          />
        <% {:group, group} -> %>
          <% ids = Enum.map(group.items, &Selection.id/1) %>
          <PickTree.group_row
            id={"export-pipelines-group-#{group.dom_id}"}
            group={group}
            open={PickTree.open?(group, @selection.pipeline_flipped)}
            tickable={length(ids)}
            ticked={Enum.count(ids, &MapSet.member?(@included, &1))}
            tick_label={"Export every pipeline with #{group.key} #{group.value}"}
            tick_event="pick_pipeline_group"
            toggle_event="pipeline_group_toggle"
            ticked_word="exported"
          >
            <.pipeline_nodes
              nodes={group.children}
              selection={@selection}
              included={@included}
              called_by={@called_by}
              linked_from={@linked_from}
            />
          </PickTree.group_row>
      <% end %>
    <% end %>
    """
  end

  attr :pipeline, :map, required: true
  attr :ticked, :boolean, required: true
  attr :callers, :list, default: nil
  attr :requests, :list, default: nil

  defp pipeline_row(assigns) do
    ~H"""
    <label
      id={"export-pipeline-#{@pipeline.id}"}
      class="flex flex-wrap items-center gap-2 py-2 text-sm cursor-pointer"
    >
      <input
        type="checkbox"
        id={"export-pipeline-#{@pipeline.id}-pick"}
        checked={@ticked}
        phx-click="pick_pipeline"
        phx-value-id={@pipeline.id}
        class="alternera-check"
      />
      <span class="font-medium text-gray-900 dark:text-gray-100">{@pipeline.name}</span>
      <span class="font-mono text-xs text-gray-500 dark:text-gray-400">{@pipeline.host_pattern}</span>
      <.alternera_badge :if={@pipeline.private} color="gray">private</.alternera_badge>
      <.alternera_badge :if={@pipeline.enabled == false} color="gray">disabled</.alternera_badge>
      <.alternera_badge
        :if={@callers}
        id={"export-pipeline-#{@pipeline.id}-called"}
        color="sky"
        title="Exported because a ticked pipeline calls it"
      >
        called by {Enum.join(@callers, ", ")}
      </.alternera_badge>
      <.alternera_badge
        :if={@requests}
        id={"export-pipeline-#{@pipeline.id}-linked"}
        color="sky"
        title="Exported because a ticked request links to it"
      >
        linked from {Enum.join(@requests, ", ")}
      </.alternera_badge>
    </label>
    """
  end

  # ---- Variables -------------------------------------------------------------

  attr :selection, :map, required: true
  attr :manifest, :map, required: true

  defp variables_section(assigns) do
    ~H"""
    <div :if={@manifest.variables != [] or @manifest.unseen != []} id="export-variables">
      <.alternera_section
        title="Tenant variables"
        description="What the exported pipelines read from the environment. The file names each one, so the import can offer to create what the target lacks."
        padding="compact"
      >
        <label class="mb-3 inline-flex items-center gap-2 text-sm text-gray-700 dark:text-gray-200">
          <input
            type="checkbox"
            id="export-variable-values"
            checked={@selection.variable_values}
            phx-click="variable_values"
            class="alternera-check"
          /> Include the values of plain variables, as suggestions for the target
        </label>
        <table :if={@manifest.variables != []} class="alternera-table alternera-table-compact text-sm">
          <thead>
            <tr>
              <th>Variable</th>
              <th>Kind</th>
              <th>In the file</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={variable <- @manifest.variables} id={"export-variable-#{variable.name}"}>
              <td class="font-mono">{variable.name}</td>
              <td>{variable.kind}</td>
              <td class="text-gray-600 dark:text-gray-300">
                {variable_note(variable, @selection.variable_values)}
              </td>
            </tr>
          </tbody>
        </table>
        <p
          :if={@manifest.unseen != []}
          id="export-variables-unseen"
          class="mt-2 text-xs text-gray-500 dark:text-gray-400"
        >
          {length(@manifest.unseen)} step(s) may read variables by a name the file cannot show.
        </p>
      </.alternera_section>
    </div>
    """
  end

  defp variable_note(%{kind: :secret}, _values), do: "Name only: a secret's value never leaves."
  defp variable_note(_variable, true), do: "Name and value"
  defp variable_note(_variable, false), do: "Name only"

  # ---- Tests -----------------------------------------------------------------

  attr :selection, :map, required: true

  defp tests_section(assigns) do
    nodes = Selection.test_tree(assigns.selection)

    assigns =
      assign(assigns,
        nodes: nodes,
        grouped?: match?([{:group, _} | _], nodes),
        all?:
          assigns.selection.tests != [] and
            MapSet.size(assigns.selection.tests_picked) == length(assigns.selection.tests)
      )

    ~H"""
    <div id="export-tests">
      <.alternera_section title="Tests" padding="compact">
        <p
          :if={@selection.tests == []}
          id="export-tests-none"
          class="text-sm text-gray-500 dark:text-gray-300"
        >
          This tenant has no tests.
        </p>
        <div :if={@selection.tests != []}>
          <div class="mb-3 flex flex-wrap items-center gap-2 text-sm">
            <label class="inline-flex items-center gap-2 text-gray-600 dark:text-gray-300">
              <input
                type="checkbox"
                id="export-tests-all"
                checked={@all?}
                phx-click="pick_tests_all"
                class="alternera-check"
              /> Tick the tests to export. Recorded values are masked as you see them.
            </label>
            <span class="flex-1"></span>
            <span id="export-tests-count" class="text-xs text-gray-500 dark:text-gray-400">
              {MapSet.size(@selection.tests_picked)} of {length(@selection.tests)} exported
            </span>
          </div>
          <PickTree.view_bar
            id="export-tests-view"
            view={@selection.test_view}
            grouped={@grouped?}
            keys={Selection.test_tree_keys(@selection)}
            view_event="test_view"
            open_event="test_groups_open"
          />
          <div class="divide-y divide-gray-200 dark:divide-gray-700">
            <.test_nodes nodes={@nodes} selection={@selection} />
          </div>
        </div>
      </.alternera_section>
    </div>
    """
  end

  attr :nodes, :list, required: true
  attr :selection, :map, required: true

  defp test_nodes(assigns) do
    ~H"""
    <%= for node <- @nodes do %>
      <%= case node do %>
        <% {:item, test} -> %>
          <label
            id={"export-test-#{test.id}"}
            class="flex flex-wrap items-center gap-2 py-2 text-sm cursor-pointer"
          >
            <input
              type="checkbox"
              id={"export-test-#{test.id}-pick"}
              checked={MapSet.member?(@selection.tests_picked, Selection.id(test))}
              phx-click="pick_test"
              phx-value-id={test.id}
              class="alternera-check"
            />
            <span class="font-medium text-gray-900 dark:text-gray-100">{test.name}</span>
            <.alternera_badge color="gray">{test.type}</.alternera_badge>
            <span class="font-mono text-xs text-gray-500 dark:text-gray-400">
              {test.host_pattern}
            </span>
          </label>
        <% {:group, group} -> %>
          <% ids = Enum.map(group.items, &Selection.id/1) %>
          <PickTree.group_row
            id={"export-tests-group-#{group.dom_id}"}
            group={group}
            open={PickTree.open?(group, @selection.test_flipped)}
            tickable={length(ids)}
            ticked={Enum.count(ids, &MapSet.member?(@selection.tests_picked, &1))}
            tick_label={"Export every test with #{group.key} #{group.value}"}
            tick_event="pick_test_group"
            toggle_event="test_group_toggle"
            ticked_word="exported"
          >
            <.test_nodes nodes={group.children} selection={@selection} />
          </PickTree.group_row>
      <% end %>
    <% end %>
    """
  end

  # ---- Recipes and settings --------------------------------------------------

  attr :selection, :map, required: true

  defp recipes_section(assigns) do
    ~H"""
    <div :if={@selection.recipes != []} id="export-recipes">
      <.alternera_section
        title="Recipes"
        padding="compact"
      >
        <label class="mb-2 inline-flex items-center gap-2 text-sm text-gray-600 dark:text-gray-300">
          <input
            type="checkbox"
            id="export-recipes-all"
            checked={MapSet.size(@selection.recipes_picked) == length(@selection.recipes)}
            phx-click="pick_recipes_all"
            class="alternera-check"
          /> Tick the recipes to export.
        </label>
        <div class="divide-y divide-gray-200 dark:divide-gray-700">
          <label
            :for={recipe <- @selection.recipes}
            id={"export-recipe-#{recipe.id}"}
            class="flex flex-wrap items-center gap-2 py-2 text-sm cursor-pointer"
          >
            <input
              type="checkbox"
              id={"export-recipe-#{recipe.id}-pick"}
              checked={MapSet.member?(@selection.recipes_picked, Selection.id(recipe))}
              phx-click="pick_recipe"
              phx-value-id={recipe.id}
              class="alternera-check"
            />
            <span class="font-medium text-gray-900 dark:text-gray-100">{recipe.title}</span>
            <.alternera_badge :if={recipe.category} color="gray">{recipe.category}</.alternera_badge>
            <.alternera_badge :if={recipe.stale} color="amber">stale</.alternera_badge>
          </label>
        </div>
      </.alternera_section>
    </div>
    """
  end

  attr :selection, :map, required: true

  defp schemas_section(assigns) do
    ~H"""
    <div :if={@selection.schemas != []} id="export-schemas">
      <.alternera_section
        title="Schemas"
        description="The import writes them before the pipelines that refer to them."
        padding="compact"
      >
        <label class="mb-2 inline-flex items-center gap-2 text-sm text-gray-600 dark:text-gray-300">
          <input
            type="checkbox"
            id="export-schemas-all"
            checked={MapSet.size(@selection.schemas_picked) == length(@selection.schemas)}
            phx-click="pick_schemas_all"
            class="alternera-check"
          /> Tick the schemas to export.
        </label>
        <div class="divide-y divide-gray-200 dark:divide-gray-700">
          <label
            :for={schema <- @selection.schemas}
            id={"export-schema-#{schema.id}"}
            class="flex flex-wrap items-center gap-2 py-2 text-sm cursor-pointer"
          >
            <input
              type="checkbox"
              id={"export-schema-#{schema.id}-pick"}
              checked={MapSet.member?(@selection.schemas_picked, Selection.id(schema))}
              phx-click="pick_schema"
              phx-value-id={schema.id}
              class="alternera-check"
            />
            <span class="font-mono font-medium text-gray-900 dark:text-gray-100">{schema.name}</span>
            <span :if={schema.description} class="text-gray-500 dark:text-gray-400">
              {schema.description}
            </span>
          </label>
        </div>
      </.alternera_section>
    </div>
    """
  end

  attr :selection, :map, required: true

  defp api_definitions_section(assigns) do
    ~H"""
    <div :if={@selection.api_definitions != []} id="export-api-definitions">
      <.alternera_section
        title="API definitions"
        description="The import writes them after the schemas they refer to; tick those schemas too."
        padding="compact"
      >
        <label class="mb-2 inline-flex items-center gap-2 text-sm text-gray-600 dark:text-gray-300">
          <input
            type="checkbox"
            id="export-api-definitions-all"
            checked={
              MapSet.size(@selection.api_definitions_picked) == length(@selection.api_definitions)
            }
            phx-click="pick_api_definitions_all"
            class="alternera-check"
          /> Tick the API definitions to export.
        </label>
        <div class="divide-y divide-gray-200 dark:divide-gray-700">
          <label
            :for={definition <- @selection.api_definitions}
            id={"export-api-definition-#{definition.id}"}
            class="flex flex-wrap items-center gap-2 py-2 text-sm cursor-pointer"
          >
            <input
              type="checkbox"
              id={"export-api-definition-#{definition.id}-pick"}
              checked={MapSet.member?(@selection.api_definitions_picked, Selection.id(definition))}
              phx-click="pick_api_definition"
              phx-value-id={definition.id}
              class="alternera-check"
            />
            <span class="font-medium text-gray-900 dark:text-gray-100">{definition.name}</span>
            <span class="font-mono text-gray-500 dark:text-gray-400">{definition.namespace}</span>
            <span :if={definition.description} class="text-gray-500 dark:text-gray-400">
              {definition.description}
            </span>
          </label>
        </div>
      </.alternera_section>
    </div>
    """
  end

  # ---- Requests, systems and people ------------------------------------------

  attr :selection, :map, required: true

  defp requests_section(assigns) do
    assigns = assign(assigns, :types, Selection.request_types(assigns.selection))

    ~H"""
    <div :if={@selection.requests != []} id="export-requests">
      <.alternera_section
        title="Requests"
        description="A ticked request brings its conversation, its documents, its tasks with their comments and time, and its request type, and ticks the pipelines it links to."
        padding="compact"
      >
        <label class="mb-2 inline-flex items-center gap-2 text-sm text-gray-600 dark:text-gray-300">
          <input
            type="checkbox"
            id="export-requests-all"
            checked={MapSet.size(@selection.requests_picked) == length(@selection.requests)}
            phx-click="pick_requests_all"
            class="alternera-check"
          /> Tick the requests to export.
        </label>
        <div class="divide-y divide-gray-200 dark:divide-gray-700">
          <label
            :for={request <- @selection.requests}
            id={"export-request-#{request.id}"}
            class="flex flex-wrap items-center gap-2 py-2 text-sm cursor-pointer"
          >
            <input
              type="checkbox"
              id={"export-request-#{request.id}-pick"}
              checked={MapSet.member?(@selection.requests_picked, Selection.id(request))}
              phx-click="pick_request"
              phx-value-id={request.id}
              class="alternera-check"
            />
            <span class="font-medium text-gray-900 dark:text-gray-100">{request.title}</span>
            <span class="text-gray-500 dark:text-gray-400">{request.type}</span>
            <.alternera_badge color="gray">{request.status}</.alternera_badge>
          </label>
        </div>
        <p
          :if={@types != []}
          id="export-requests-types"
          class="mt-2 text-xs text-gray-500 dark:text-gray-400"
        >
          Request types exported with them: {Enum.join(@types, ", ")}.
        </p>
      </.alternera_section>
    </div>
    """
  end

  attr :selection, :map, required: true

  defp systems_section(assigns) do
    ~H"""
    <div :if={@selection.systems != []} id="export-systems">
      <.alternera_section
        title="Systems"
        description="A ticked system brings its conversation, its documents and the tasks set on the system itself. A task of a request travels with its request."
        padding="compact"
      >
        <label class="mb-2 inline-flex items-center gap-2 text-sm text-gray-600 dark:text-gray-300">
          <input
            type="checkbox"
            id="export-systems-all"
            checked={MapSet.size(@selection.systems_picked) == length(@selection.systems)}
            phx-click="pick_systems_all"
            class="alternera-check"
          /> Tick the systems to export.
        </label>
        <div class="divide-y divide-gray-200 dark:divide-gray-700">
          <label
            :for={system <- @selection.systems}
            id={"export-system-#{system.id}"}
            class="flex flex-wrap items-center gap-2 py-2 text-sm cursor-pointer"
          >
            <input
              type="checkbox"
              id={"export-system-#{system.id}-pick"}
              checked={MapSet.member?(@selection.systems_picked, Selection.id(system))}
              phx-click="pick_system"
              phx-value-id={system.id}
              class="alternera-check"
            />
            <span class="font-medium text-gray-900 dark:text-gray-100">{system.name}</span>
            <span class="font-mono text-xs text-gray-500 dark:text-gray-400">{system.key}</span>
          </label>
        </div>
      </.alternera_section>
    </div>
    """
  end

  attr :selection, :map, required: true

  defp people_section(assigns) do
    assigns = assign(assigns, :missing, Selection.missing_systems(assigns.selection))

    ~H"""
    <div :if={@selection.people != []} id="export-people">
      <.alternera_section
        title="People"
        description="A ticked person brings their conversation and their documents."
        padding="compact"
      >
        <label class="mb-2 inline-flex items-center gap-2 text-sm text-gray-600 dark:text-gray-300">
          <input
            type="checkbox"
            id="export-people-all"
            checked={MapSet.size(@selection.people_picked) == length(@selection.people)}
            phx-click="pick_people_all"
            class="alternera-check"
          /> Tick the people to export.
        </label>
        <div class="divide-y divide-gray-200 dark:divide-gray-700">
          <label
            :for={person <- @selection.people}
            id={"export-person-#{person.id}"}
            class="flex flex-wrap items-center gap-2 py-2 text-sm cursor-pointer"
          >
            <input
              type="checkbox"
              id={"export-person-#{person.id}-pick"}
              checked={MapSet.member?(@selection.people_picked, Selection.id(person))}
              phx-click="pick_person"
              phx-value-id={person.id}
              class="alternera-check"
            />
            <span class="font-medium text-gray-900 dark:text-gray-100">{person.name}</span>
            <span :if={person.systems != []} class="text-gray-500 dark:text-gray-400">
              {Enum.map_join(person.systems, ", ", & &1.name)}
            </span>
          </label>
        </div>
        <.callout :if={@missing != []} id="export-missing-systems" kind={:warning} class="mt-3">
          <ul class="list-disc pl-5 space-y-1">
            <li :for={{person, system} <- @missing}>
              {person} has a part in {system}, which is not exported: the import refuses {person} unless the target has that system.
            </li>
          </ul>
        </.callout>
      </.alternera_section>
    </div>
    """
  end

  attr :selection, :map, required: true
  attr :missing, :list, required: true

  defp specs_section(assigns) do
    ~H"""
    <div :if={@selection.specs != []} id="export-specs">
      <.alternera_section
        title="Specs"
        description="A ticked spec brings its headings, its scenarios, its links and the tests that prove its scenarios, each by name. What it links to travels only when it is ticked itself."
        padding="compact"
      >
        <label class="mb-2 inline-flex items-center gap-2 text-sm text-gray-600 dark:text-gray-300">
          <input
            type="checkbox"
            id="export-specs-all"
            checked={MapSet.size(@selection.specs_picked) == length(@selection.specs)}
            phx-click="pick_specs_all"
            class="alternera-check"
          /> Tick the specs to export.
        </label>
        <div class="divide-y divide-gray-200 dark:divide-gray-700">
          <label
            :for={spec <- @selection.specs}
            id={"export-spec-#{spec.id}"}
            class="flex flex-wrap items-center gap-2 py-2 text-sm cursor-pointer"
          >
            <input
              type="checkbox"
              id={"export-spec-#{spec.id}-pick"}
              checked={MapSet.member?(@selection.specs_picked, Selection.id(spec))}
              phx-click="pick_spec"
              phx-value-id={spec.id}
              class="alternera-check"
            />
            <span class="font-medium text-gray-900 dark:text-gray-100">{spec.name}</span>
            <span class="text-gray-500 dark:text-gray-400">
              {spec.scenarios} {if spec.scenarios == 1, do: "scenario", else: "scenarios"}
            </span>
          </label>
        </div>
        <.callout :if={@missing != []} id="export-missing-spec-links" kind={:warning} class="mt-3">
          <ul class="list-disc pl-5 space-y-1">
            <li :for={{spec, kind, name} <- @missing}>
              {spec} links to the {kind} {name}, which is not exported: the import leaves that link out unless the target has it.
            </li>
          </ul>
        </.callout>
      </.alternera_section>
    </div>
    """
  end

  # ---- Settings and the other groups -------------------------------------------

  attr :selection, :map, required: true

  defp settings_section(assigns) do
    ~H"""
    <div id="export-settings">
      <.alternera_section
        title="Tenant settings"
        description="A section left out is one the import leaves as it is on the target."
        padding="compact"
      >
        <label class="mb-2 inline-flex items-center gap-2 text-sm text-gray-600 dark:text-gray-300">
          <input
            type="checkbox"
            id="export-settings-all"
            checked={MapSet.size(@selection.sections_picked) == length(@selection.sections)}
            phx-click="pick_sections_all"
            class="alternera-check"
          /> Tick the sections to export.
        </label>
        <div class="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-3 gap-x-4">
          <label
            :for={section <- @selection.sections}
            id={"export-section-#{section}"}
            class="flex items-center gap-2 py-1.5 text-sm cursor-pointer text-gray-700 dark:text-gray-200"
          >
            <input
              type="checkbox"
              id={"export-section-#{section}-pick"}
              checked={MapSet.member?(@selection.sections_picked, section)}
              phx-click="pick_section"
              phx-value-section={section}
              class="alternera-check"
            />
            {RecordPick.section_title(section)}
          </label>
        </div>
      </.alternera_section>
    </div>
    """
  end

  attr :selection, :map, required: true

  defp groups_section(assigns) do
    ~H"""
    <div :if={@selection.groups != []} id="export-groups">
      <.alternera_section
        title="Everything else"
        description="What the tenant holds besides the above. A group left out is one the import leaves as it is on the target."
        padding="compact"
      >
        <label class="mb-2 inline-flex items-center gap-2 text-sm text-gray-600 dark:text-gray-300">
          <input
            type="checkbox"
            id="export-groups-all"
            checked={MapSet.size(@selection.groups_picked) == length(@selection.groups)}
            phx-click="pick_groups_all"
            class="alternera-check"
          /> Tick the groups to export.
        </label>
        <div class="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-3 gap-x-4">
          <label
            :for={group <- @selection.groups}
            id={"export-group-#{group.name}"}
            title={group.hint}
            class="flex items-center gap-2 py-1.5 text-sm cursor-pointer text-gray-700 dark:text-gray-200"
          >
            <input
              type="checkbox"
              id={"export-group-#{group.name}-pick"}
              checked={MapSet.member?(@selection.groups_picked, group.name)}
              phx-click="pick_group"
              phx-value-group={group.name}
              class="alternera-check"
            />
            {group.label}
          </label>
        </div>
      </.alternera_section>
    </div>
    """
  end
end
