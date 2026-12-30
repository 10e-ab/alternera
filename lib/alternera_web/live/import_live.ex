defmodule AlterneraWeb.ImportLive do
  use AlterneraWeb, :live_view

  require Logger

  alias Alternera.Accounts.EffectiveRole
  alias Alternera.ExportImport.Importer
  alias Alternera.ExportImport.Picks
  alias Alternera.Pipelines.VariableManifest
  alias AlterneraWeb.Components.VariableManifestForm
  alias AlterneraWeb.Components.VersionDiff
  alias AlterneraWeb.ImportLive.PipelinePick
  alias AlterneraWeb.ImportLive.RecordPick
  alias AlterneraWeb.LiveUserAuth
  alias AlterneraWeb.PipelineWriteAccess
  alias AlterneraWeb.ProxyMonitor.Shared.FormatHelpers
  alias AlterneraWeb.TestWriteAccess

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_required}

  @accepted_extensions ~w(.yaml .yml .zip)

  # The environments, variables, reverse sites and clients of an
  # Export all file (`Importer`'s `@resource_includes`): the preview's and
  # the results' key, the Include assign and option, the tick's value and
  # its label.
  @tenant_resource_groups [
    {:environments, :include_environments, "environments", "Environments"},
    # Not "Variables": the Variables step writes the ones the pipelines
    # need, whatever this tick says.
    {:tenant_variables, :include_variables, "variables", "Variables in the file"},
    {:usage_plans, :include_usage_plans, "usage_plans", "Usage plans"},
    {:trusted_issuers, :include_trusted_issuers, "trusted_issuers", "Trusted issuers"},
    {:reverse_sites, :include_reverse_sites, "reverse_sites", "Reverse sites"},
    {:clients, :include_clients, "clients", "Clients"},
    {:systems, :include_systems, "systems", "Systems"},
    {:dismissed_hosts, :include_dismissed_hosts, "dismissed_hosts", "Dismissed hosts"},
    {:people, :include_people, "people", "People"}
  ]
  @tenant_resource_values Enum.map(@tenant_resource_groups, &elem(&1, 2))

  # The request types of an Export all file, and what an Export all with
  # work adds (`Importer`'s `:include_request_types`, `:include_work`,
  # `:include_alerts`, `:include_alert_rules` and `:include_specs`): the Include assign and
  # option, the tick's value, its label, its hint and the groups of the
  # preview's `work_groups` it covers.
  @work_includes [
    {:include_request_types, "request_types", "Request types",
     "The request types, with every version", [:request_types]},
    {:include_work, "work", "Requests and tasks",
     "The requests with their conversations, documents and tasks",
     [
       :requests,
       :conversation_messages,
       :conversation_files,
       :work_tasks
     ]},
    {:include_alerts, "alerts", "Alerts and Solved before",
     "The alerts with their timelines, and the Solved before entries", [:alerts, :alert_entries]},
    {:include_alert_rules, "alert_rules", "Alert rules",
     "The watched rules' settings and your own rules; written only for a tenant admin",
     [:alert_rules]},
    {:include_specs, "specs", "Specs",
     "The specs with their scenarios, links and the tests that prove them; written only for a tenant admin or a developer",
     [:specs]}
  ]
  @work_include_values Enum.map(@work_includes, &elem(&1, 1))

  # Their groups in the preview's summary and the results, with the
  # tick's value for the DOM id and the label.
  @work_groups [
    {:request_types, "request_types", "Request types"},
    {:requests, "requests", "Requests"},
    {:work_tasks, "work_tasks", "Tasks"},
    {:conversation_messages, "conversation_messages", "Conversation messages"},
    {:conversation_files, "conversation_files", "Documents"},
    {:alerts, "alerts", "Alerts"},
    {:alert_entries, "alert_entries", "Solved before entries"},
    {:alert_rules, "alert_rules", "Alert rules"},
    {:specs, "specs", "Specs"}
  ]

  @impl true
  def mount(_params, _session, socket) do
    current_user = socket.assigns[:current_user]

    socket =
      socket
      |> assign(:page_title, "Import")
      |> assign(:current_scope, current_user)
      |> assign(:step, :upload)
      |> assign(:can_export, false)
      |> assign(:preview, nil)
      |> assign(:import_mode, "create_only")
      |> assign(:include_tests, true)
      |> assign(:can_import_tests, true)
      |> assign(:include_pipelines, true)
      |> assign(:can_import_pipelines, true)
      |> assign(:include_settings, true)
      |> assign(:include_recipes, true)
      |> assign(:include_schemas, true)
      |> assign(:include_api_definitions, true)
      |> assign(:include_resources, true)
      |> assign(:can_import_resources, true)
      |> assign(:include_environments, true)
      |> assign(:include_variables, true)
      |> assign(:include_usage_plans, true)
      |> assign(:include_trusted_issuers, true)
      |> assign(:include_reverse_sites, true)
      |> assign(:include_clients, true)
      |> assign(:include_systems, true)
      |> assign(:include_dismissed_hosts, true)
      |> assign(:include_people, true)
      |> assign(:include_request_types, true)
      |> assign(:include_work, true)
      |> assign(:include_alerts, true)
      |> assign(:include_alert_rules, true)
      |> assign(:include_specs, true)
      |> assign(:keep_access, false)
      |> assign(:pipeline_pick, nil)
      |> assign(:tests_left_out, MapSet.new())
      |> assign(:schemas_left_out, MapSet.new())
      |> assign(:api_definitions_left_out, MapSet.new())
      |> assign(:settings_left_out, MapSet.new())
      |> assign(:results, nil)
      |> assign(:error, nil)

    socket =
      if connected?(socket) do
        allow_upload(socket, :import_file,
          accept: :any,
          max_entries: 1,
          max_file_size: 50_000_000
        )
      else
        socket
      end

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _url, socket) do
    # Allow overriding tenant via URL param (from tenant show page)
    tenant_id = params["tenant_id"] || socket.assigns.current_user.current_tenant_id
    user = socket.assigns.current_user

    # Access is the tenant page's rule (its Import button links here): an
    # enabled membership, or a super admin with the super_admin_bypass gate.
    # The bypass admits any id, so the tenant must also exist and be enabled,
    # as the import API demands through `Plugs.AuthorizeTenant`; the bypass
    # alone let a super admin preview and apply into a nil, malformed,
    # deleted or disabled tenant.
    #
    # The first call after mount asks about the tenant `LiveUserAuth` has just
    # resolved from these same params, so it takes that answer and the
    # mount's memberships rather than asking again; see `mount_tenant/2`.
    {resolution, memberships} =
      case mount_tenant(socket, tenant_id) do
        {:ok, _tenant} = mounted ->
          {mounted, socket.assigns[:mount_memberships]}

        :none ->
          {LiveUserAuth.resolve_tenant_from_params(%{"tenant_id" => tenant_id}, user), nil}
      end

    case resolution do
      {:ok, tenant} ->
        {:noreply,
         socket
         |> assign(:import_tenant_id, tenant.id)
         |> assign(:import_tenant_name, tenant.name)
         |> assign(:can_export, Picks.may_export?(user, tenant.id, memberships))
         |> assign_pipeline_import_access(user, tenant.id, memberships)
         |> assign_test_import_access(user, tenant.id, memberships)
         |> assign_resource_import_access(user, tenant.id, memberships)}

      {:error, reason} ->
        {:noreply, refuse_tenant(socket, user, tenant_id, reason)}
    end
  end

  # Importing a pipeline is a pipeline write, which needs the tenant admin or
  # developer role. For anyone else the pipelines in a file are left out: the
  # Include row shows them unticked and disabled, and Apply never hands them
  # to the importer. A recipe's write needs the same role, and so does a
  # registry schema's and an API definition's, so their ticks follow the
  # pipelines'. The file's tests are gated the same way
  # (`assign_test_import_access/4`), and a resource package's records by
  # the tenant admin role (`assign_resource_import_access/4`); its settings
  # are governed by their own policies.
  defp assign_pipeline_import_access(socket, user, tenant_id, memberships) do
    can_import_pipelines =
      PipelineWriteAccess.granted?(PipelineWriteAccess.check(user, tenant_id, memberships))

    socket
    |> assign(:can_import_pipelines, can_import_pipelines)
    |> assign(:include_pipelines, can_import_pipelines and socket.assigns.include_pipelines)
    |> assign(:include_recipes, can_import_pipelines and socket.assigns.include_recipes)
    |> assign(:include_schemas, can_import_pipelines and socket.assigns.include_schemas)
    |> assign(
      :include_api_definitions,
      can_import_pipelines and socket.assigns.include_api_definitions
    )
  end

  # A resource package's record is the tenant admin's to write
  # (`ResourcePolicy`), a super admin's with the licensed bypass. For anyone
  # else the file's records are left out, as its pipelines are for a member
  # below developer.
  defp assign_resource_import_access(socket, user, tenant_id, memberships) do
    can_import_resources = resource_writer?(user, tenant_id, memberships)

    socket
    |> assign(:can_import_resources, can_import_resources)
    |> assign(:include_resources, can_import_resources and socket.assigns.include_resources)
  end

  # A failed read is logged by `EffectiveRole` and answers no.
  defp resource_writer?(user, tenant_id, memberships \\ nil) do
    match?(
      {:ok, role} when role in [:super_admin, :tenant_admin],
      EffectiveRole.fetch(user, tenant_id, memberships)
    )
  end

  defp refuse_resource_import(socket, event) do
    %{current_user: user, import_tenant_id: tenant_id} = socket.assigns

    Logger.warning(
      "ImportLive #{event} refused: user #{user.id} is no tenant admin of tenant " <>
        "#{tenant_id} and may not import resource records"
    )

    socket
    |> assign(:can_import_resources, false)
    |> assign(:include_resources, false)
    |> assign(:error, "You don't have permission to import resource records")
  end

  defp refuse_pipeline_import(socket, event, access) do
    %{current_user: user, import_tenant_id: tenant_id} = socket.assigns
    PipelineWriteAccess.log_refusal("ImportLive #{event}", user, tenant_id, access)

    socket
    |> assign(:can_import_pipelines, false)
    |> assign(:include_pipelines, false)
    |> assign(:include_recipes, false)
    |> assign(:include_schemas, false)
    |> assign(:include_api_definitions, false)
    |> assign(:error, PipelineWriteAccess.refusal_message(access, "import pipelines"))
  end

  # Importing a test is a test write, which needs the tenant admin or
  # developer role. For anyone else the tests in a file are left out, as its
  # pipelines are.
  defp assign_test_import_access(socket, user, tenant_id, memberships) do
    can_import_tests =
      TestWriteAccess.granted?(TestWriteAccess.check(user, tenant_id, memberships))

    socket
    |> assign(:can_import_tests, can_import_tests)
    |> assign(:include_tests, can_import_tests and socket.assigns.include_tests)
  end

  defp refuse_test_import(socket, event, access) do
    %{current_user: user, import_tenant_id: tenant_id} = socket.assigns
    TestWriteAccess.log_refusal("ImportLive #{event}", user, tenant_id, access)

    socket
    |> assign(:can_import_tests, false)
    |> assign(:include_tests, false)
    |> assign(:error, TestWriteAccess.refusal_message(access, "import tests"))
  end

  # `LiveUserAuth` admits a mount only into a tenant the user may use: an
  # enabled membership or the licensed bypass, an existing row, not disabled.
  # When that tenant is the one asked for, it is `resolve_tenant_from_params/2`'s
  # answer already. Only before the first resolution (no `:import_tenant_id`
  # yet): later calls ask again, as every tenant switch does.
  defp mount_tenant(socket, tenant_id) do
    case socket.assigns do
      %{import_tenant_id: _} ->
        :none

      %{current_tenant: %{id: id, disabled: false} = tenant} when id == tenant_id ->
        {:ok, tenant}

      _ ->
        :none
    end
  end

  defp refuse_tenant(socket, user, tenant_id, reason) do
    message =
      case {reason, tenant_id} do
        {:no_access, _} -> "You do not have access to this tenant"
        {:disabled, _} -> "This tenant is disabled"
        {:not_found, nil} -> "No tenant selected"
        {:not_found, _} -> "Tenant not found"
      end

    Logger.warning("User #{user.id} refused import to tenant #{inspect(tenant_id)}: #{message}")

    socket
    |> put_flash(:error, message)
    |> push_navigate(to: ~p"/tests")
  end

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
      current_uri="/import"
    >
      <div class="w-full">
        <div class="mb-6 flex flex-wrap items-start gap-3">
          <div class="flex-1">
            <h1 class="text-2xl font-bold text-gray-900 dark:text-white">
              Import <.help_link topic={:import_export} />
            </h1>
            <p :if={@import_tenant_name} class="mt-1 text-sm text-gray-600 dark:text-gray-300">
              Importing to
              <span class="font-medium text-gray-900 dark:text-white">{@import_tenant_name}</span>
            </p>
          </div>
          <.link
            :if={@can_export}
            id="import-export-link"
            data-palette-section="Actions"
            navigate={~p"/export"}
            class="alternera-btn alternera-btn-secondary alternera-btn-sm"
          >
            <.icon name="hero-arrow-down-tray" class="w-3.5 h-3.5 mr-1" /> Export
          </.link>
        </div>

        <%!-- Step indicator --%>
        <div class="flex items-center gap-2 mb-6 text-sm">
          <span class={step_class(@step, :upload)}>1. Upload</span>
          <span class="text-gray-500 dark:text-gray-400" aria-hidden="true">&rarr;</span>
          <span class={step_class(@step, :preview)}>2. Preview</span>
          <span class="text-gray-500 dark:text-gray-400" aria-hidden="true">&rarr;</span>
          <%= if variables_step?(assigns) do %>
            <span id="import-step-variables" class={step_class(@step, :variables)}>
              3. Variables
            </span>
            <span class="text-gray-500 dark:text-gray-400" aria-hidden="true">&rarr;</span>
            <span class={step_class(@step, :results)}>4. Results</span>
          <% else %>
            <span class={step_class(@step, :results)}>3. Results</span>
          <% end %>
        </div>

        <%!-- Error display --%>
        <%= if @error do %>
          <.callout kind={:error} class="mb-6">{@error}</.callout>
        <% end %>

        <%!-- Step 1: Upload --%>
        <%= if @step == :upload and assigns[:uploads] do %>
          <div class="alternera-card p-6">
            <h2 class="text-lg font-semibold text-gray-900 dark:text-white mb-4">
              Upload YAML or ZIP file
            </h2>
            <form id="import-upload-form" phx-submit="validate_import" phx-change="validate_upload">
              <div
                id="import-drop-zone"
                class="alternera-drop-zone"
                phx-drop-target={@uploads.import_file.ref}
                phx-hook="FileDragHint"
              >
                <.live_file_input upload={@uploads.import_file} class="hidden" />
                <div class="space-y-2">
                  <span class="hero-arrow-up-tray alternera-drop-zone-icon w-10 h-10 mx-auto" />
                  <p
                    id="import-drop-zone-drag"
                    class="alternera-drop-zone-drag text-sm font-medium text-indigo-600 dark:text-indigo-300"
                  >
                    Drop the file here to upload it
                  </p>
                  <p class="alternera-drop-zone-idle text-sm text-gray-600 dark:text-gray-300">
                    Drop a .yaml or .zip file here, or
                    <label
                      for={@uploads.import_file.ref}
                      class="text-indigo-600 hover:text-indigo-500 dark:text-indigo-400 dark:hover:text-indigo-300 cursor-pointer font-medium"
                    >
                      browse
                    </label>
                  </p>
                  <p class="text-xs text-gray-500 dark:text-gray-400">Max 50MB</p>
                </div>
              </div>

              <%!-- Selected file --%>
              <%= for entry <- @uploads.import_file.entries do %>
                <div class="mt-4 flex items-center justify-between bg-gray-50 dark:bg-gray-700 border border-gray-200 dark:border-gray-700 rounded-lg px-4 py-3">
                  <div class="flex items-center gap-2">
                    <span class="hero-document w-5 h-5 text-gray-400" />
                    <span class="text-sm text-gray-700 dark:text-gray-300">{entry.client_name}</span>
                    <span class="text-xs text-gray-400">
                      ({Float.round(entry.client_size / 1024, 1)} KB)
                    </span>
                  </div>
                  <button
                    aria-label="Cancel upload"
                    type="button"
                    phx-click="cancel_upload"
                    phx-value-ref={entry.ref}
                    class="text-red-500 hover:text-red-700"
                  >
                    <span class="hero-x-mark w-4 h-4" />
                  </button>
                </div>

                <%!-- Upload errors --%>
                <p
                  :for={err <- upload_errors(@uploads.import_file, entry)}
                  class="mt-2 text-sm text-red-600"
                >
                  {upload_error_to_string(err)}
                </p>
              <% end %>

              <div class="mt-6 flex justify-end">
                <button
                  type="submit"
                  disabled={@uploads.import_file.entries == []}
                  class={[
                    "alternera-btn",
                    @uploads.import_file.entries == [] &&
                      "bg-gray-100 text-gray-400 cursor-not-allowed dark:bg-gray-700",
                    @uploads.import_file.entries != [] &&
                      "alternera-btn-primary"
                  ]}
                >
                  Validate & Preview
                </button>
              </div>
            </form>
          </div>
        <% end %>

        <%!-- Step 2: Preview --%>
        <%= if @step == :preview && @preview do %>
          <div class="alternera-card p-6">
            <h2 class="text-lg font-semibold text-gray-900 dark:text-white mb-4">
              Import Preview
            </h2>

            <%!-- Summary --%>
            <% recipe_summary = Map.get(@preview.summary, :recipes, %{}) %>
            <% schema_summary = Map.get(@preview.summary, :schemas, %{}) %>
            <% definition_summary = Map.get(@preview.summary, :api_definitions, %{}) %>
            <%!-- The resource packages' records (format 18), one count per
                  resource, summed here while they are ticked. --%>
            <% resource_summary = Map.get(@preview.summary, :resources, %{}) %>
            <% resource_total =
              resource_totals(if(@include_resources, do: resource_summary, else: %{})) %>
            <%!-- Environments, variables, reverse sites and clients: a
                  group left out is not in the summary's counts. --%>
            <% tenant_total = tenant_resource_totals(@preview.summary) %>
            <%!-- Request types, requests and what travels with them,
                  likewise. --%>
            <% work_total = work_totals(@preview.summary) %>
            <% total_create =
              Map.get(@preview.summary.tests, :create, 0) +
                Map.get(@preview.summary.pipelines, :create, 0) +
                Map.get(recipe_summary, :create, 0) +
                Map.get(schema_summary, :create, 0) +
                Map.get(definition_summary, :create, 0) +
                resource_total.create +
                tenant_total.create + work_total.create %>
            <% total_update =
              Map.get(@preview.summary.tests, :update, 0) +
                Map.get(@preview.summary.pipelines, :update, 0) +
                Map.get(recipe_summary, :replace, 0) +
                Map.get(schema_summary, :update, 0) +
                Map.get(definition_summary, :update, 0) +
                resource_total.update +
                tenant_total.update + work_total.update %>
            <% total_unchanged =
              Map.get(@preview.summary.tests, :skip, 0) +
                Map.get(@preview.summary.pipelines, :skip, 0) +
                Map.get(recipe_summary, :skip, 0) +
                Map.get(schema_summary, :skip, 0) +
                Map.get(definition_summary, :skip, 0) +
                resource_total.skip +
                tenant_total.skip + work_total.skip %>
            <%!-- The settings the import changes, those left out not
                  counted; listed under the tiles. --%>
            <% total_settings = settings_count(@preview, @settings_left_out) %>
            <%!-- A release file has its own counts, against what is live,
                  in the comparison below: these compare with what is saved. --%>
            <div
              :if={!@preview[:release]}
              id="import-preview-tiles"
              class="grid grid-cols-4 gap-4 mb-6"
            >
              <div class="bg-gray-50 dark:bg-gray-700 border border-gray-200 dark:border-gray-700 rounded-lg p-4 text-center">
                <p class="text-2xl font-bold text-green-600 dark:text-green-400">
                  {total_create}
                </p>
                <p class="text-xs text-gray-500 dark:text-gray-300">New</p>
              </div>
              <div class="bg-gray-50 dark:bg-gray-700 border border-gray-200 dark:border-gray-700 rounded-lg p-4 text-center">
                <p class="text-2xl font-bold text-blue-600 dark:text-blue-400">
                  {total_update}
                </p>
                <p class="text-xs text-gray-500 dark:text-gray-300">Changed</p>
              </div>
              <div class="bg-gray-50 dark:bg-gray-700 border border-gray-200 dark:border-gray-700 rounded-lg p-4 text-center">
                <p class="text-2xl font-bold text-gray-600 dark:text-gray-300">
                  {total_unchanged}
                </p>
                <%!-- Create only never writes a test or pipeline the tenant
                     has, so there every match is skipped, changed or not. --%>
                <p
                  id="import-preview-unchanged-label"
                  class="text-xs text-gray-500 dark:text-gray-300"
                >
                  {if @import_mode == "create_only", do: "Skipped", else: "Unchanged"}
                </p>
              </div>
              <div class="bg-gray-50 dark:bg-gray-700 border border-gray-200 dark:border-gray-700 rounded-lg p-4 text-center">
                <p
                  id="import-preview-settings"
                  class="text-2xl font-bold text-purple-600 dark:text-purple-400"
                >
                  {total_settings}
                </p>
                <p class="text-xs text-gray-500 dark:text-gray-300">Settings</p>
              </div>
            </div>

            <%= if @preview.errors != [] do %>
              <.callout id="import-preview-errors" kind={:error} class="mb-6">
                <:title>This file cannot be imported</:title>
                <ul class="list-disc pl-5 space-y-1">
                  <li :for={error <- @preview.errors}>{error}</li>
                </ul>
              </.callout>
            <% end %>

            <%= if @preview.warnings != [] do %>
              <.callout id="import-preview-warnings" kind={:warning} class="mb-6">
                <ul class="list-disc pl-5 space-y-1">
                  <li :for={warning <- @preview.warnings}>{warning}</li>
                </ul>
              </.callout>
            <% end %>

            <%!-- The files the pipelines' steps pin (`ExportImport.StepFiles`):
                 a module new to the tenant is stored as Apply runs. --%>
            <div
              :if={(@preview[:files] || []) != []}
              id="import-preview-files"
              class="alternera-card p-4 mb-6"
            >
              <h3 class="text-sm font-semibold text-gray-900 dark:text-gray-100 mb-2">
                Uploaded modules
              </h3>
              <ul class="text-xs text-gray-700 dark:text-gray-300 space-y-1">
                <li
                  :for={file <- @preview.files}
                  id={"import-preview-file-" <> String.slice(file.digest, 0, 12)}
                >
                  <span class="font-medium">{file.name || "unnamed module"}</span>
                  <span class="text-gray-500 dark:text-gray-400">
                    · {FormatHelpers.format_bytes(file.size)} ·
                    <span class="font-mono">sha256:{String.slice(file.digest, 0, 8)}…</span>
                    · {if file.new?,
                      do: "new to this tenant, stored as the import runs",
                      else: "stored here already"}
                  </span>
                </li>
              </ul>
            </div>

            <%= if @preview.valid and total_create == 0 and total_update == 0 and
                     total_settings == 0 do %>
              <div id="import-preview-nothing-to-do" class="text-center py-6 mb-6">
                <span class="hero-check-circle w-10 h-10 mx-auto text-green-400 mb-2" />
                <p class="text-sm text-gray-600 dark:text-gray-300">
                  {if left_out_any?(assigns),
                    do: "Nothing left to import: everything the file would change is left out.",
                    else: nothing_to_do_text(@import_mode)}
                </p>
              </div>
            <% end %>

            <%!-- Include toggles --%>
            <% has_tests =
              Enum.any?(@preview.changes, &(&1.resource_type == "test")) or
                Map.get(@preview.summary.tests, :skip, 0) > 0 or
                Map.get(@preview.summary.tests, :create, 0) > 0 %>
            <% has_pipelines =
              Enum.any?(@preview.changes, &(&1.resource_type == "pipeline")) or
                Map.get(@preview.summary.pipelines, :skip, 0) > 0 or
                Map.get(@preview.summary.pipelines, :create, 0) > 0 %>
            <% has_settings =
              Map.get(@preview.summary[:settings] || %{}, :update, 0) > 0 or
                (@preview[:settings_changes] || []) != [] %>
            <% has_recipes = recipe_summary |> Map.values() |> Enum.sum() > 0 %>
            <%!-- By the file's entries, left out ones included: a group left
                 out whole, or its only entry unticked, keeps its box. --%>
            <% has_schemas =
              Enum.any?(@preview.changes, &(&1.resource_type == "schema")) or
                schema_summary |> Map.values() |> Enum.sum() > 0 %>
            <% has_definitions =
              Enum.any?(@preview.changes, &(&1.resource_type == "api_definition")) or
                definition_summary |> Map.values() |> Enum.sum() > 0 %>
            <% has_resources = resource_summary != %{} %>
            <% tenant_groups = @preview[:tenant_resource_groups] || [] %>
            <% tenant_includes = %{
              include_environments: @include_environments,
              include_variables: @include_variables,
              include_usage_plans: @include_usage_plans,
              include_trusted_issuers: @include_trusted_issuers,
              include_reverse_sites: @include_reverse_sites,
              include_clients: @include_clients,
              include_systems: @include_systems,
              include_dismissed_hosts: @include_dismissed_hosts,
              include_people: @include_people
            } %>
            <%!-- The request types and the requests' groups the file
                  carries, whatever is ticked. --%>
            <% file_work_groups = @preview[:work_groups] || [] %>
            <% work_ticks = %{
              include_request_types: @include_request_types,
              include_work: @include_work,
              include_alerts: @include_alerts,
              include_alert_rules: @include_alert_rules,
              include_specs: @include_specs
            } %>
            <%= if tenant_groups != [] or file_work_groups != [] or Enum.any?([
                     has_tests,
                     has_pipelines,
                     has_settings,
                     has_recipes,
                     has_schemas,
                     has_definitions,
                     has_resources
                   ]) do %>
              <div class="flex flex-wrap items-center gap-x-4 gap-y-2 mb-6 p-3 bg-gray-50 dark:bg-gray-700/50 rounded-lg">
                <span class="text-xs font-medium text-gray-600 dark:text-gray-300">Include:</span>
                <label
                  :if={has_tests}
                  class={[
                    "inline-flex items-center gap-1.5",
                    if(@can_import_tests, do: "cursor-pointer", else: "cursor-not-allowed opacity-60")
                  ]}
                  title={
                    if(@can_import_tests,
                      do: nil,
                      else: "Importing tests needs the developer role"
                    )
                  }
                >
                  <input
                    id="import-include-tests"
                    type="checkbox"
                    checked={@include_tests}
                    disabled={not @can_import_tests}
                    phx-click="toggle_include"
                    phx-value-group="tests"
                    class="alternera-check"
                  />
                  <span class="text-sm text-gray-700 dark:text-gray-300">Tests</span>
                  <span
                    :if={not @can_import_tests}
                    id="import-tests-read-only-note"
                    class="text-xs text-gray-600 dark:text-gray-300"
                  >
                    (needs the developer role)
                  </span>
                </label>
                <label
                  :if={has_pipelines}
                  class={[
                    "inline-flex items-center gap-1.5",
                    if(@can_import_pipelines,
                      do: "cursor-pointer",
                      else: "cursor-not-allowed opacity-60"
                    )
                  ]}
                  title={
                    if(@can_import_pipelines,
                      do: nil,
                      else: "Importing pipelines needs the developer role"
                    )
                  }
                >
                  <input
                    id="import-include-pipelines"
                    type="checkbox"
                    checked={@include_pipelines}
                    disabled={not @can_import_pipelines}
                    phx-click="toggle_include"
                    phx-value-group="pipelines"
                    class="alternera-check"
                  />
                  <span class="text-sm text-gray-700 dark:text-gray-300">Pipelines</span>
                  <span
                    :if={not @can_import_pipelines}
                    id="import-pipelines-read-only-note"
                    class="text-xs text-gray-600 dark:text-gray-300"
                  >
                    (needs the developer role)
                  </span>
                </label>
                <label :if={has_settings} class="inline-flex items-center gap-1.5 cursor-pointer">
                  <input
                    type="checkbox"
                    checked={@include_settings}
                    phx-click="toggle_include"
                    phx-value-group="settings"
                    class="alternera-check"
                  />
                  <span class="text-sm text-gray-700 dark:text-gray-300">Settings</span>
                </label>
                <%!-- A recipe's write needs the developer role, as a
                     pipeline's does. --%>
                <label
                  :if={has_recipes}
                  class={[
                    "inline-flex items-center gap-1.5",
                    if(@can_import_pipelines,
                      do: "cursor-pointer",
                      else: "cursor-not-allowed opacity-60"
                    )
                  ]}
                  title={
                    if(@can_import_pipelines,
                      do: nil,
                      else: "Importing recipes needs the developer role"
                    )
                  }
                >
                  <input
                    id="import-include-recipes"
                    type="checkbox"
                    checked={@include_recipes}
                    disabled={not @can_import_pipelines}
                    phx-click="toggle_include"
                    phx-value-group="recipes"
                    class="alternera-check"
                  />
                  <span class="text-sm text-gray-700 dark:text-gray-300">Recipes</span>
                  <span
                    :if={not @can_import_pipelines}
                    id="import-recipes-read-only-note"
                    class="text-xs text-gray-600 dark:text-gray-300"
                  >
                    (needs the developer role)
                  </span>
                </label>
                <%!-- A schema's write needs the developer role too. The
                     schemas are written before the pipelines that refer to
                     them. --%>
                <label
                  :if={has_schemas}
                  class={[
                    "inline-flex items-center gap-1.5",
                    if(@can_import_pipelines,
                      do: "cursor-pointer",
                      else: "cursor-not-allowed opacity-60"
                    )
                  ]}
                  title={
                    if(@can_import_pipelines,
                      do: nil,
                      else: "Importing schemas needs the developer role"
                    )
                  }
                >
                  <input
                    id="import-include-schemas"
                    type="checkbox"
                    checked={@include_schemas}
                    disabled={not @can_import_pipelines}
                    phx-click="toggle_include"
                    phx-value-group="schemas"
                    class="alternera-check"
                  />
                  <span class="text-sm text-gray-700 dark:text-gray-300">Schemas</span>
                  <span
                    :if={not @can_import_pipelines}
                    id="import-schemas-read-only-note"
                    class="text-xs text-gray-600 dark:text-gray-300"
                  >
                    (needs the developer role)
                  </span>
                </label>
                <%!-- Written after the schemas their documents refer to. --%>
                <label
                  :if={has_definitions}
                  class={[
                    "inline-flex items-center gap-1.5",
                    if(@can_import_pipelines,
                      do: "cursor-pointer",
                      else: "cursor-not-allowed opacity-60"
                    )
                  ]}
                  title={
                    if(@can_import_pipelines,
                      do: nil,
                      else: "Importing API definitions needs the developer role"
                    )
                  }
                >
                  <input
                    id="import-include-api-definitions"
                    type="checkbox"
                    checked={@include_api_definitions}
                    disabled={not @can_import_pipelines}
                    phx-click="toggle_include"
                    phx-value-group="api_definitions"
                    class="alternera-check"
                  />
                  <span class="text-sm text-gray-700 dark:text-gray-300">API definitions</span>
                </label>
                <%!-- The resource packages' records: a record's write needs
                     the tenant admin role. --%>
                <label
                  :if={has_resources}
                  class={[
                    "inline-flex items-center gap-1.5",
                    if(@can_import_resources,
                      do: "cursor-pointer",
                      else: "cursor-not-allowed opacity-60"
                    )
                  ]}
                  title={
                    if(@can_import_resources,
                      do: nil,
                      else: "Importing resource records needs the tenant admin role"
                    )
                  }
                >
                  <input
                    id="import-include-resources"
                    type="checkbox"
                    checked={@include_resources}
                    disabled={not @can_import_resources}
                    phx-click="toggle_include"
                    phx-value-group="resources"
                    class="alternera-check"
                  />
                  <span class="text-sm text-gray-700 dark:text-gray-300">Resources</span>
                  <span
                    :if={not @can_import_resources}
                    id="import-resources-read-only-note"
                    class="text-xs text-gray-600 dark:text-gray-300"
                  >
                    (needs the tenant admin role)
                  </span>
                </label>
                <%!-- Each written with the user's own rights: a write they
                      may not make shows as failed on the Results step. --%>
                <label
                  :for={{group, key, value, label} <- tenant_resource_groups()}
                  :if={group in tenant_groups}
                  class="inline-flex items-center gap-1.5 cursor-pointer"
                >
                  <input
                    id={"import-include-#{value}"}
                    type="checkbox"
                    checked={Map.fetch!(tenant_includes, key)}
                    phx-click="toggle_include"
                    phx-value-group={value}
                    class="alternera-check"
                  />
                  <span class="text-sm text-gray-700 dark:text-gray-300">{label}</span>
                </label>
                <%!-- Written as the system actor, for anyone who may import
                      here: no role is asked for, as for the groups above. --%>
                <label
                  :for={{key, value, label, hint, groups} <- work_includes()}
                  :if={Enum.any?(groups, &(&1 in file_work_groups))}
                  class="inline-flex items-center gap-1.5 cursor-pointer"
                  title={hint}
                >
                  <input
                    id={"import-include-#{value}"}
                    type="checkbox"
                    checked={Map.fetch!(work_ticks, key)}
                    phx-click="toggle_include"
                    phx-value-group={value}
                    class="alternera-check"
                  />
                  <span class="text-sm text-gray-700 dark:text-gray-300">{label}</span>
                </label>
              </div>
            <% end %>

            <PipelinePick.section
              :if={@pipeline_pick && @include_pipelines}
              state={@pipeline_pick}
            />

            <% definition_changes =
              Enum.filter(@preview.changes, &(&1.resource_type == "api_definition")) %>
            <RecordPick.api_definitions
              :if={@include_api_definitions and definition_changes != []}
              changes={definition_changes}
            />

            <% schema_changes = Enum.filter(@preview.changes, &(&1.resource_type == "schema")) %>
            <RecordPick.schemas
              :if={@include_schemas and schema_changes != []}
              changes={schema_changes}
            />

            <% test_changes = Enum.filter(@preview.changes, &(&1.resource_type == "test")) %>
            <RecordPick.tests :if={@include_tests and test_changes != []} changes={test_changes} />

            <RecordPick.settings
              :if={@include_settings and is_list(@preview[:settings_changes])}
              sections={@preview.settings_changes}
              left_out={@settings_left_out}
            />

            <%!-- The resource packages' records, a row per resource file:
                  what importing it does, or why this build skips it. --%>
            <% resource_refusals =
              for %{resource_type: "resource_records", action: :refused} = change <-
                    @preview.changes,
                  into: %{},
                  do: {change.name, change[:errors] || []} %>
            <div
              :if={@include_resources and has_resources}
              id="import-resources"
              class="mb-6"
            >
              <h3 class="text-sm font-semibold text-gray-700 dark:text-gray-300 mb-2">
                Resources
              </h3>
              <table class="alternera-table alternera-table-compact text-xs">
                <thead>
                  <tr>
                    <th>Resource</th>
                    <th class="text-right">New</th>
                    <th class="text-right">Changed</th>
                    <th class="text-right">
                      {if @import_mode == "create_only", do: "Skipped", else: "Unchanged"}
                    </th>
                  </tr>
                </thead>
                <tbody>
                  <tr
                    :for={{name, counts} <- Enum.sort_by(resource_summary, &elem(&1, 0))}
                    id={"import-resource-" <> RecordPick.dom_id(name)}
                  >
                    <td>
                      <span class="font-mono">{name}</span>
                      <span
                        :if={Map.has_key?(resource_refusals, name)}
                        class="alternera-pill alternera-pill-orange ml-1"
                      >
                        refused
                      </span>
                      <ul
                        :if={Map.get(resource_refusals, name, []) != []}
                        class="mt-1 space-y-0.5 text-orange-700 dark:text-orange-300"
                      >
                        <li :for={reason <- resource_refusals[name]}>{reason}</li>
                      </ul>
                    </td>
                    <td class="text-right" data-count="create">{Map.get(counts, :create, 0)}</td>
                    <td class="text-right" data-count="update">{Map.get(counts, :update, 0)}</td>
                    <td class="text-right" data-count="skip">{Map.get(counts, :skip, 0)}</td>
                  </tr>
                </tbody>
              </table>
            </div>

            <%!-- The request types, the requests and what travels with
                  them, a row per group that is ticked: a count each, their
                  entries under Changes. --%>
            <% work_rows =
              for {group, value, label} <- work_groups(),
                  counts = @preview.summary[group],
                  group in file_work_groups and work_ticked?(group, work_ticks),
                  do: {value, label, counts} %>
            <div :if={work_rows != []} id="import-work" class="mb-6">
              <h3 class="text-sm font-semibold text-gray-700 dark:text-gray-300 mb-2">
                Requests, tasks, alerts and specs
              </h3>
              <table class="alternera-table alternera-table-compact text-xs">
                <thead>
                  <tr>
                    <th>Group</th>
                    <th class="text-right">New</th>
                    <th class="text-right">Changed</th>
                    <th class="text-right">
                      {if @import_mode == "create_only", do: "Skipped", else: "Unchanged"}
                    </th>
                  </tr>
                </thead>
                <tbody>
                  <tr :for={{value, label, counts} <- work_rows} id={"import-work-#{value}"}>
                    <td>{label}</td>
                    <td class="text-right" data-count="create">{Map.get(counts, :create, 0)}</td>
                    <td class="text-right" data-count="update">{Map.get(counts, :update, 0)}</td>
                    <td class="text-right" data-count="skip">{Map.get(counts, :skip, 0)}</td>
                  </tr>
                </tbody>
              </table>
            </div>

            <% recipe_changes = Enum.filter(@preview.changes, &(&1.resource_type == "recipe")) %>
            <RecordPick.recipes
              :if={@include_recipes and recipe_changes != []}
              changes={recipe_changes}
            />

            <%!-- The pipelines' changes as a flat list, only where their
                  comparison above could not be read; the other groups have
                  theirs above. --%>
            <% visible_changes =
              Enum.filter(@preview.changes, fn change ->
                case change.resource_type do
                  "test" -> false
                  "recipe" -> false
                  "schema" -> false
                  "api_definition" -> false
                  "resource_records" -> false
                  "pipeline" -> @include_pipelines and is_nil(@pipeline_pick)
                  _ -> true
                end
              end) %>
            <%= if visible_changes != [] do %>
              <div class="space-y-3 mb-6">
                <h3 class="text-sm font-semibold text-gray-700 dark:text-gray-300">Changes</h3>
                <div
                  :for={change <- visible_changes}
                  class="border border-gray-200 dark:border-gray-700 rounded-lg p-3"
                >
                  <div class="flex items-center gap-2 mb-2">
                    <span class={[
                      "inline-flex items-center px-1.5 py-0.5 text-[10px] font-semibold rounded",
                      change.action == :create &&
                        "alternera-pill-green",
                      change.action == :update &&
                        "alternera-pill-blue",
                      change.action == :refused &&
                        "alternera-pill-orange"
                    ]}>
                      {change.action}
                    </span>
                    <span class="text-xs text-gray-500 dark:text-gray-300">
                      {String.replace(change.resource_type, "_", " ")}
                    </span>
                    <span class="text-sm font-medium text-gray-900 dark:text-white">
                      {change.name}
                    </span>
                  </div>
                  <%= if change.diff && map_size(change.diff) > 0 do %>
                    <VersionDiff.version_changes changes={change.diff} />
                  <% end %>
                </div>
              </div>
            <% end %>

            <%!-- Import mode selector. A phx-change select must sit in a form:
                  outside one, LiveView's client refuses the event and the
                  server never hears the change. --%>
            <.callout
              :if={@preview[:release]}
              id="import-release-notice"
              kind={:info}
              class="mb-6"
            >
              <:title>
                {release_heading(@preview.release)}
              </:title>
              Importing writes its pipelines, and the schemas and API definitions they refer to, as they are in the file and adds a ready release. Nothing goes live until you activate it.
              <div
                :if={(@preview[:release_api_versions] || []) != []}
                id="import-release-api-versions"
                class="mt-3"
              >
                <div class="text-sm font-medium">API versions it uses</div>
                <ul class="mt-1 space-y-0.5 text-sm">
                  <li
                    :for={row <- @preview.release_api_versions}
                    id={"import-release-api-version-#{row.api_definition}"}
                    class="flex items-center gap-2"
                  >
                    <span>{row.api_definition}</span>
                    <span class="font-mono">{row.version}</span>
                    <.alternera_badge :if={!row.available} color="orange">
                      Not here, left out
                    </.alternera_badge>
                  </li>
                </ul>
              </div>
              <label
                id="import-keep-access"
                class="mt-3 flex items-start gap-2 cursor-pointer"
              >
                <input
                  id="import-keep-access-check"
                  type="checkbox"
                  checked={@keep_access}
                  phx-click="toggle_keep_access"
                  class="alternera-check mt-0.5"
                />
                <span class="text-sm">
                  <span class="font-medium">Keep this environment's access</span>
                  <span class="block text-xs text-gray-600 dark:text-gray-300">
                    A pipeline that is here keeps its own access settings (groups, clients, scopes); a new one takes the file's.
                  </span>
                </span>
              </label>
            </.callout>

            <form
              :if={!@preview[:release]}
              id="import-mode-form"
              phx-change="set_import_mode"
              class="mb-6"
            >
              <.alternera_filter_select
                label="Import Mode"
                name="mode"
                value={@import_mode}
                options={[
                  {"Create only (skip existing)", "create_only"},
                  {"Update existing", "update_existing"},
                  {"Overwrite all", "overwrite_all"}
                ]}
              />
              <p id="import-mode-help" class="mt-2 text-xs text-gray-500 dark:text-gray-400">
                {import_mode_help(@import_mode)}
              </p>
            </form>

            <%!-- Actions --%>
            <div class="flex justify-between">
              <button
                type="button"
                phx-click="back_to_upload"
                class="text-sm text-gray-600 hover:text-gray-800 dark:text-gray-300 dark:hover:text-gray-200"
              >
                &larr; Back
              </button>
              <button
                type="button"
                id="import-apply"
                phx-click="apply_import"
                disabled={!@preview.valid or PipelinePick.nothing_kept?(@pipeline_pick)}
                title={
                  cond do
                    not @preview.valid -> "Fix the errors above first"
                    PipelinePick.nothing_kept?(@pipeline_pick) -> "Every pipeline is left out"
                    true -> nil
                  end
                }
                class="alternera-btn alternera-btn-primary"
              >
                {if variables_step?(assigns), do: "Next: Variables", else: "Apply Import"}
              </button>
            </div>
          </div>
        <% end %>

        <%!-- Step 3 of 4: the tenant variables the pipelines need, as
              forms; skipping imports without them. --%>
        <%= if @step == :variables && @preview do %>
          <div id="import-variables" class="alternera-card p-6">
            <h2 class="text-lg font-semibold text-gray-900 dark:text-white mb-1">
              Variables
            </h2>
            <p class="mb-4 text-sm text-gray-600 dark:text-gray-300">
              {variables_intro(@preview)}
            </p>
            <VariableManifestForm.variables_form
              id="import-variables-form"
              items={@preview.variables}
              unseen={@preview[:unseen_variables] || []}
              submit="import_with_variables"
            >
              <:actions>
                <button
                  type="button"
                  id="import-variables-back"
                  phx-click="back_to_preview"
                  class="alternera-btn alternera-btn-outline mr-auto"
                >
                  &larr; Back
                </button>
                <button
                  type="button"
                  id="import-variables-skip"
                  phx-click="skip_variables"
                  class="alternera-btn alternera-btn-secondary"
                >
                  Skip and import
                </button>
                <button
                  type="submit"
                  id="import-variables-save"
                  class="alternera-btn alternera-btn-primary"
                >
                  Save variables and import
                </button>
              </:actions>
            </VariableManifestForm.variables_form>
          </div>
        <% end %>

        <%!-- Step 3: Results --%>
        <%= if @step == :results && @results do %>
          <div
            id="import-results"
            class="alternera-card p-6"
          >
            <h2 class="text-lg font-semibold text-gray-900 dark:text-white mb-4">
              Import Complete
            </h2>

            <div class="grid grid-cols-2 gap-4">
              <div class="bg-white dark:bg-gray-900/60 border border-gray-200 dark:border-gray-700 border-l-4 border-l-emerald-500 rounded-lg p-4">
                <h3 class="text-sm font-semibold text-emerald-700 dark:text-emerald-400 mb-2">
                  Tests
                </h3>
                <div class="text-xs text-gray-700 dark:text-gray-300 space-y-1">
                  <p>Created: {Map.get(@results.tests, :created, 0)}</p>
                  <p>Updated: {Map.get(@results.tests, :updated, 0)}</p>
                  <p id="import-results-tests-unchanged">
                    Unchanged: {Map.get(@results.tests, :unchanged, 0)}
                  </p>
                  <p>Skipped: {Map.get(@results.tests, :skipped, 0)}</p>
                  <p>Failed: {Map.get(@results.tests, :failed, 0)}</p>
                </div>
                <ul
                  :if={Map.get(@results.tests, :errors, []) != []}
                  id="import-results-tests-errors"
                  class="mt-2 list-disc pl-5 text-xs text-red-700 dark:text-red-300 space-y-1"
                >
                  <li :for={error <- Map.get(@results.tests, :errors, [])}>{error}</li>
                </ul>
              </div>
              <div class="bg-white dark:bg-gray-900/60 border border-gray-200 dark:border-gray-700 border-l-4 border-l-emerald-500 rounded-lg p-4">
                <h3 class="text-sm font-semibold text-emerald-700 dark:text-emerald-400 mb-2">
                  Pipelines
                </h3>
                <div class="text-xs text-gray-700 dark:text-gray-300 space-y-1">
                  <p>Created: {Map.get(@results.pipelines, :created, 0)}</p>
                  <p>Updated: {Map.get(@results.pipelines, :updated, 0)}</p>
                  <p id="import-results-pipelines-unchanged">
                    Unchanged: {Map.get(@results.pipelines, :unchanged, 0)}
                  </p>
                  <p>Skipped: {Map.get(@results.pipelines, :skipped, 0)}</p>
                  <p>Failed: {Map.get(@results.pipelines, :failed, 0)}</p>
                </div>
                <ul
                  :if={Map.get(@results.pipelines, :errors, []) != []}
                  id="import-results-pipelines-errors"
                  class="mt-2 list-disc pl-5 text-xs text-red-700 dark:text-red-300 space-y-1"
                >
                  <li :for={error <- Map.get(@results.pipelines, :errors, [])}>{error}</li>
                </ul>
                <ul
                  :if={Map.get(@results.pipelines, :landed_disabled, []) != []}
                  id="import-results-pipelines-landed-disabled"
                  class="mt-2 list-disc pl-5 text-xs text-amber-700 dark:text-amber-300 space-y-1"
                >
                  <li :for={landing <- Map.get(@results.pipelines, :landed_disabled, [])}>
                    {landing}
                  </li>
                </ul>
              </div>
              <div class="bg-white dark:bg-gray-900/60 border border-gray-200 dark:border-gray-700 border-l-4 border-l-emerald-500 rounded-lg p-4">
                <h3 class="text-sm font-semibold text-emerald-700 dark:text-emerald-400 mb-2">
                  Settings
                </h3>
                <div class="text-xs text-gray-700 dark:text-gray-300 space-y-1">
                  <p id="import-results-settings">
                    Updated: {Map.get(@results[:settings] || %{}, :updated, 0)}
                  </p>
                  <p id="import-results-settings-unchanged">
                    Unchanged: {Map.get(@results[:settings] || %{}, :unchanged, 0)}
                  </p>
                  <p>Failed: {Map.get(@results[:settings] || %{}, :failed, 0)}</p>
                </div>
                <ul
                  :if={Map.get(@results[:settings] || %{}, :errors, []) != []}
                  id="import-results-settings-errors"
                  class="mt-2 list-disc pl-5 text-xs text-red-700 dark:text-red-300 space-y-1"
                >
                  <li :for={error <- @results.settings.errors}>{error}</li>
                </ul>
              </div>
              <% recipe_results = @results[:recipes] || %{} %>
              <div
                id="import-results-recipes"
                class="bg-white dark:bg-gray-900/60 border border-gray-200 dark:border-gray-700 border-l-4 border-l-emerald-500 rounded-lg p-4"
              >
                <h3 class="text-sm font-semibold text-emerald-700 dark:text-emerald-400 mb-2">
                  Recipes
                </h3>
                <div class="text-xs text-gray-700 dark:text-gray-300 space-y-1">
                  <p>Created: {Map.get(recipe_results, :created, 0)}</p>
                  <p>Replaced: {Map.get(recipe_results, :updated, 0)}</p>
                  <p>Unchanged: {Map.get(recipe_results, :unchanged, 0)}</p>
                  <p>Skipped: {Map.get(recipe_results, :skipped, 0)}</p>
                  <p>Failed: {Map.get(recipe_results, :failed, 0)}</p>
                </div>
                <ul
                  :if={Map.get(recipe_results, :errors, []) != []}
                  id="import-results-recipes-errors"
                  class="mt-2 list-disc pl-5 text-xs text-red-700 dark:text-red-300 space-y-1"
                >
                  <li :for={error <- Map.get(recipe_results, :errors, [])}>{error}</li>
                </ul>
                <%!-- A recipe whose test fails here lands stale: kept, out
                     of the search until its test passes again. --%>
                <ul
                  :if={Map.get(recipe_results, :landed_stale, []) != []}
                  id="import-results-recipes-stale"
                  class="mt-2 list-disc pl-5 text-xs text-amber-700 dark:text-amber-300 space-y-1"
                >
                  <li :for={stale <- Map.get(recipe_results, :landed_stale, [])}>
                    Stale: {stale}
                  </li>
                </ul>
              </div>
              <% file_results = @results[:files] || %{} %>
              <div
                :if={Enum.any?([:stored, :failed], fn key -> Map.get(file_results, key, 0) > 0 end)}
                id="import-results-files"
                class="bg-white dark:bg-gray-900/60 border border-gray-200 dark:border-gray-700 border-l-4 border-l-sky-500 rounded-lg p-4"
              >
                <h3 class="text-sm font-semibold text-sky-700 dark:text-sky-400 mb-2">
                  Uploaded modules
                </h3>
                <div class="text-xs text-gray-700 dark:text-gray-300 space-y-1">
                  <p>Stored: {Map.get(file_results, :stored, 0)}</p>
                  <p>Stored here already: {Map.get(file_results, :unchanged, 0)}</p>
                  <p>Failed: {Map.get(file_results, :failed, 0)}</p>
                </div>
                <ul
                  :if={Map.get(file_results, :errors, []) != []}
                  id="import-results-files-errors"
                  class="mt-2 list-disc pl-5 text-xs text-red-700 dark:text-red-300 space-y-1"
                >
                  <li :for={error <- Map.get(file_results, :errors, [])}>{error}</li>
                </ul>
              </div>
              <% schema_results = @results[:schemas] || %{} %>
              <div
                :if={
                  Enum.any?([:created, :updated, :unchanged, :skipped, :failed], fn key ->
                    Map.get(schema_results, key, 0) > 0
                  end)
                }
                id="import-results-schemas"
                class="bg-white dark:bg-gray-900/60 border border-gray-200 dark:border-gray-700 border-l-4 border-l-emerald-500 rounded-lg p-4"
              >
                <h3 class="text-sm font-semibold text-emerald-700 dark:text-emerald-400 mb-2">
                  Schemas
                </h3>
                <div class="text-xs text-gray-700 dark:text-gray-300 space-y-1">
                  <p>Created: {Map.get(schema_results, :created, 0)}</p>
                  <p>Updated: {Map.get(schema_results, :updated, 0)}</p>
                  <p>Unchanged: {Map.get(schema_results, :unchanged, 0)}</p>
                  <p>Skipped: {Map.get(schema_results, :skipped, 0)}</p>
                  <p>Failed: {Map.get(schema_results, :failed, 0)}</p>
                </div>
                <ul
                  :if={Map.get(schema_results, :errors, []) != []}
                  id="import-results-schemas-errors"
                  class="mt-2 list-disc pl-5 text-xs text-red-700 dark:text-red-300 space-y-1"
                >
                  <li :for={error <- Map.get(schema_results, :errors, [])}>{error}</li>
                </ul>
              </div>
              <% definition_results = @results[:api_definitions] || %{} %>
              <div
                :if={
                  Enum.any?([:created, :updated, :unchanged, :skipped, :failed], fn key ->
                    Map.get(definition_results, key, 0) > 0
                  end)
                }
                id="import-results-api-definitions"
                class="bg-white dark:bg-gray-900/60 border border-gray-200 dark:border-gray-700 border-l-4 border-l-emerald-500 rounded-lg p-4"
              >
                <h3 class="text-sm font-semibold text-emerald-700 dark:text-emerald-400 mb-2">
                  API definitions
                </h3>
                <div class="text-xs text-gray-700 dark:text-gray-300 space-y-1">
                  <p>Created: {Map.get(definition_results, :created, 0)}</p>
                  <p>Updated: {Map.get(definition_results, :updated, 0)}</p>
                  <p>Unchanged: {Map.get(definition_results, :unchanged, 0)}</p>
                  <p>Skipped: {Map.get(definition_results, :skipped, 0)}</p>
                  <p>Failed: {Map.get(definition_results, :failed, 0)}</p>
                </div>
                <ul
                  :if={Map.get(definition_results, :errors, []) != []}
                  id="import-results-api-definitions-errors"
                  class="mt-2 list-disc pl-5 text-xs text-red-700 dark:text-red-300 space-y-1"
                >
                  <li :for={error <- Map.get(definition_results, :errors, [])}>{error}</li>
                </ul>
              </div>
              <%!-- Environments, variables, reverse sites and clients, then
                    request types, requests and what travels with them: a
                    card per group the import touched. --%>
              <div
                :for={{group, value, label} <- result_groups()}
                :if={touched?(@results[group] || %{})}
                id={"import-results-#{value}"}
                data-failed={@results[group].failed > 0}
                class={[
                  "bg-white dark:bg-gray-900/60 border border-gray-200 dark:border-gray-700 border-l-4 rounded-lg p-4",
                  if(@results[group].failed > 0,
                    do: "border-l-orange-500",
                    else: "border-l-emerald-500"
                  )
                ]}
              >
                <% counts = @results[group] %>
                <%!-- Orange, not red, for a failure: readable with red-green
                      colour blindness, as the Observatory's outcomes are. --%>
                <h3 class={[
                  "text-sm font-semibold mb-2",
                  if(counts.failed > 0,
                    do: "text-orange-700 dark:text-orange-400",
                    else: "text-emerald-700 dark:text-emerald-400"
                  )
                ]}>
                  {label}
                </h3>
                <div class="text-xs text-gray-700 dark:text-gray-300 space-y-1">
                  <p>Created: {counts.created}</p>
                  <p>Updated: {counts.updated}</p>
                  <p>Unchanged: {counts.unchanged}</p>
                  <p>Skipped: {counts.skipped}</p>
                  <p>Failed: {counts.failed}</p>
                </div>
                <ul
                  :if={counts.errors != []}
                  id={"import-results-#{value}-errors"}
                  class="mt-2 list-disc pl-5 text-xs text-red-700 dark:text-red-300 space-y-1"
                >
                  <li :for={error <- counts.errors}>{error}</li>
                </ul>
                <%!-- What came in without something it named: an entry's
                      system, an alert's holder, a rule's people. --%>
                <ul
                  :if={Map.get(counts, :warnings, []) != []}
                  id={"import-results-#{value}-warnings"}
                  class="mt-2 list-disc pl-5 text-xs text-amber-700 dark:text-amber-300 space-y-1"
                >
                  <li :for={warning <- Map.get(counts, :warnings, [])}>{warning}</li>
                </ul>
              </div>
              <%!-- The resource packages' records, a card per resource. --%>
              <div
                :for={{name, counts} <- Enum.sort_by(@results[:resources] || %{}, &elem(&1, 0))}
                id={"import-results-resource-" <> RecordPick.dom_id(name)}
                class="bg-white dark:bg-gray-900/60 border border-gray-200 dark:border-gray-700 border-l-4 border-l-emerald-500 rounded-lg p-4"
              >
                <h3 class="text-sm font-semibold text-emerald-700 dark:text-emerald-400 mb-2">
                  Resource <span class="font-mono">{name}</span>
                </h3>
                <div class="text-xs text-gray-700 dark:text-gray-300 space-y-1">
                  <p>Created: {Map.get(counts, :created, 0)}</p>
                  <p>Updated: {Map.get(counts, :updated, 0)}</p>
                  <p>Unchanged: {Map.get(counts, :unchanged, 0)}</p>
                  <p>Skipped: {Map.get(counts, :skipped, 0)}</p>
                  <p>Failed: {Map.get(counts, :failed, 0)}</p>
                </div>
                <ul
                  :if={Map.get(counts, :errors, []) != []}
                  class="mt-2 list-disc pl-5 text-xs text-red-700 dark:text-red-300 space-y-1"
                >
                  <li :for={error <- Map.get(counts, :errors, [])}>{error}</li>
                </ul>
              </div>
              <%!-- Only a file whose pipelines carry triggers writes any. --%>
              <div
                :if={trigger_results = @results[:triggers]}
                id="import-results-triggers"
                class="bg-white dark:bg-gray-900/60 border border-gray-200 dark:border-gray-700 border-l-4 border-l-sky-500 rounded-lg p-4"
              >
                <h3 class="text-sm font-semibold text-sky-700 dark:text-sky-400 mb-2">
                  Triggers
                </h3>
                <div class="text-xs text-gray-700 dark:text-gray-300 space-y-1">
                  <p>Created (switched off): {trigger_results.created}</p>
                  <p>Updated: {trigger_results.updated}</p>
                  <p>Unchanged: {trigger_results.unchanged}</p>
                  <p :if={Map.get(trigger_results, :removed, 0) > 0}>
                    Removed: {trigger_results.removed}
                  </p>
                  <p>Failed: {trigger_results.failed}</p>
                </div>
                <ul
                  :if={trigger_results.errors != []}
                  id="import-results-triggers-errors"
                  class="mt-2 list-disc pl-5 text-xs text-red-700 dark:text-red-300 space-y-1"
                >
                  <li :for={error <- trigger_results.errors}>{error}</li>
                </ul>
              </div>
            </div>

            <% written = @results[:variables] || %{created: [], updated: [], failed: []} %>
            <div
              :if={written.created != [] or written.updated != [] or written.failed != []}
              id="import-results-variables"
              class="mt-4 text-sm text-gray-700 dark:text-gray-300 space-y-1"
            >
              <p :if={written.created != []}>
                Variables created: {Enum.join(written.created, ", ")}
              </p>
              <p :if={written.updated != []}>
                Variables updated: {Enum.join(written.updated, ", ")}
              </p>
              <ul
                :if={written.failed != []}
                id="import-results-variables-failed"
                class="list-disc pl-5 text-xs text-red-700 dark:text-red-300"
              >
                <li :for={failure <- written.failed}>
                  {failure.name} was not saved: {failure.message}
                </li>
              </ul>
            </div>
            <.callout
              :if={(@results[:variables_left] || []) != []}
              id="import-results-variables-left"
              kind={:warning}
              class="mt-6"
            >
              <:title>
                {if @results[:release],
                  do:
                    "Release #{@results[:release_version] || @results.release} is not ready to activate",
                  else: "Variables still missing"}
              </:title>
              {if @results[:release],
                do:
                  "Activate is refused until these tenant variables are defined here, as the pipelines reference them:",
                else: "The steps that reference these fail until they are defined here:"}
              <span class="font-mono">
                {Enum.map_join(@results.variables_left, ", ", &VariableManifest.reference/1)}
              </span>
              <span :if={@results[:release]}>
                It waits as Ready on the
                <.link navigate={~p"/pipelines?pipelines_tab=releases"} class="underline">
                  Releases
                </.link>
                tab, where Activate offers the same forms.
              </span>
            </.callout>

            <.callout :if={@results[:release_error]} kind={:error} class="mt-6">
              {@results.release_error}
            </.callout>
            <.callout
              :if={@results[:release] && (@results[:variables_left] || []) == []}
              id="import-release-ready"
              kind={:success}
              class="mt-6"
            >
              Release {@results[:release_version] || @results.release} is ready. Preview and activate it on the
              <.link navigate={~p"/pipelines?pipelines_tab=releases"} class="underline">Releases</.link>
              tab.
            </.callout>
            <.callout
              :if={
                !@results[:release] && !@results[:release_error] && written?(@results.pipelines) &&
                  release_control?(@import_tenant_id)
              }
              kind={:info}
              class="mt-6"
            >
              These pipelines are not live yet: put them in a release on the
              <.link navigate={~p"/pipelines?pipelines_tab=releases"} class="underline">Releases</.link>
              tab.
            </.callout>

            <%!-- A link per kind the import actually wrote: a pipelines-only
                 import must not end on "Go to Tests". --%>
            <div
              :if={written?(@results.tests) || written?(@results.pipelines)}
              class="flex justify-end gap-2 mt-6"
            >
              <.link
                :if={written?(@results.tests)}
                id="import-results-go-to-tests"
                navigate={~p"/tests"}
                class="alternera-btn alternera-btn-primary"
              >
                Go to Tests
              </.link>
              <.link
                :if={written?(@results.pipelines)}
                id="import-results-go-to-pipelines"
                navigate={~p"/pipelines"}
                class="alternera-btn alternera-btn-primary"
              >
                Go to Pipelines
              </.link>
            </div>
          </div>
        <% end %>
      </div>
    </Layouts.app>
    """
  end

  defp release_control?(tenant_id),
    do: Alternera.SettingsCache.get_setting(tenant_id, :release_control, false) == true

  @impl true
  def handle_event("validate_upload", _params, socket) do
    {:noreply, socket}
  end

  @impl true
  def handle_event("cancel_upload", %{"ref" => ref}, socket) do
    {:noreply, cancel_upload(socket, :import_file, ref)}
  end

  @impl true
  def handle_event("validate_import", _params, socket) do
    tenant_id = socket.assigns.import_tenant_id
    actor = socket.assigns.current_user

    # `allow_upload` cannot filter on .yaml/.yml (MIME does not know them),
    # so the type is checked here, by extension, once the file is read.
    consume_uploaded_entries(socket, :import_file, fn %{path: path}, entry ->
      case File.read(path) do
        {:ok, data} -> {:ok, {entry.client_name, data}}
        {:error, reason} -> {:postpone, {:file_error, reason}}
      end
    end)
    |> case do
      [{client_name, data} | _] ->
        if accepted_file?(client_name) do
          validate_data(socket, data, tenant_id, actor)
        else
          {:noreply, assign(socket, :error, upload_error_to_string(:not_accepted))}
        end

      [] ->
        {:noreply, assign(socket, :error, "No file uploaded")}
    end
  end

  # The preview answers for one mode. Changing the selector below it changes
  # what Apply will do — a record that is skipped under Create only is
  # rewritten under Overwrite all — so the preview is recomputed rather than
  # left describing the mode the page happened to start in.
  #
  # The mode arrives from the client, so only the three the importer knows
  # are kept. Anything else used to be assigned as it came: a name with no
  # atom crashed the page, and one with an atom (`"ok"`) previewed, then
  # failed Apply halfway through with some records already created.
  @impl true
  def handle_event("set_import_mode", %{"mode" => mode}, socket) do
    case Importer.mode_from_string(mode) do
      {:ok, _mode} ->
        socket = assign(socket, :import_mode, mode)

        case socket.assigns[:import_data] do
          nil ->
            {:noreply, socket}

          data ->
            validate_data(
              socket,
              data,
              socket.assigns.import_tenant_id,
              socket.assigns.current_user
            )
        end

      :error ->
        Logger.warning(
          "User #{socket.assigns.current_user.id} sent an unknown import mode: #{inspect(mode)}"
        )

        {:noreply, socket}
    end
  end

  @impl true
  def handle_event("toggle_include", %{"group" => "pipelines"}, socket) do
    %{current_user: user, import_tenant_id: tenant_id} = socket.assigns

    case PipelineWriteAccess.check(user, tenant_id) do
      :granted ->
        {:noreply, flip_include(socket, :include_pipelines)}

      access ->
        {:noreply, refuse_pipeline_import(socket, "toggle_include", access)}
    end
  end

  def handle_event("toggle_include", %{"group" => "tests"}, socket) do
    %{current_user: user, import_tenant_id: tenant_id} = socket.assigns

    case TestWriteAccess.check(user, tenant_id) do
      :granted ->
        {:noreply, assign(socket, :include_tests, !socket.assigns.include_tests)}

      access ->
        {:noreply, refuse_test_import(socket, "toggle_include", access)}
    end
  end

  def handle_event("toggle_include", %{"group" => "recipes"}, socket) do
    %{current_user: user, import_tenant_id: tenant_id} = socket.assigns

    case PipelineWriteAccess.check(user, tenant_id) do
      :granted ->
        {:noreply, assign(socket, :include_recipes, !socket.assigns.include_recipes)}

      access ->
        {:noreply, refuse_pipeline_import(socket, "toggle_include", access)}
    end
  end

  def handle_event("toggle_include", %{"group" => "api_definitions"}, socket) do
    %{current_user: user, import_tenant_id: tenant_id} = socket.assigns

    case PipelineWriteAccess.check(user, tenant_id) do
      :granted ->
        {:noreply, flip_include(socket, :include_api_definitions)}

      access ->
        {:noreply, refuse_pipeline_import(socket, "toggle_include", access)}
    end
  end

  # A resource package's record is written as the tenant admin role allows.
  def handle_event("toggle_include", %{"group" => "resources"}, socket) do
    %{current_user: user, import_tenant_id: tenant_id} = socket.assigns

    if resource_writer?(user, tenant_id) do
      {:noreply, assign(socket, :include_resources, !socket.assigns.include_resources)}
    else
      {:noreply, refuse_resource_import(socket, "toggle_include")}
    end
  end

  def handle_event("toggle_include", %{"group" => "schemas"}, socket) do
    %{current_user: user, import_tenant_id: tenant_id} = socket.assigns

    case PipelineWriteAccess.check(user, tenant_id) do
      :granted ->
        {:noreply, flip_include(socket, :include_schemas)}

      access ->
        {:noreply, refuse_pipeline_import(socket, "toggle_include", access)}
    end
  end

  # Environments, variables, reverse sites and clients: each written
  # with the user's own rights, so no role is checked here.
  def handle_event("toggle_include", %{"group" => group}, socket)
      when group in @tenant_resource_values do
    {_group, key, _value, _label} = List.keyfind(@tenant_resource_groups, group, 2)
    {:noreply, flip_include(socket, key)}
  end

  # Request types, the requests with their conversations and tasks, and
  # the alerts: the importer writes what the user may write by hand
  # (`ExportImport.ImportedBy`), and the preview warns of the rest and
  # counts it skipped, so no role is checked here either. So it is for the
  # alert rules, which need a tenant admin, and the specs, which need a
  # tenant admin or a developer.
  def handle_event("toggle_include", %{"group" => group}, socket)
      when group in @work_include_values do
    {key, _value, _label, _hint, _groups} = List.keyfind(@work_includes, group, 1)
    {:noreply, flip_include(socket, key)}
  end

  def handle_event("toggle_include", %{"group" => "settings"}, socket) do
    {:noreply, assign(socket, :include_settings, !socket.assigns.include_settings)}
  end

  @impl true
  def handle_event("back_to_upload", _params, socket) do
    socket =
      socket
      |> assign(:step, :upload)
      |> assign(:preview, nil)
      |> assign(:pipeline_pick, nil)
      |> assign(:tests_left_out, MapSet.new())
      |> assign(:schemas_left_out, MapSet.new())
      |> assign(:api_definitions_left_out, MapSet.new())
      |> assign(:settings_left_out, MapSet.new())
      |> assign(:error, nil)
      |> allow_upload(:import_file,
        accept: :any,
        max_entries: 1,
        max_file_size: 50_000_000
      )

    {:noreply, socket}
  end

  @impl true
  def handle_event("toggle_keep_access", _params, socket) do
    socket = assign(socket, :keep_access, not socket.assigns.keep_access)
    # The access a pipeline lands with changes the comparison and the
    # preview's checks.
    {:noreply, socket |> revalidate() |> load_pipeline_pick()}
  end

  # A test of the file left out of the import, or taken back in. The
  # preview lists it still, marked, and counts and checks what is kept.
  def handle_event("leave_out_test", %{"key" => key}, %{assigns: %{preview: %{}}} = socket)
      when is_binary(key) do
    {:noreply,
     socket
     |> assign(:tests_left_out, RecordPick.flip(socket.assigns.tests_left_out, key))
     |> revalidate()}
  end

  # A schema or API definition of the file left out, or taken back in, by
  # name: as a test is.
  def handle_event(event, %{"key" => name}, %{assigns: %{preview: %{}}} = socket)
      when event in ["leave_out_schema", "leave_out_api_definition"] and is_binary(name) do
    assign_key =
      if event == "leave_out_schema", do: :schemas_left_out, else: :api_definitions_left_out

    {:noreply,
     socket
     |> assign(assign_key, RecordPick.flip(socket.assigns[assign_key], name))
     |> revalidate()}
  end

  # A section of the settings block (`"masking"`) or one field of it
  # (`"masking.mask_headers"`) left as it is here, or taken back in.
  def handle_event("leave_out_setting", %{"pick" => pick}, %{assigns: %{preview: %{}}} = socket)
      when is_binary(pick) do
    {:noreply,
     socket
     |> assign(:settings_left_out, RecordPick.flip(socket.assigns.settings_left_out, pick))
     |> revalidate()}
  end

  def handle_event(event, params, %{assigns: %{pipeline_pick: %{} = pick}} = socket)
      when event in ~w(toggle lane_all text pick pick_all take_out pick_view pick_group
                       pick_group_toggle pick_groups_open) do
    case PipelinePick.handle(event, params, pick) do
      {:ok, new_pick} ->
        socket = assign(socket, :pipeline_pick, new_pick)

        # What is ticked changes what is written: the preview's checks are
        # run again on that.
        if PipelinePick.apply_opts(new_pick) == PipelinePick.apply_opts(pick),
          do: {:noreply, socket},
          else: {:noreply, revalidate(socket)}

      :error ->
        Logger.warning("Import: ignoring #{inspect(event)} (#{inspect(params)})")
        {:noreply, socket}
    end
  end

  def handle_event("apply_import", _params, %{assigns: %{preview: %{valid: false}}} = socket) do
    {:noreply, assign(socket, :error, "Fix the errors in the preview before applying")}
  end

  # The Variables step comes first when the pipelines need anything of the
  # tenant's variables; it can be skipped.
  def handle_event("apply_import", _params, %{assigns: %{step: :preview}} = socket)
      when socket.assigns.include_pipelines == true do
    if variables_step?(socket.assigns),
      do: {:noreply, assign(socket, :step, :variables)},
      else: checked_apply(socket, nil)
  end

  def handle_event("apply_import", _params, socket), do: checked_apply(socket, nil)

  def handle_event("back_to_preview", _params, socket),
    do: {:noreply, assign(socket, :step, :preview)}

  def handle_event("skip_variables", _params, socket), do: checked_apply(socket, nil)

  def handle_event("import_with_variables", params, socket),
    do: checked_apply(socket, Map.get(params, "variables"))

  defp checked_apply(%{assigns: %{preview: %{valid: false}}} = socket, _variables),
    do: {:noreply, assign(socket, :error, "Fix the errors in the preview before applying")}

  defp checked_apply(socket, variables) do
    %{current_user: user, import_tenant_id: tenant_id} = socket.assigns

    # Read again: the roles can have changed since the page resolved them. A
    # refusal unticks Pipelines (and Recipes, the same role), Tests or
    # Resources, so applying once more imports the rest.
    resources_refused? = resources_refused?(socket.assigns, user, tenant_id)

    pipeline_access =
      if pipeline_role_needed?(socket.assigns), do: PipelineWriteAccess.check(user, tenant_id)

    test_access = if socket.assigns.include_tests, do: TestWriteAccess.check(user, tenant_id)

    pipelines_refused? = pipeline_access in [:denied, :unknown]
    tests_refused? = test_access in [:denied, :unknown]

    cond do
      pipelines_refused? and tests_refused? ->
        # Both are unticked in one pass, and both refusals are shown.
        socket = refuse_pipeline_import(socket, "apply_import", pipeline_access)
        pipelines_message = socket.assigns.error
        socket = refuse_test_import(socket, "apply_import", test_access)
        messages = Enum.uniq([pipelines_message, socket.assigns.error])
        {:noreply, assign(socket, :error, Enum.join(messages, ". "))}

      pipelines_refused? ->
        {:noreply, refuse_pipeline_import(socket, "apply_import", pipeline_access)}

      tests_refused? ->
        {:noreply, refuse_test_import(socket, "apply_import", test_access)}

      resources_refused? ->
        {:noreply, refuse_resource_import(socket, "apply_import")}

      true ->
        apply_import(socket, variables)
    end
  end

  defp resources_refused?(assigns, user, tenant_id) do
    assigns.include_resources and file_has_resources?(assigns.preview) and
      not resource_writer?(user, tenant_id)
  end

  # Whether the previewed file carries resource records: the Resources tick
  # starts ticked whatever the file holds.
  defp file_has_resources?(%{summary: summary}),
    do: Map.get(summary, :resources, %{}) != %{}

  defp file_has_resources?(_preview), do: false

  # The groups whose write needs the pipelines' role (tenant admin or
  # developer).
  defp pipeline_role_needed?(assigns) do
    assigns.include_pipelines or assigns.include_recipes or assigns.include_schemas or
      assigns.include_api_definitions
  end

  defp apply_import(socket, variables) do
    tenant_id = socket.assigns.import_tenant_id
    data = socket.assigns[:import_data]
    {:ok, mode} = Importer.mode_from_string(socket.assigns.import_mode)

    opts =
      [
        include_tests: socket.assigns.include_tests,
        include_settings: socket.assigns.include_settings,
        include_recipes: socket.assigns.include_recipes,
        # Apply only: the preview counts the file's records whatever is
        # ticked, so the Resources box shows for a reader who cannot import.
        include_resources: socket.assigns.include_resources
      ] ++ include_opts(socket.assigns) ++ pick_opts(socket.assigns)

    opts =
      opts
      |> Keyword.put(:actor, socket.assigns.current_user)
      |> Keyword.put(:variables, if(socket.assigns.include_pipelines, do: variables))

    case Importer.apply_import(data, tenant_id, mode, opts) do
      {:ok, results} ->
        {:noreply,
         socket
         |> assign(:step, :results)
         |> assign(:results, results)
         |> assign(:error, nil)}

      {:error, errors} ->
        Logger.error("Import apply failed for tenant #{tenant_id}: #{inspect(errors)}")
        {:noreply, assign(socket, :error, Enum.join(List.wrap(errors), ", "))}
    end
  end

  defp accepted_file?(client_name) do
    (client_name |> Path.extname() |> String.downcase()) in @accepted_extensions
  end

  # An Include box of a group whose entries others refer to (the pipelines
  # name definitions and schemas, definitions refer to schemas): the
  # preview again, so that what leaving the group out refuses shows before
  # Apply rather than on it.
  defp flip_include(socket, key) do
    socket = assign(socket, key, !socket.assigns[key])
    if socket.assigns[:import_data], do: revalidate(socket), else: socket
  end

  # The preview again for what is ticked, the comparison left as it is.
  defp revalidate(socket) do
    %{import_data: data, import_tenant_id: tenant_id, current_user: actor} = socket.assigns
    {:ok, mode} = Importer.mode_from_string(socket.assigns.import_mode)
    opts = [actor: actor, mode: mode] ++ include_opts(socket.assigns) ++ pick_opts(socket.assigns)

    case Importer.validate(data, tenant_id, opts) do
      {:ok, preview} ->
        socket |> assign(:preview, preview) |> assign(:error, nil)

      {:error, errors} ->
        Logger.error("Import validation failed for tenant #{tenant_id}: #{inspect(errors)}")
        assign(socket, :error, Enum.join(List.wrap(errors), ", "))
    end
  end

  defp validate_data(socket, data, tenant_id, actor) do
    {:ok, mode} = Importer.mode_from_string(socket.assigns.import_mode)
    opts = [actor: actor, mode: mode] ++ include_opts(socket.assigns) ++ pick_opts(socket.assigns)

    case Importer.validate(data, tenant_id, opts) do
      {:ok, preview} ->
        # Store the data for apply step
        {:noreply,
         socket
         |> assign(:step, :preview)
         |> assign(:preview, preview)
         |> assign(:import_data, data)
         |> assign(:error, nil)
         |> load_pipeline_pick()}

      {:error, errors} ->
        Logger.error("Import validation failed for tenant #{tenant_id}: #{inspect(errors)}")
        {:noreply, assign(socket, :error, Enum.join(List.wrap(errors), ", "))}
    end
  end

  # The settings an import of what is ticked changes: each field that
  # differs from the tenant's, unless it or its section is left out. When
  # the tenant's settings could not be read (`settings_changes: nil`, logged
  # by the importer) the block counts as one.
  defp settings_count(%{settings_changes: sections}, left_out) when is_list(sections) do
    Enum.sum(
      for %{section: section, fields: fields} <- sections,
          not MapSet.member?(left_out, section) do
        Enum.count(fields, &(not MapSet.member?(left_out, "#{section}.#{&1.field}")))
      end
    )
  end

  defp settings_count(preview, _left_out),
    do: Map.get(preview.summary[:settings] || %{}, :update, 0)

  # Whether anything of the file is ticked to leave out.
  defp left_out_any?(assigns) do
    MapSet.size(assigns.tests_left_out) > 0 or MapSet.size(assigns.settings_left_out) > 0 or
      MapSet.size(assigns.schemas_left_out) > 0 or
      MapSet.size(assigns.api_definitions_left_out) > 0 or
      (assigns.pipeline_pick != nil and MapSet.size(assigns.pipeline_pick.left_out) > 0)
  end

  # The groups the preview checks references across, for
  # `Importer.validate/3` and `Importer.apply_import/4` alike.
  defp include_opts(assigns) do
    [
      include_pipelines: assigns[:include_pipelines] != false,
      include_schemas: assigns[:include_schemas] != false,
      include_api_definitions: assigns[:include_api_definitions] != false
    ] ++
      for(
        {_group, key, _value, _label} <- @tenant_resource_groups,
        do: {key, assigns[key] != false}
      ) ++
      for(
        {key, _value, _label, _hint, _groups} <- @work_includes,
        do: {key, assigns[key] != false}
      )
  end

  # What is ticked, for `Importer.validate/3` and `Importer.apply_import/4`.
  defp pick_opts(assigns) do
    PipelinePick.apply_opts(assigns[:pipeline_pick]) ++
      [
        keep_access: assigns[:keep_access] == true,
        leave_out_tests: MapSet.to_list(assigns[:tests_left_out] || MapSet.new()),
        leave_out_schemas: MapSet.to_list(assigns[:schemas_left_out] || MapSet.new()),
        leave_out_api_definitions:
          MapSet.to_list(assigns[:api_definitions_left_out] || MapSet.new()),
        leave_out_settings: MapSet.to_list(assigns[:settings_left_out] || MapSet.new())
      ]
  end

  # The file's pipelines compared with what they are written over (live for
  # a release, saved under the mode otherwise), to choose what of them to
  # import; what was ticked stays ticked when it is read again.
  defp load_pipeline_pick(socket) do
    %{import_tenant_id: tenant_id, current_user: user, import_data: data} = socket.assigns
    {:ok, mode} = Importer.mode_from_string(socket.assigns.import_mode)

    case PipelinePick.load(data, tenant_id, user,
           keep_access: socket.assigns.keep_access,
           mode: mode
         ) do
      {:ok, pick} ->
        assign(
          socket,
          :pipeline_pick,
          PipelinePick.carry_over(pick, socket.assigns.pipeline_pick)
        )

      {:error, message} ->
        Logger.error(
          "Import: the file's pipelines cannot be compared with this tenant's: #{message}"
        )

        socket |> assign(:pipeline_pick, nil) |> assign(:error, message)
    end
  end

  # The three modes differ only for a test or pipeline the file matches (by id,
  # then by name); a record the tenant does not have yet is created in all
  # of them. Keep this wording in step with `Importer` and the API docs.
  defp import_mode_help("create_only"),
    do: "Adds tests and pipelines the tenant does not have yet. Matching ones are left untouched."

  defp import_mode_help("update_existing"),
    do:
      "Adds new tests and pipelines and merges the file into matching ones: " <>
        "only the fields the file states are written, everything else keeps its current value. " <>
        "A request, task, message or document the file changed is brought up to the file."

  defp import_mode_help("overwrite_all"),
    do:
      "Adds new tests and pipelines and replaces matching ones with the file's version: " <>
        "a field the file does not state is reset to its default or cleared, bodies included. " <>
        "Environments, variables, sites and clients keep a field the file leaves out. " <>
        "A request, task, message or document the file changed is brought up to the file."

  defp import_mode_help(_mode), do: ""

  # The preview has nothing to write. Under Create only that does not mean
  # the file matches the tenant: the tests and pipelines it already has are
  # skipped whatever the file says about them.
  defp nothing_to_do_text("create_only"),
    do:
      "Nothing to add: the tenant already has every test and pipeline in the file, " <>
        "and Create only leaves them as they are. Update existing or Overwrite all writes them."

  defp nothing_to_do_text(_mode), do: "Everything is up to date. No changes needed."

  # Whether the import asks for variables before it applies: the pipelines
  # it writes reference one that is missing here, of the other kind, or a
  # plain one whose value differs.
  defp variables_step?(%{preview: %{variables: items}, include_pipelines: true}),
    do: VariableManifest.attention?(items)

  defp variables_step?(_assigns), do: false

  # A release file as its heading: by its version (else its name, else its
  # number), its name after the version.
  defp release_heading(%{"version" => version} = release) when is_binary(version) do
    case release["name"] do
      name when is_binary(name) -> "Release #{version}: #{name}"
      _none -> "Release #{version}"
    end
  end

  defp release_heading(release), do: "Release #{release["name"] || release["number"]}"

  defp variables_intro(%{release: %{}}),
    do:
      "The release's pipelines reference these tenant variables. Fill in what is missing now, or skip: the release then lands not ready to activate, and Activate offers the same forms."

  defp variables_intro(_preview),
    do:
      "The pipelines reference these tenant variables. Fill in what is missing now, or skip: their steps fail until the variables are defined."

  defp step_class(current, step) do
    if current == step do
      "font-semibold text-indigo-600 dark:text-indigo-400"
    else
      "text-gray-600 dark:text-gray-300"
    end
  end

  defp upload_error_to_string(:too_large), do: "File is too large (max 50MB)"
  defp upload_error_to_string(:not_accepted), do: "Invalid file type. Use .yaml, .yml, or .zip"
  defp upload_error_to_string(:too_many_files), do: "Only one file at a time"
  defp upload_error_to_string(err), do: inspect(err)

  # The resource packages' counts (`summary.resources`, one entry per
  # resource) summed.
  defp resource_totals(summary), do: resource_totals_of(Map.values(summary))

  defp tenant_resource_groups, do: @tenant_resource_groups

  # The summed counts of the environments, variables, reverse sites and
  # clients the preview would write.
  defp tenant_resource_totals(summary) do
    @tenant_resource_groups
    |> Enum.map(fn {group, _key, _value, _label} -> Map.get(summary, group, %{}) end)
    |> resource_totals_of()
  end

  defp work_includes, do: @work_includes
  defp work_groups, do: @work_groups

  # Whether the Include tick that covers a group is on.
  defp work_ticked?(group, ticks) do
    Enum.any?(@work_includes, fn {key, _value, _label, _hint, groups} ->
      group in groups and Map.fetch!(ticks, key)
    end)
  end

  # The groups with a Results card of their own: the tenant resources',
  # then the requests'.
  defp result_groups do
    for({group, _key, value, label} <- @tenant_resource_groups, do: {group, value, label}) ++
      @work_groups
  end

  # The summed counts of the request types, requests, conversations, tasks
  # and alerts the preview would write.
  defp work_totals(summary) do
    @work_groups
    |> Enum.map(fn {group, _value, _label} -> Map.get(summary, group, %{}) end)
    |> resource_totals_of()
  end

  defp resource_totals_of(counts) do
    Enum.reduce(counts, %{create: 0, update: 0, skip: 0}, fn group, acc ->
      Map.new(acc, fn {key, total} -> {key, total + Map.get(group, key, 0)} end)
    end)
  end

  # Whether an apply counted anything in a group.
  defp touched?(counts),
    do:
      Enum.any?(
        [:created, :updated, :unchanged, :skipped, :failed],
        &(Map.get(counts, &1, 0) > 0)
      )

  # Whether an import wrote records of a kind, so the Results step links there.
  defp written?(counts), do: Map.get(counts, :created, 0) + Map.get(counts, :updated, 0) > 0
end
