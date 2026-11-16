defmodule AlterneraProxyWeb.PipelinesLive.ApiDefinitionsTab do
  @moduledoc """
  The APIs tab of the Pipelines page (`/pipelines?pipelines_tab=apis`): the
  tenant's API definitions (`AlterneraProxy.Pipelines.ApiDefinition`),
  OpenAPI 3.1 documents for the APIs it runs through the proxy, each with
  the hosts it covers (a reverse site's, or a typed list) and the namespace
  its schemas live under in the registry.

  A table lists the definitions by name, each with its description, its
  hosts (the site's name, or the list), how many operations its document
  has, its revision and its labels. Writers get three ways to add one, all
  in one dialog that shares the settings fields
  (`PipelinesLive.ApiDefinitionForm.fields/1`: name, namespace,
  description, a site or a host list):

    * **New**: an empty OpenAPI 3.1 document titled with the name;
    * **Import**: an uploaded OpenAPI 3.0 or 3.1 file, JSON or YAML
      (`ApiDefinitions.Import.run/4`), whose `components.schemas` become
      registry schemas under the namespace; what the import did (schemas
      created, updated, unchanged, and those under the namespace no longer
      in the file, kept) shows above the table;
    * **Generate**: a document written from the stored pipelines under the
      hosts (`ApiDefinitions.Generate.document/4` over
      `Releases.served(tenant_id, :saved)`), titled with the dialog's
      Title (the name when blank); the pipelines it skipped are listed
      above the table with the reason.

  With the Workbench on, a new definition opens in its editor
  (`Workbench.ApiDefinitionItem`), and every row has Edit, which opens it
  there too, and, with version history licensed, History
  (`Workbench.ApiDefinitionHistoryItem`, for readers too). The editor is
  the Workbench's only: with the Workbench off the table has no Edit.

  Delete asks first. A write anywhere (the Workbench, the MCP tools, an
  import) broadcasts on `ApiDefinitions.topic/1`; the page hands it here
  as `reload: true`.

  The parent passes `tenant_id`, `current_user`, `timezone` and
  `write_access` (`PipelineWriteAccess.check/2`): writing a definition
  needs a tenant admin, as writing a pipeline does. Every write is checked
  again here, carries the user as the actor for the resource's policies,
  and logs its failure.
  """
  use AlterneraProxyWeb, :live_component

  require Logger

  import AlterneraProxyWeb.AlterneraEmptyState

  alias AlterneraProxy.Pipelines.ApiDefinitions
  alias AlterneraProxy.Pipelines.ApiDefinitions.BasePath
  alias AlterneraProxy.Pipelines.ApiDefinitions.Generate
  alias AlterneraProxy.Pipelines.ApiDefinitions.Import
  alias AlterneraProxy.Pipelines.Releases
  alias AlterneraProxy.Pipelines.SiteUpstream
  alias AlterneraProxyWeb.NotificationHelpers
  alias AlterneraProxyWeb.PipelinesLive.ApiDefinitionForm
  alias AlterneraProxyWeb.PipelineWriteAccess
  alias AlterneraProxyWeb.Workbench
  alias AlterneraProxyWeb.Workbench.ApiDefinitionHistoryItem
  alias AlterneraProxyWeb.Workbench.ApiDefinitionItem

  @log "[PipelinesLive.ApiDefinitionsTab]"

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:tenant_id, :unset)
     |> assign(:definitions, [])
     |> assign(:sites, [])
     |> assign(:error, nil)
     |> assign(:dialog, nil)
     |> assign(:form_error, nil)
     |> assign(:import_result, nil)
     |> assign(:generate_result, nil)
     |> assign_form(dialog_params(), [])
     |> allow_upload(:openapi,
       # Any file: the import reads JSON or YAML and says when it is
       # neither (`.yaml` has no MIME type the accept filter knows).
       accept: :any,
       max_entries: 1,
       max_file_size: Import.max_text_bytes()
     )}
  end

  @impl true
  # A definition saved or deleted anywhere, handed on by the page.
  def update(%{reload: true}, socket), do: {:ok, load(socket)}

  def update(assigns, socket) do
    tenant_changed? = assigns.tenant_id != socket.assigns.tenant_id
    access = assigns.write_access

    socket =
      socket
      |> assign(:id, assigns.id)
      |> assign(:current_user, assigns.current_user)
      |> assign(:timezone, Map.get(assigns, :timezone) || "Etc/UTC")
      |> assign(:write_access, access)
      |> assign(:can_write, PipelineWriteAccess.granted?(access))
      |> assign(:tenant_id, assigns.tenant_id)
      |> assign(:workbench?, Workbench.enabled?())
      |> assign(
        :history?,
        Workbench.enabled?() and AlterneraProxy.Licensing.feature_enabled?(:version_history)
      )

    socket =
      if tenant_changed?,
        do:
          socket
          |> assign(:error, nil)
          |> assign(:dialog, nil)
          |> assign(:import_result, nil)
          |> assign(:generate_result, nil)
          |> load(),
        else: socket

    {:ok, open_generate_for(socket, Map.get(assigns, :generate_host))}
  end

  # `generate_host` in the page's URL (a pipeline editor's API menu): the
  # Generate dialog, its hosts that host, once per host the tab is given.
  defp open_generate_for(socket, host) when is_binary(host) and host != "" do
    cond do
      socket.assigns[:generate_host_opened] == host ->
        socket

      not socket.assigns.can_write ->
        Logger.warning(
          "#{@log} not opening Generate for #{inspect(host)}: no write access in tenant " <>
            socket.assigns.tenant_id
        )

        assign(socket, :generate_host_opened, host)

      true ->
        params =
          Map.merge(dialog_params(), %{"hosts_mode" => "hosts", "hosts" => host, "title" => ""})

        # The page drops it from its address (`PipelinesLive.Index`).
        send(self(), :generate_host_used)

        socket
        |> assign(:generate_host_opened, host)
        |> assign(:dialog, :generate)
        |> assign(:form_error, nil)
        |> assign(
          :sites,
          ApiDefinitionForm.sites(socket.assigns.tenant_id, socket.assigns.current_user)
        )
        |> assign_form(params, [])
    end
  end

  defp open_generate_for(socket, _host), do: socket

  ## Events

  @impl true
  def handle_event("cancel_upload", %{"ref" => ref}, socket),
    do: {:noreply, cancel_upload(socket, :openapi, ref)}

  def handle_event("dismiss_error", _params, socket), do: {:noreply, assign(socket, :error, nil)}

  def handle_event("dismiss_result", _params, socket),
    do: {:noreply, socket |> assign(:import_result, nil) |> assign(:generate_result, nil)}

  def handle_event("open_dialog", %{"kind" => kind}, socket)
      when kind in ["new", "import", "generate"] do
    with_write(socket, "create an API definition", fn socket ->
      socket
      |> assign(:dialog, String.to_existing_atom(kind))
      |> assign(:form_error, nil)
      |> assign(
        :sites,
        ApiDefinitionForm.sites(socket.assigns.tenant_id, socket.assigns.current_user)
      )
      |> cancel_uploads()
      |> assign_form(dialog_params(), [])
    end)
  end

  def handle_event("cancel", _params, socket) do
    {:noreply, socket |> assign(:dialog, nil) |> assign(:form_error, nil) |> cancel_uploads()}
  end

  def handle_event("set_hosts_mode", %{"mode" => mode}, socket) when mode in ["site", "hosts"] do
    params = Map.put(socket.assigns.form.params, "hosts_mode", mode)
    {:noreply, assign_form(socket, params, [])}
  end

  def handle_event("validate", %{"api_definition" => params}, socket) do
    {:noreply, assign_form(socket, Map.merge(socket.assigns.form.params, params), [])}
  end

  def handle_event("validate", _params, socket), do: {:noreply, socket}

  def handle_event("save", %{"api_definition" => params}, socket) do
    params = Map.merge(socket.assigns.form.params, params)

    with_write(socket, "create an API definition", fn socket ->
      create(socket, socket.assigns.dialog, params)
    end)
  end

  def handle_event("edit", %{"id" => id}, socket) do
    with_write(socket, "edit an API definition", fn socket ->
      with_definition(socket, id, "edit", &open_editor(socket, &1.id))
    end)
  end

  def handle_event("delete", %{"id" => id}, socket) do
    with_write(socket, "delete an API definition", fn socket ->
      with_definition(socket, id, "delete", &delete(socket, &1))
    end)
  end

  ## Loading

  defp load(%{assigns: %{tenant_id: nil}} = socket),
    do: socket |> assign(:definitions, []) |> assign(:sites, [])

  defp load(socket) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    socket =
      case ApiDefinitions.list(tenant_id, user) do
        {:ok, definitions} ->
          assign(socket, :definitions, definitions)

        {:error, error} ->
          Logger.error(
            "#{@log} API definitions of tenant #{tenant_id} not read for #{user_id(user)}: " <>
              inspect(error)
          )

          socket
          |> assign(:definitions, [])
          |> assign(:error, "The tenant's API definitions could not be read.")
      end

    assign(socket, :sites, ApiDefinitionForm.sites(tenant_id, user))
  end

  ## Creating

  defp create(socket, :new, params) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns
    attrs = ApiDefinitionForm.attrs(params, %{})
    attrs = Map.put(attrs, :document, ApiDefinitionForm.blank_document(attrs.name))

    case ApiDefinitionForm.create(attrs, tenant_id, user, "ApiDefinitionsTab new") do
      {:ok, definition} ->
        created(socket, definition, "API definition #{definition.name} created")

      {:error, field_errors, other} ->
        refused(socket, params, field_errors, other)
    end
  end

  defp create(socket, :import, params) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    case read_upload(socket) do
      {:ok, text} ->
        attrs = ApiDefinitionForm.attrs(params, %{})

        case Import.run(tenant_id, user, text, {:new, attrs}) do
          {:ok, result} ->
            socket
            |> assign(:import_result, result)
            |> assign(:generate_result, nil)
            |> created(result.definition, "API definition #{result.definition.name} imported")

          {:error, messages} ->
            # `Import.run/4` logged the refusal; this is what the dialog shows.
            Logger.warning(
              "#{@log} import into tenant #{tenant_id} refused for #{user_id(user)}: " <>
                Enum.join(messages, "; ")
            )

            refused(socket, params, [], Enum.join(messages, " "))
        end

      {:error, message} ->
        refused(socket, params, [], message)
    end
  end

  defp create(socket, :generate, params) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns
    attrs = ApiDefinitionForm.attrs(params, %{})

    with {:ok, hosts} <- hosts_of(attrs, tenant_id),
         {:ok, pipelines} <- served(tenant_id) do
      title = blank_default(params["title"], attrs.name)

      {document, skipped} =
        Generate.document(title, hosts, pipelines, tenant_id, BasePath.normalize(attrs.base_path))

      attrs = Map.put(attrs, :document, document)

      case ApiDefinitionForm.create(attrs, tenant_id, user, "ApiDefinitionsTab generate") do
        {:ok, definition} ->
          socket
          |> assign(:import_result, nil)
          |> assign(:generate_result, %{
            definition: definition,
            operations: ApiDefinitionForm.operation_count(document),
            skipped: skipped
          })
          |> created(definition, "API definition #{definition.name} generated")

        {:error, field_errors, other} ->
          refused(socket, params, field_errors, other)
      end
    else
      {:error, message} -> refused(socket, params, [], message)
    end
  end

  defp create(socket, dialog, params) do
    Logger.warning("#{@log} a save with no dialog open (#{inspect(dialog)}): #{inspect(params)}")
    socket
  end

  # The hosts a generated document is written for: the site's hostnames, or
  # the list. None is left to the save, which refuses it under the field.
  defp hosts_of(%{reverse_site_id: site_id}, tenant_id) when is_binary(site_id) do
    case SiteUpstream.site_hostnames(tenant_id, site_id) do
      {:ok, hosts} -> {:ok, hosts}
      :error -> {:error, "The reverse site's hostnames could not be read."}
    end
  end

  defp hosts_of(%{hosts: hosts}, _tenant_id), do: {:ok, hosts}

  defp served(tenant_id) do
    case Releases.served(tenant_id, :saved) do
      {:ok, pipelines, _unreadable} ->
        {:ok, pipelines}

      :error ->
        Logger.error("#{@log} the pipelines of tenant #{tenant_id} not read to generate from")
        {:error, "The pipelines could not be read."}
    end
  end

  # The uploaded file's text: `{:ok, text}` or `{:error, message}`.
  defp read_upload(socket) do
    case uploaded_entries(socket, :openapi) do
      {[_entry], []} ->
        [result] =
          consume_uploaded_entries(socket, :openapi, fn %{path: path}, entry ->
            case File.read(path) do
              {:ok, text} ->
                {:ok, {:ok, text}}

              {:error, reason} ->
                Logger.error(
                  "#{@log} uploaded file #{entry.client_name} not read: #{inspect(reason)}"
                )

                {:ok, {:error, "The file could not be read."}}
            end
          end)

        result

      {[], [_entry | _]} ->
        {:error, "The file is still uploading; try again in a moment."}

      {[], []} ->
        {:error, "Choose an OpenAPI file to import."}
    end
  end

  defp cancel_uploads(socket) do
    Enum.reduce(socket.assigns.uploads.openapi.entries, socket, fn entry, socket ->
      cancel_upload(socket, :openapi, entry.ref)
    end)
  end

  defp created(socket, definition, message) do
    socket =
      socket
      |> assign(:dialog, nil)
      |> assign(:form_error, nil)
      |> assign(:error, nil)
      |> NotificationHelpers.notify_success(message)
      |> load()

    if socket.assigns.workbench?, do: open_editor(socket, definition.id), else: socket
  end

  defp refused(socket, params, field_errors, other) do
    socket
    |> assign(:form_error, other)
    |> assign_form(params, field_errors)
  end

  ## Deleting

  defp delete(socket, definition) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    case ApiDefinitionForm.delete(definition, tenant_id, user, "ApiDefinitionsTab") do
      :ok ->
        socket
        |> assign(:error, nil)
        |> NotificationHelpers.notify_success("API definition #{definition.name} deleted")
        |> load()

      {:error, message} ->
        socket |> assign(:error, message) |> load()
    end
  end

  ## The Workbench

  defp open_editor(socket, id) do
    key = ApiDefinitionItem.key(socket.assigns.tenant_id, id)
    Workbench.open_or_queue(socket, key, tenant: :key)
  end

  ## Forms

  defp dialog_params, do: Map.put(ApiDefinitionForm.blank_params(), "title", "")

  defp assign_form(socket, params, errors) do
    assign(socket, :form, to_form(params, as: :api_definition, errors: errors))
  end

  ## Guards

  defp with_write(socket, action, fun) do
    %{write_access: access, current_user: user, tenant_id: tenant_id} = socket.assigns

    if PipelineWriteAccess.granted?(access) do
      {:noreply, fun.(socket)}
    else
      PipelineWriteAccess.log_refusal("ApiDefinitionsTab #{action}", user, tenant_id, access)
      {:noreply, assign(socket, :error, PipelineWriteAccess.refusal_message(access, action))}
    end
  end

  defp with_definition(socket, id, action, fun) do
    case Enum.find(socket.assigns.definitions, &(to_string(&1.id) == id)) do
      nil ->
        Logger.warning(
          "#{@log} no API definition #{inspect(id)} to #{action} in tenant " <>
            "#{socket.assigns.tenant_id}"
        )

        socket |> assign(:error, "That API definition is gone; the list is read again.") |> load()

      definition ->
        fun.(definition)
    end
  end

  defp blank_default(value, default) do
    case String.trim(value || "") do
      "" -> default
      value -> value
    end
  end

  defp user_id(%{id: id}), do: id
  defp user_id(_user), do: "nobody"

  ## Template helpers

  defp dialog_title(:new), do: "New API definition"
  defp dialog_title(:import), do: "Import an OpenAPI file"
  defp dialog_title(:generate), do: "Generate from the pipelines"
  defp dialog_title(_none), do: ""

  defp submit_label(:import), do: "Import"
  defp submit_label(:generate), do: "Generate"
  defp submit_label(_new), do: "Create"

  defp upload_error_text(:too_large), do: "The file is larger than the import takes."
  defp upload_error_text(:not_accepted), do: "Choose a .json, .yaml or .yml file."
  defp upload_error_text(:too_many_files), do: "Choose one file."
  defp upload_error_text(error), do: "The file was not taken: #{inspect(error)}"

  defp entry_errors(upload),
    do: Enum.flat_map(upload.entries, &upload_errors(upload, &1))

  defp sorted_labels(definition), do: Enum.sort(definition.labels || %{})

  ## Components

  attr :id, :string, required: true
  attr :labels, :list, required: true

  defp label_pills(assigns) do
    ~H"""
    <div :if={@labels != []} id={@id} class="flex flex-wrap items-center gap-1">
      <span
        :for={{key, value} <- @labels}
        title={"#{key}: #{value}"}
        class="alternera-pill alternera-pill-indigo inline-block max-w-[14rem] truncate px-1.5 text-[10px] font-normal"
      >
        <span class="opacity-70">{key}:</span> {value}
      </span>
    </div>
    """
  end

  ## Render

  @impl true
  def render(assigns) do
    ~H"""
    <div id="pipelines-apis-tab" class="w-full space-y-6">
      <div class="flex justify-between items-start gap-4">
        <p class="text-sm text-gray-600 dark:text-gray-300">
          OpenAPI definitions of the APIs this tenant runs through the proxy, each compared with the pipelines under its hosts.
        </p>
        <div class="flex items-center gap-2 shrink-0">
          <.alternera_button
            :if={@can_write}
            id="pipelines-apis-generate"
            variant="secondary"
            size="sm"
            phx-click="open_dialog"
            phx-value-kind="generate"
            phx-target={@myself}
          >
            <.icon name="hero-sparkles" class="w-3.5 h-3.5 mr-1" /> Generate
          </.alternera_button>
          <.alternera_button
            :if={@can_write}
            id="pipelines-apis-import"
            variant="secondary"
            size="sm"
            phx-click="open_dialog"
            phx-value-kind="import"
            phx-target={@myself}
          >
            <.icon name="hero-arrow-up-tray" class="w-3.5 h-3.5 mr-1" /> Import
          </.alternera_button>
          <.alternera_button
            :if={@can_write}
            id="pipelines-apis-new"
            variant="primary"
            size="sm"
            phx-click="open_dialog"
            phx-value-kind="new"
            phx-target={@myself}
          >
            <.icon name="hero-plus" class="w-3.5 h-3.5 mr-1" /> New API
          </.alternera_button>
          <.help_link topic={:pipeline_apis} />
        </div>
      </div>

      <.callout :if={@error} id="pipelines-apis-error" kind={:error} size={:sm}>
        <div class="flex items-start justify-between gap-2">
          <span id="pipelines-apis-error-text">{@error}</span>
          <button
            type="button"
            phx-click="dismiss_error"
            phx-target={@myself}
            class="alternera-icon-btn"
            aria-label="Dismiss"
          >
            <.icon name="hero-x-mark" class="w-4 h-4" />
          </button>
        </div>
      </.callout>

      <.callout
        :if={@import_result}
        id="pipelines-apis-import-result"
        kind={ApiDefinitionForm.import_result_kind(@import_result)}
        size={:sm}
      >
        <:title>Imported {@import_result.definition.name}</:title>
        <div class="flex items-start justify-between gap-2">
          <ApiDefinitionForm.import_summary
            id="pipelines-apis-import-summary"
            result={@import_result}
          />
          <button
            type="button"
            phx-click="dismiss_result"
            phx-target={@myself}
            class="alternera-icon-btn"
            aria-label="Dismiss"
          >
            <.icon name="hero-x-mark" class="w-4 h-4" />
          </button>
        </div>
      </.callout>

      <.callout
        :if={@generate_result}
        id="pipelines-apis-generate-result"
        kind={if(@generate_result.skipped == [], do: :success, else: :info)}
        size={:sm}
      >
        <:title>Generated {@generate_result.definition.name}</:title>
        <div class="flex items-start justify-between gap-2">
          <div class="space-y-1">
            <p>
              {@generate_result.operations} {if @generate_result.operations == 1,
                do: "operation",
                else: "operations"} written from the pipelines.
            </p>
            <div :if={@generate_result.skipped != []} id="pipelines-apis-generate-skipped">
              <p>Left out, with the reason:</p>
              <ul class="list-disc pl-5">
                <li :for={skip <- @generate_result.skipped}>
                  <span class="font-medium">{skip.name}</span>: {skip.reason}
                </li>
              </ul>
            </div>
          </div>
          <button
            type="button"
            phx-click="dismiss_result"
            phx-target={@myself}
            class="alternera-icon-btn"
            aria-label="Dismiss"
          >
            <.icon name="hero-x-mark" class="w-4 h-4" />
          </button>
        </div>
      </.callout>

      <%= if @definitions == [] do %>
        <div id="pipelines-apis-card" class="alternera-card">
          <div id="pipelines-apis-empty" class="p-6">
            <.alternera_empty_state
              message="No API definitions"
              description={
                if @can_write,
                  do:
                    "Import an OpenAPI file, or generate one from the pipelines, to see where the API and its pipelines disagree.",
                  else: "This tenant has no API definitions. Tenant admins add them here."
              }
              icon="hero-document-text"
            />
          </div>
        </div>
      <% else %>
        <div id="pipelines-apis-card" class="alternera-card">
          <div class="overflow-x-auto">
            <table id="pipelines-apis-table" class="alternera-table text-sm">
              <thead>
                <tr>
                  <th>Name</th>
                  <th>Hosts</th>
                  <th class="text-right">Operations</th>
                  <th class="text-right">Revision</th>
                  <th>Labels</th>
                  <th :if={@can_write or @history?}>
                    <span class="sr-only">Actions</span>
                  </th>
                </tr>
              </thead>
              <tbody>
                <tr :for={definition <- @definitions} id={"pipelines-api-#{definition.id}"}>
                  <td class="min-w-[12rem]">
                    <div class="font-medium text-gray-900 dark:text-white">{definition.name}</div>
                    <div class="text-xs text-gray-500 dark:text-gray-300">
                      <span class="font-mono">{definition.namespace}</span>
                      <span :if={definition.description not in [nil, ""]}>
                        · {definition.description}
                      </span>
                    </div>
                  </td>
                  <td
                    id={"pipelines-api-hosts-#{definition.id}"}
                    class="min-w-[10rem] text-gray-700 dark:text-gray-200"
                  >
                    <span class={definition.reverse_site_id == nil && "font-mono text-xs"}>
                      {ApiDefinitionForm.hosts_text(definition, @sites)}
                    </span>
                    <span
                      :if={definition.base_path}
                      class="block font-mono text-xs text-gray-500 dark:text-gray-300"
                    >
                      {definition.base_path}
                    </span>
                  </td>
                  <td
                    id={"pipelines-api-operations-#{definition.id}"}
                    class="text-right tabular-nums"
                  >
                    {ApiDefinitionForm.operation_count(definition.document)}
                  </td>
                  <td id={"pipelines-api-revision-#{definition.id}"} class="text-right tabular-nums">
                    {definition.revision}
                  </td>
                  <td>
                    <.label_pills
                      id={"pipelines-api-labels-#{definition.id}"}
                      labels={sorted_labels(definition)}
                    />
                  </td>
                  <td :if={@can_write or @history?} class="whitespace-nowrap text-right">
                    <div class="flex justify-end gap-2">
                      <%!-- The definition's versions
                         (`Workbench.ApiDefinitionHistoryItem`), for everyone
                         who may read it; restoring asks for write access
                         there. --%>
                      <button
                        :if={@history?}
                        type="button"
                        id={"pipelines-api-history-#{definition.id}"}
                        data-workbench-open={ApiDefinitionHistoryItem.key(@tenant_id, definition.id)}
                        class="alternera-btn alternera-btn-secondary alternera-btn-xs"
                      >
                        History
                      </button>
                      <button
                        :if={@can_write and @workbench?}
                        type="button"
                        id={"pipelines-api-edit-#{definition.id}"}
                        phx-click="edit"
                        phx-value-id={definition.id}
                        phx-target={@myself}
                        class="alternera-btn alternera-btn-secondary alternera-btn-xs"
                      >
                        Edit
                      </button>
                      <button
                        :if={@can_write}
                        type="button"
                        id={"pipelines-api-delete-#{definition.id}"}
                        phx-click="delete"
                        phx-value-id={definition.id}
                        phx-target={@myself}
                        data-confirm={"Delete the API definition #{definition.name}? Its schemas stay in the registry, and its revisions stay readable for the releases that pinned them."}
                        class="alternera-btn alternera-btn-danger-outline alternera-btn-xs"
                      >
                        Delete
                      </button>
                    </div>
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
        </div>
      <% end %>

      <.alternera_modal
        :if={@can_write}
        id="pipelines-apis-dialog"
        show={@dialog != nil}
        title={dialog_title(@dialog)}
        on_cancel="cancel"
        on_cancel_target={@myself}
        size="lg"
      >
        <:body>
          <.form
            for={@form}
            id="pipelines-apis-dialog-form"
            phx-change="validate"
            phx-submit="save"
            phx-target={@myself}
            class="space-y-4"
          >
            <p
              :if={@dialog == :generate}
              id="pipelines-apis-generate-note"
              class="text-sm text-gray-600 dark:text-gray-300"
            >
              Writes an operation for every stored pipeline under the hosts that has a method and a path template or exact path, with its path parameters and the bodies its Validate JSON steps check.
            </p>

            <div :if={@dialog == :import} id="pipelines-apis-upload">
              <label
                for={@uploads.openapi.ref}
                class="block text-sm font-medium text-gray-700 dark:text-gray-200"
              >
                OpenAPI file
              </label>
              <p class="text-xs text-gray-500 dark:text-gray-300 mt-0.5">
                OpenAPI 3.0 or 3.1, JSON or YAML. A 3.0 file is converted to 3.1, and its
                <code class="font-mono">components.schemas</code>
                become schemas under the namespace.
              </p>
              <%!-- The browser's own input is hidden: its "Choose File No
                   file chosen" does not look like a control. --%>
              <.live_file_input upload={@uploads.openapi} class="hidden" />
              <div class="mt-2 flex flex-wrap items-center gap-2">
                <label
                  :if={@uploads.openapi.entries == []}
                  for={@uploads.openapi.ref}
                  id="pipelines-apis-upload-choose"
                  class="alternera-btn alternera-btn-secondary alternera-btn-sm cursor-pointer"
                >
                  <.icon name="hero-arrow-up-tray" class="w-4 h-4 mr-1" /> Choose a file…
                </label>
                <span
                  :for={entry <- @uploads.openapi.entries}
                  id="pipelines-apis-upload-file"
                  class="inline-flex items-center gap-1 text-xs text-gray-700 dark:text-gray-200"
                >
                  <.icon name="hero-document" class="w-3.5 h-3.5 text-gray-400" />
                  <span class="font-mono">{entry.client_name}</span>
                  <button
                    type="button"
                    phx-click="cancel_upload"
                    phx-value-ref={entry.ref}
                    phx-target={@myself}
                    aria-label="Choose another file"
                    title="Choose another file"
                    class="alternera-icon-btn"
                  >
                    <.icon name="hero-x-mark" class="w-3.5 h-3.5" />
                  </button>
                </span>
                <span
                  :if={@uploads.openapi.entries == []}
                  class="text-xs text-gray-500 dark:text-gray-300"
                >
                  No file chosen
                </span>
              </div>
              <.error :for={error <- upload_errors(@uploads.openapi)}>
                {upload_error_text(error)}
              </.error>
              <.error :for={error <- entry_errors(@uploads.openapi)}>
                {upload_error_text(error)}
              </.error>
            </div>

            <ApiDefinitionForm.fields
              form={@form}
              sites={@sites}
              form_error={@form_error}
              target={@myself}
            />

            <.input
              :if={@dialog == :generate}
              field={@form[:title]}
              id="pipelines-apis-generate-title"
              type="text"
              label="Title"
              placeholder="The name, when left blank"
            />
          </.form>
        </:body>
        <:actions>
          <.alternera_button
            id="pipelines-apis-dialog-cancel"
            type="button"
            variant="secondary"
            phx-click="cancel"
            phx-target={@myself}
          >
            Cancel
          </.alternera_button>
          <.alternera_button
            id="pipelines-apis-dialog-save"
            type="submit"
            variant="primary"
            form="pipelines-apis-dialog-form"
          >
            {submit_label(@dialog)}
          </.alternera_button>
        </:actions>
      </.alternera_modal>
    </div>
    """
  end
end
