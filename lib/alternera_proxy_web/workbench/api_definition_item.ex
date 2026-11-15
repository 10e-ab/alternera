defmodule AlterneraProxyWeb.Workbench.ApiDefinitionItem do
  @moduledoc """
  An API definition (`AlterneraProxy.Pipelines.ApiDefinition`) as a
  Workbench item (`AlterneraProxyWeb.Workbench.Item`), keyed
  `"api-definition:<tenant id>:<definition id>"`. The Pipelines page's APIs
  tab (`PipelinesLive.ApiDefinitionsTab`) opens it from New, Import,
  Generate and Edit. The tenant is in the key, as in `Workbench.SchemaItem`,
  and the tab opens with `tenant: :key`; `load/2` reads the definition as
  the signed-in user, so the resource policies decide what it may see and
  write.

  ## The tab

  Three sub-tabs (`<.alternera_tabs>`):

    * **Drift**: `ApiDefinitions.Drift.report/2`, read when the tab opens,
      on Refresh, after a save or a re-import and when the side changes.
      With release control on, a segmented Candidates / Live control picks
      the side (`:saved`, the stored definition against the stored
      pipelines; `:live`, the released revision against the released
      pipelines); without it there is only the stored side. Per operation:
      its method and path, the link kind (one-to-one, covered, not
      implemented) and whether it drifts, each a pill that says it in words
      in colours safe for red-green colour blindness (sky for agreement,
      orange for a difference, as `ObservatoryLive.StatusColours`); the
      chain of pipelines, each opening its editor; the facts with their
      status, values and notes; and the reasons a link only covers it. A
      not-implemented operation has Create pipeline for writers, which
      opens a new pipeline editor seeded for it
      (`ApiDefinitions.PipelineSeed`, the editor's `from_operation`). The
      pipelines under the hosts that no operation reaches are listed last.
    * **Document**: the stored OpenAPI document as JSON in the shared code
      editor (the LuaEditor hook in its plain `json` language), filling
      the tab's height. **Re-import** reads an uploaded file into the
      definition (`ApiDefinitions.Import.run/4` with `{:existing, def}`)
      and shows what it did to the registry, the schemas no longer in the
      file among it (kept); **Download** writes the saved document out
      whole, its registry schemas back under `components.schemas`
      (`ApiDefinitions.OpenApi.merge/3`), through the `Download` hook,
      which the item mounts itself so the file comes on any page.
    * **Settings**: `PipelinesLive.ApiDefinitionForm.fields/1` (name,
      namespace, description, labels, a reverse site or a host list).

  The document's text, the settings' params and labels and the chosen
  sub-tab and side are the tab's state, kept by the component, which sends
  `{:api_definition_item, key, state, effects}` to the Workbench after
  every change (`handle_info/3`), so switching to another tab and back
  keeps unsaved edits. The footer's Save writes the document and the
  settings in one update with `expected_updated_at`, so a save made
  elsewhere since the tab read the definition is refused (the error
  callout says so; Discard reads it again). A refusal under a field
  selects the sub-tab that shows it. Close with unsaved changes asks
  first. Readers see everything without Save, Re-import or Create
  pipeline.
  """

  use AlterneraProxyWeb, :live_component

  @behaviour AlterneraProxyWeb.Workbench.Item

  require Logger

  alias AlterneraProxy.Pipelines.ApiDefinitions.Drift
  alias AlterneraProxy.Pipelines.ApiDefinitions.Import
  alias AlterneraProxy.Pipelines.ApiDefinitions.OpenApi
  alias AlterneraProxy.Pipelines.ApiDefinitions.PipelineSeed
  alias AlterneraProxy.Pipelines.Releases
  alias AlterneraProxy.Pipelines.SchemaRegistry
  alias AlterneraProxyWeb.PipelinesLive.ApiDefinitionForm
  alias AlterneraProxyWeb.PipelinesLive.SchemaForm
  alias AlterneraProxyWeb.PipelineWriteAccess
  alias AlterneraProxyWeb.Workbench
  alias AlterneraProxyWeb.Workbench.ApiDefinitionHistoryItem
  alias AlterneraProxyWeb.Workbench.PipelineEditorItem

  @log "[Workbench.ApiDefinitionItem]"

  @views ~w(drift document settings)
  @form_keys ~w(name description namespace hosts_mode reverse_site_id hosts)

  # ---- Keys ------------------------------------------------------------------

  @doc "The key of definition `id`'s tab in `tenant_id`."
  @spec key(String.t(), String.t()) :: String.t()
  def key(tenant_id, id), do: "api-definition:#{tenant_id}:#{id}"

  # ---- Item ------------------------------------------------------------------

  @impl Workbench.Item
  def type, do: "api-definition"

  # An editor: its frame is pinned from the first tab (`Tabs`).
  @impl Workbench.Item
  def pins_frame?, do: true

  @impl Workbench.Item
  def valid_id?(id), do: parse_id(id) != :error

  defp parse_id(id) do
    with [tenant_id, definition_id] <- String.split(id, ":"),
         true <- uuid?(tenant_id) and uuid?(definition_id) do
      {tenant_id, definition_id}
    else
      _other -> :error
    end
  end

  defp uuid?(id), do: match?({:ok, _uuid}, Ecto.UUID.cast(id))

  @impl Workbench.Item
  def load(id, %{current_user: user}) do
    {tenant_id, definition_id} = parse_id(id)

    case ApiDefinitionForm.get(definition_id, tenant_id, user) do
      {:ok, definition} ->
        {:ok, new_state(tenant_id, definition, user)}

      {:error, :not_found} ->
        {:error, "API definition #{definition_id} not found in tenant #{tenant_id}"}

      {:error, error} ->
        {:error,
         "API definition #{definition_id} not readable in tenant #{tenant_id} (#{inspect(error)})"}
    end
  end

  @impl Workbench.Item
  def key(%{tenant_id: tenant_id, definition: definition}), do: key(tenant_id, definition.id)

  @impl Workbench.Item
  def title(%{definition: definition}), do: definition.name

  @impl Workbench.Item
  def heading(%{definition: definition}), do: "API · " <> definition.name

  @impl Workbench.Item
  def request_close(%{state: state}) do
    if dirty?(state), do: {:ask, %{state | close_warning: true}}, else: :close
  end

  @impl Workbench.Item
  def closing?(state), do: state.close_warning

  @impl Workbench.Item
  def deactivate(%{state: state}), do: %{state | close_warning: false}

  # The component's change: the tab's next state and what the Workbench does.
  @impl Workbench.Item
  def handle_info({:api_definition_item, key, state, effects}, %{key: key}, _ctx),
    do: {:ok, state, effects}

  def handle_info(_message, _tab, _ctx), do: :unhandled

  @doc """
  The footer: History, and for writers Save (with Discard while there are
  unsaved changes), or the question Close asks while the tab has unsaved
  changes.
  """
  attr :state, :map, required: true
  attr :target, :string, required: true
  attr :pane, :integer, required: true

  @impl Workbench.Item
  def actions(assigns) do
    # Called as a function with a plain map (`WorkbenchLive`), not as a
    # component: no change tracking to keep.
    assigns =
      Map.merge(assigns, %{
        id_prefix: Workbench.pane_id("wb-api-definition", assigns.pane),
        dirty?: dirty?(assigns.state)
      })

    ~H"""
    <div
      :if={@state.close_warning}
      id={@id_prefix <> "-close-warning"}
      role="alertdialog"
      class="flex flex-wrap items-center gap-2"
    >
      <span id={@id_prefix <> "-close-question"} class="text-sm text-gray-700 dark:text-gray-300">
        Discard your unsaved changes?
      </span>
      <button
        type="button"
        id={@id_prefix <> "-keep-editing"}
        phx-click="keep_editing"
        phx-target={@target}
        class="alternera-btn alternera-btn-secondary w-full sm:w-auto"
      >
        Keep editing
      </button>
      <button
        type="button"
        id={@id_prefix <> "-discard-close"}
        phx-click="discard_and_close"
        phx-target={@target}
        class="alternera-btn alternera-btn-danger w-full sm:w-auto"
      >
        Discard and close
      </button>
    </div>
    <div :if={not @state.close_warning} class="flex flex-wrap items-center gap-2">
      <%!-- The definition's versions in a tab of their own
         (`Workbench.ApiDefinitionHistoryItem`), as the schema editor's
         History opens. --%>
      <button
        :if={AlterneraProxy.Licensing.feature_enabled?(:version_history)}
        type="button"
        id={@id_prefix <> "-history"}
        data-workbench-open={ApiDefinitionHistoryItem.key(@state.tenant_id, @state.definition.id)}
        class="alternera-btn alternera-btn-secondary w-full sm:w-auto"
      >
        <.icon name="hero-clock" class="w-4 h-4 mr-1" /> History
      </button>
      <span
        :if={@dirty?}
        id={@id_prefix <> "-unsaved"}
        class="text-sm text-gray-500 dark:text-gray-300"
      >
        Unsaved changes
      </span>
      <button
        :if={@dirty?}
        type="button"
        id={@id_prefix <> "-discard"}
        phx-click="discard"
        phx-target={@target}
        class="alternera-btn alternera-btn-secondary w-full sm:w-auto"
      >
        Discard
      </button>
      <button
        :if={@state.can_write?}
        type="button"
        id={@id_prefix <> "-save"}
        phx-click="save"
        phx-target={@target}
        class="alternera-btn alternera-btn-primary w-full sm:w-auto"
      >
        Save
      </button>
    </div>
    """
  end

  # ---- State -----------------------------------------------------------------

  # Everything the editor shows, read as `user` in `tenant_id`; `keep` are
  # the view choices a fresh read keeps (the sub-tab, the side, a
  # re-import's outcome).
  defp new_state(tenant_id, definition, user, keep \\ %{}) do
    access = PipelineWriteAccess.check(user, tenant_id)
    params = ApiDefinitionForm.params_of(definition)
    labels = definition.labels || %{}
    document = pretty(definition.document)
    release_control? = Releases.control?(tenant_id)
    side = if release_control?, do: Map.get(keep, :side, :saved), else: :saved

    %{
      tenant_id: tenant_id,
      definition: definition,
      view: Map.get(keep, :view, "drift"),
      side: side,
      release_control?: release_control?,
      report: report(definition, side),
      document: document,
      saved_document: document,
      params: params,
      saved_params: params,
      labels: labels,
      saved_labels: labels,
      new_label: SchemaForm.empty_new_label(),
      field_errors: [],
      error: nil,
      sites: ApiDefinitionForm.sites(tenant_id, user),
      write_access: access,
      can_write?: PipelineWriteAccess.granted?(access),
      reimport: Map.get(keep, :reimport),
      reimport_error: nil,
      close_warning: false
    }
  end

  defp pretty(document), do: Jason.encode!(document, pretty: true)

  # The drift report, or why there is none (`Drift.report/2` logged it).
  defp report(definition, side) do
    case Drift.report(definition, side: side) do
      {:ok, report} ->
        {:ok, report}

      {:error, message} ->
        Logger.warning(
          "#{@log} no drift report of API definition #{definition.id} (#{side}): #{message}"
        )

        {:error, message}
    end
  end

  defp dirty?(state) do
    state.document != state.saved_document or
      Map.take(state.params, @form_keys) != Map.take(state.saved_params, @form_keys) or
      state.labels != state.saved_labels or
      String.trim(state.new_label["key"]) != ""
  end

  # ---- Component -------------------------------------------------------------

  @impl Phoenix.LiveComponent
  def mount(socket) do
    {:ok,
     allow_upload(socket, :openapi,
       # Any file: the import reads JSON or YAML and says when it is
       # neither (`.yaml` has no MIME type the accept filter knows).
       accept: :any,
       max_entries: 1,
       max_file_size: Import.max_text_bytes()
     )}
  end

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    %{tab: tab, current_user: current_user} = assigns

    {:ok,
     socket
     |> assign(:key, tab.key)
     |> assign(:state, tab.state)
     |> assign(:current_user, current_user)
     |> assign(:dom_prefix, Workbench.dom_prefix(assigns[:pane] || 0))}
  end

  @impl Phoenix.LiveComponent
  def handle_event("select_view", %{"tab" => view}, socket) when view in @views,
    do: push_state(socket, %{socket.assigns.state | view: view})

  def handle_event("set_side", %{"side" => side}, socket) when side in ["saved", "live"] do
    state = socket.assigns.state
    side = String.to_existing_atom(side)
    push_state(socket, %{state | side: side, report: report(state.definition, side)})
  end

  def handle_event("refresh", _params, socket) do
    state = socket.assigns.state
    push_state(socket, %{state | report: report(state.definition, state.side)})
  end

  # The Settings form; a change clears the last refusal.
  def handle_event("change", %{"api_definition" => params} = form_params, socket) do
    state = socket.assigns.state

    push_state(socket, %{
      state
      | params: Map.merge(state.params, Map.take(params, @form_keys)),
        labels: SchemaForm.labels_from_params(form_params, state.labels),
        new_label: SchemaForm.new_label_from_params(form_params),
        field_errors: [],
        error: nil
    })
  end

  def handle_event("change", _params, socket), do: {:noreply, socket}

  # The code editor's text (the hook's input on the textarea).
  def handle_event("document_change", %{"document" => text}, socket) do
    state = socket.assigns.state
    push_state(socket, %{state | document: text, field_errors: [], error: nil})
  end

  def handle_event("set_hosts_mode", %{"mode" => mode}, socket) when mode in ["site", "hosts"] do
    state = socket.assigns.state
    push_state(socket, %{state | params: Map.put(state.params, "hosts_mode", mode)})
  end

  def handle_event("add_label", _params, socket) do
    state = socket.assigns.state

    case String.trim(state.new_label["key"]) do
      "" ->
        {:noreply, socket}

      _key ->
        push_state(socket, %{
          state
          | labels: SchemaForm.put_label(state.labels, state.new_label),
            new_label: SchemaForm.empty_new_label()
        })
    end
  end

  def handle_event("remove_label", %{"key" => key}, socket) do
    state = socket.assigns.state
    push_state(socket, %{state | labels: Map.delete(state.labels, key)})
  end

  # Enter in a Settings field submits its form.
  def handle_event("save", %{"api_definition" => _params} = form_params, socket) do
    {:noreply, socket} = handle_event("change", form_params, socket)
    with_write(socket, "save an API definition", &save(&1, socket.assigns.state))
  end

  def handle_event("save", _params, socket),
    do: with_write(socket, "save an API definition", &save(&1, socket.assigns.state))

  # Discard reads the definition as it is saved now, which may be a save
  # made elsewhere since the tab opened.
  def handle_event("discard", _params, socket) do
    %{state: state, current_user: user} = socket.assigns

    case ApiDefinitionForm.get(state.definition.id, state.tenant_id, user) do
      {:ok, definition} ->
        push_state(socket, new_state(state.tenant_id, definition, user, keep(state)))

      {:error, error} ->
        Logger.error(
          "#{@log} API definition #{state.definition.id} of tenant #{state.tenant_id} not " <>
            "reloaded: #{inspect(error)}"
        )

        push_state(socket, %{
          state
          | document: state.saved_document,
            params: state.saved_params,
            labels: state.saved_labels,
            new_label: SchemaForm.empty_new_label(),
            field_errors: [],
            error:
              "The saved definition could not be read again; this shows it as the tab opened it."
        })
    end
  end

  def handle_event("keep_editing", _params, socket),
    do: push_state(socket, %{socket.assigns.state | close_warning: false})

  def handle_event("discard_and_close", _params, socket),
    do: push_state(socket, socket.assigns.state, [:close])

  # A not-implemented operation's Create pipeline: a new pipeline editor
  # seeded for it, as a tab after this one.
  def handle_event("create_pipeline", %{"operation" => operation_key}, socket) do
    state = socket.assigns.state

    with_write(socket, "create pipelines", fn socket ->
      case find_operation(state.report, operation_key) do
        nil ->
          Logger.warning(
            "#{@log} no operation #{inspect(operation_key)} in the report of API definition " <>
              "#{state.definition.id} to create a pipeline for"
          )

          {:noreply, socket}

        operation ->
          seed = PipelineSeed.seed_value(to_string(state.definition.id), operation)
          key = PipelineEditorItem.new_key(%{"from_operation" => seed})
          send(self(), {:workbench_open, key, state.tenant_id})
          {:noreply, socket}
      end
    end)
  end

  # A pipeline of a chain, or an undocumented one: its editor, which
  # decides what the user may do there.
  def handle_event("open_pipeline", %{"id" => id}, socket) do
    case Ecto.UUID.cast(id) do
      {:ok, id} ->
        send(
          self(),
          {:workbench_open, PipelineEditorItem.edit_key(id, %{}), socket.assigns.state.tenant_id}
        )

      :error ->
        Logger.warning("#{@log} open_pipeline with no pipeline id: #{inspect(id)}")
    end

    {:noreply, socket}
  end

  # The re-import form: its upload needs a change event.
  def handle_event("reimport_validate", _params, socket), do: {:noreply, socket}

  def handle_event("reimport", _params, socket) do
    with_write(socket, "re-import an API definition", &reimport/1)
  end

  def handle_event("download", _params, socket) do
    state = socket.assigns.state
    definition = state.definition
    lookup = SchemaRegistry.snapshot(state.tenant_id, :newest)
    {document, missing} = OpenApi.merge(definition.document, definition.namespace, lookup)

    case Jason.encode(document, pretty: true) do
      {:ok, json} ->
        socket =
          push_event(socket, "download", %{
            filename: file_name(definition.name),
            content: Base.encode64(json),
            content_type: "application/json"
          })

        effects =
          if missing == [],
            do: [],
            else: [
              {:notify, :warning,
               "Schemas not found, left as registry references: " <> Enum.join(missing, ", ")}
            ]

        push_state(socket, state, effects)

      {:error, error} ->
        Logger.error(
          "#{@log} API definition #{definition.id} not written out for download: #{inspect(error)}"
        )

        push_state(socket, state, [{:notify, :error, "The document could not be written out."}])
    end
  end

  def handle_event(event, params, socket) do
    Logger.warning(
      "#{@log} Ignoring #{inspect(event)} (#{inspect(params)}): the API definition tab does " <>
        "not offer it"
    )

    {:noreply, socket}
  end

  # The tab's next state, and what the Workbench does with it.
  defp push_state(socket, state, effects \\ []) do
    send(self(), {:api_definition_item, socket.assigns.key, state, effects})
    {:noreply, assign(socket, :state, state)}
  end

  defp keep(state), do: Map.take(state, [:view, :side, :reimport])

  defp with_write(socket, action, fun) do
    %{state: state, current_user: user} = socket.assigns
    access = PipelineWriteAccess.check(user, state.tenant_id)

    if PipelineWriteAccess.granted?(access) do
      fun.(socket)
    else
      PipelineWriteAccess.log_refusal(
        "ApiDefinitionItem #{action}",
        user,
        state.tenant_id,
        access
      )

      push_state(socket, state, [
        {:notify, :error, PipelineWriteAccess.refusal_message(access, action)}
      ])
    end
  end

  defp find_operation({:ok, report}, key),
    do: Enum.find_value(report.operations, &(&1.operation.key == key && &1.operation))

  defp find_operation(_report, _key), do: nil

  defp file_name(name) do
    slug =
      name
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]+/, "-")
      |> String.trim("-")

    if(slug == "", do: "api", else: slug) <> ".openapi.json"
  end

  # ---- Save ----

  defp save(socket, state) do
    %{current_user: user} = socket.assigns
    # A pair typed into the new row and not yet added goes with the save.
    labels = SchemaForm.put_label(state.labels, state.new_label)

    case Jason.decode(state.document) do
      {:ok, %{} = document} ->
        attrs =
          state.params
          |> ApiDefinitionForm.attrs(labels)
          |> Map.put(:document, document)

        case ApiDefinitionForm.update(
               state.definition,
               attrs,
               state.tenant_id,
               user,
               "ApiDefinitionItem"
             ) do
          {:ok, definition} ->
            fresh = new_state(state.tenant_id, definition, user, keep(state))

            push_state(socket, fresh, [
              {:notify, :success, "API definition #{definition.name} saved"}
            ])

          {:error, field_errors, other} ->
            push_state(socket, %{
              state
              | labels: labels,
                new_label: SchemaForm.empty_new_label(),
                field_errors: field_errors,
                error: other,
                view: view_of_errors(field_errors, state.view)
            })
        end

      {:ok, _other} ->
        document_refused(socket, state, "must be a JSON object")

      {:error, %Jason.DecodeError{} = error} ->
        document_refused(socket, state, "is not JSON: " <> Exception.message(error))
    end
  end

  defp document_refused(socket, state, message) do
    Logger.warning(
      "#{@log} API definition #{state.definition.id} of tenant #{state.tenant_id} not saved: " <>
        "its document #{message}"
    )

    push_state(socket, %{
      state
      | field_errors: [document: {message, []}],
        error: nil,
        view: "document"
    })
  end

  # A refusal under a field shows the sub-tab that holds the field.
  defp view_of_errors(field_errors, view) do
    cond do
      Keyword.has_key?(field_errors, :document) -> "document"
      field_errors != [] -> "settings"
      true -> view
    end
  end

  # ---- Re-import ----

  defp reimport(socket) do
    %{state: state, current_user: user} = socket.assigns

    case read_upload(socket) do
      {:ok, text} ->
        case Import.run(state.tenant_id, user, text, {:existing, state.definition}) do
          {:ok, result} ->
            keep = state |> keep() |> Map.merge(%{view: "document", reimport: result})
            fresh = new_state(state.tenant_id, result.definition, user, keep)

            push_state(socket, fresh, [
              {:notify, :success, "API definition #{result.definition.name} re-imported"}
            ])

          {:error, messages} ->
            Logger.warning(
              "#{@log} re-import into API definition #{state.definition.id} refused for " <>
                "#{user_id(user)}: #{Enum.join(messages, "; ")}"
            )

            push_state(socket, %{state | reimport_error: Enum.join(messages, " ")})
        end

      {:error, message} ->
        push_state(socket, %{state | reimport_error: message})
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
        {:error, "Choose an OpenAPI file to re-import."}
    end
  end

  defp user_id(%{id: id}), do: id
  defp user_id(_user), do: "nobody"

  # ---- Template helpers --------------------------------------------------------

  defp kind_label(:one_to_one), do: "One-to-one"
  defp kind_label(:covered), do: "Covered"
  defp kind_label(:not_implemented), do: "Not implemented"

  # Colour-blind safe, as `ObservatoryLive.StatusColours`: sky where the
  # two agree, orange where they do not; the words say which.
  defp kind_colour(:one_to_one), do: "sky"
  defp kind_colour(:covered), do: "yellow"
  defp kind_colour(:not_implemented), do: "orange"

  defp kind_title(:one_to_one), do: "A pipeline matches this operation and nothing else"

  defp kind_title(:covered),
    do: "The pipeline that answers it matches more than this operation"

  defp kind_title(:not_implemented), do: "No pipeline answers this operation"

  defp status_label(:same), do: "Same"
  defp status_label(:differs), do: "Differs"
  defp status_label(:definition_only), do: "Only in the definition"
  defp status_label(:pipeline_only), do: "Only in the pipeline"

  defp status_colour(:same), do: "sky"
  defp status_colour(:differs), do: "orange"
  defp status_colour(:definition_only), do: "yellow"
  defp status_colour(:pipeline_only), do: "purple"

  defp method_colour("GET"), do: "sky"
  defp method_colour("POST"), do: "emerald"
  defp method_colour("PUT"), do: "indigo"
  defp method_colour("PATCH"), do: "indigo"
  defp method_colour("DELETE"), do: "fuchsia"
  defp method_colour(_method), do: "gray"

  defp drift_count(report), do: Enum.count(report.operations, & &1.drift?)

  defp operation_dom_id(dom_prefix, index), do: dom_prefix <> "api-definition-op-#{index}"

  # A fact's value: nothing, words, a list of words, or JSON.
  defp short_value(nil), do: nil
  defp short_value(value) when is_binary(value), do: value

  defp short_value(values) when is_list(values) do
    if Enum.all?(values, &is_binary/1), do: Enum.join(values, ", "), else: nil
  end

  defp short_value(_value), do: nil

  defp json_value(value), do: Jason.encode!(value, pretty: true)

  # A field's errors as text, as `<.input>` shows them.
  defp document_messages(field_errors) do
    for {:document, {message, _opts}} <- field_errors, do: message
  end

  # ---- Render ----------------------------------------------------------------

  @impl Phoenix.LiveComponent
  def render(assigns) do
    assigns =
      assign(
        assigns,
        :form,
        to_form(assigns.state.params, as: :api_definition, errors: assigns.state.field_errors)
      )

    ~H"""
    <%!-- data-schema-fill on the Document sub-tab: app.css gives the frame
         all the height it may have, as for a schema, and the column below
         hands what the rows above leave to the code editor. --%>
    <div
      id={Workbench.item_dom_id(@key)}
      data-workbench-item={@key}
      data-schema-fill={@state.view == "document"}
      class="flex min-h-full flex-col gap-3 text-sm"
    >
      <%!-- Download pushes a file to the page; this hook saves it on any
           page, and a page's own hook does not save it twice. --%>
      <div id={@dom_prefix <> "api-definition-download"} phx-hook="Download" hidden></div>

      <div class="flex flex-wrap items-center gap-x-3 gap-y-1 shrink-0">
        <span class="text-gray-500 dark:text-gray-300 tabular-nums">
          revision {@state.definition.revision}
        </span>
        <span class="text-gray-500 dark:text-gray-300">
          namespace <span class="font-mono">{@state.definition.namespace}</span>
        </span>
        <span
          id={@dom_prefix <> "api-definition-hosts-summary"}
          class="text-gray-500 dark:text-gray-300"
        >
          {ApiDefinitionForm.hosts_text(@state.definition, @state.sites)}
        </span>
      </div>

      <.callout
        :if={@state.error}
        id={@dom_prefix <> "api-definition-error"}
        kind={:error}
        size={:sm}
      >
        {@state.error}
      </.callout>

      <.alternera_tabs
        id={@dom_prefix <> "api-definition-tabs"}
        active={@state.view}
        on_change="select_view"
        target={@myself}
        size="sm"
        class="shrink-0"
      >
        <:tab id="drift" label="Drift" />
        <:tab id="document" label="Document" />
        <:tab id="settings" label="Settings" />
      </.alternera_tabs>

      <.drift
        :if={@state.view == "drift"}
        state={@state}
        dom_prefix={@dom_prefix}
        myself={@myself}
      />

      <.document
        :if={@state.view == "document"}
        state={@state}
        dom_prefix={@dom_prefix}
        myself={@myself}
        uploads={@uploads}
      />

      <.form
        :if={@state.view == "settings"}
        for={@form}
        id={@dom_prefix <> "api-definition-settings-form"}
        phx-change="change"
        phx-submit="save"
        phx-target={@myself}
        class="space-y-4"
      >
        <fieldset disabled={not @state.can_write?} class="space-y-4">
          <ApiDefinitionForm.fields
            form={@form}
            sites={@state.sites}
            labels={@state.labels}
            new_label={@state.new_label}
            dom_prefix={@dom_prefix}
            target={@myself}
          />
        </fieldset>
      </.form>
    </div>
    """
  end

  # ---- Drift ----

  attr :state, :map, required: true
  attr :dom_prefix, :string, required: true
  attr :myself, :any, required: true

  defp drift(assigns) do
    ~H"""
    <div id={@dom_prefix <> "api-definition-drift"} class="space-y-3">
      <div class="flex flex-wrap items-center justify-between gap-2">
        <div
          :if={@state.release_control?}
          id={@dom_prefix <> "api-definition-side"}
          role="radiogroup"
          aria-label="What to compare"
          class="alternera-segmented"
        >
          <button
            type="button"
            id={@dom_prefix <> "api-definition-side-saved"}
            role="radio"
            aria-checked={to_string(@state.side == :saved)}
            phx-click="set_side"
            phx-value-side="saved"
            phx-target={@myself}
            title="The saved definition against the saved pipelines"
            class="alternera-segment px-3"
          >
            Candidates
          </button>
          <button
            type="button"
            id={@dom_prefix <> "api-definition-side-live"}
            role="radio"
            aria-checked={to_string(@state.side == :live)}
            phx-click="set_side"
            phx-value-side="live"
            phx-target={@myself}
            title="The released definition against the released pipelines"
            class="alternera-segment px-3"
          >
            Live
          </button>
        </div>
        <span
          :if={match?({:ok, _report}, @state.report)}
          id={@dom_prefix <> "api-definition-drift-summary"}
          class="text-gray-600 dark:text-gray-300"
        >
          {length(elem(@state.report, 1).operations)} operations, {drift_count(elem(@state.report, 1))} with drift<span :if={
            elem(@state.report, 1).side == :live and elem(@state.report, 1).released?
          }>, released revision {elem(@state.report, 1).revision}</span>
        </span>
        <button
          type="button"
          id={@dom_prefix <> "api-definition-refresh"}
          phx-click="refresh"
          phx-target={@myself}
          class="alternera-btn alternera-btn-secondary alternera-btn-xs"
        >
          <.icon name="hero-arrow-path" class="w-3.5 h-3.5 mr-1" /> Refresh
        </button>
      </div>

      <%= case @state.report do %>
        <% {:error, message} -> %>
          <.callout id={@dom_prefix <> "api-definition-drift-error"} kind={:error} size={:sm}>
            The drift report could not be made: {message}
          </.callout>
        <% {:ok, report} -> %>
          <.callout
            :if={report.hosts == []}
            id={@dom_prefix <> "api-definition-no-hosts"}
            kind={:warning}
            size={:sm}
          >
            The definition covers no hosts, so no pipeline is compared with it. Pick a reverse site or list hosts under Settings.
          </.callout>
          <.callout
            :if={report.side == :live and not report.released?}
            id={@dom_prefix <> "api-definition-not-released"}
            kind={:info}
            size={:sm}
          >
            No release holds this definition yet: it was made after the active release. Make a release to compare what is live.
          </.callout>
          <p
            :if={report.request_host}
            class="text-xs text-gray-500 dark:text-gray-300"
          >
            Each operation is tried as a request to <span class="font-mono">{report.request_host}</span>.
          </p>

          <p
            :if={report.operations == [] and not (report.side == :live and not report.released?)}
            id={@dom_prefix <> "api-definition-no-operations"}
            class="text-gray-500 dark:text-gray-300"
          >
            The document has no operations.
          </p>

          <div
            :for={{row, index} <- Enum.with_index(report.operations)}
            id={operation_dom_id(@dom_prefix, index)}
            data-operation={row.operation.key}
            class="alternera-card p-3 space-y-2"
          >
            <div class="flex flex-wrap items-center gap-2">
              <.alternera_badge color={method_colour(row.operation.method)} class="font-mono">
                {row.operation.method}
              </.alternera_badge>
              <span class="font-mono text-gray-900 dark:text-white break-all">
                {row.operation.path}
              </span>
              <span
                :if={row.operation.operation_id || row.operation.summary}
                class="text-xs text-gray-500 dark:text-gray-300"
              >
                {row.operation.operation_id || row.operation.summary}
              </span>
              <span class="flex-1"></span>
              <.alternera_badge
                id={operation_dom_id(@dom_prefix, index) <> "-kind"}
                color={kind_colour(row.link.kind)}
                title={kind_title(row.link.kind)}
              >
                {kind_label(row.link.kind)}
              </.alternera_badge>
              <.alternera_badge
                id={operation_dom_id(@dom_prefix, index) <> "-drift"}
                color={if(row.drift?, do: "orange", else: "sky")}
              >
                {if row.drift?, do: "Drift", else: "In step"}
              </.alternera_badge>
            </div>

            <div :if={row.link.chain != []} class="flex flex-wrap items-center gap-1 text-xs">
              <span class="text-gray-500 dark:text-gray-300">Pipelines</span>
              <%= for {pipeline, position} <- Enum.with_index(row.link.chain) do %>
                <.icon
                  :if={position > 0}
                  name="hero-chevron-right"
                  class="w-3 h-3 text-gray-400"
                />
                <button
                  type="button"
                  id={operation_dom_id(@dom_prefix, index) <> "-pipeline-#{position}"}
                  phx-click="open_pipeline"
                  phx-value-id={pipeline.id}
                  phx-target={@myself}
                  title={
                    if row.link.endpoint && pipeline.id == row.link.endpoint.id,
                      do: "The endpoint: its Implementation answers",
                      else: "Continues to the next pipeline"
                  }
                  class="text-blue-700 dark:text-blue-300 hover:underline"
                >
                  {pipeline.name}
                </button>
              <% end %>
            </div>

            <ul
              :if={row.link.reasons != []}
              id={operation_dom_id(@dom_prefix, index) <> "-reasons"}
              class="list-disc pl-5 text-xs text-gray-600 dark:text-gray-300"
            >
              <li :for={reason <- row.link.reasons}>{reason}</li>
            </ul>

            <div
              :if={row.link.kind == :not_implemented}
              class="flex flex-wrap items-center gap-2 text-xs"
            >
              <span class="text-gray-600 dark:text-gray-300">
                No pipeline answers it.
              </span>
              <button
                :if={@state.can_write?}
                type="button"
                id={operation_dom_id(@dom_prefix, index) <> "-create-pipeline"}
                phx-click="create_pipeline"
                phx-value-operation={row.operation.key}
                phx-target={@myself}
                class="alternera-btn alternera-btn-primary alternera-btn-xs"
              >
                <.icon name="hero-plus" class="w-3 h-3 mr-1" /> Create pipeline
              </button>
            </div>

            <div :if={row.facts != []} class="overflow-x-auto">
              <table
                id={operation_dom_id(@dom_prefix, index) <> "-facts"}
                class="alternera-table alternera-table-compact text-xs"
              >
                <thead>
                  <tr>
                    <th>Fact</th>
                    <th>Status</th>
                    <th>Definition</th>
                    <th>Pipeline</th>
                  </tr>
                </thead>
                <tbody>
                  <tr :for={fact <- row.facts} data-fact={fact.fact}>
                    <td class="whitespace-nowrap align-top">{fact.label}</td>
                    <td class="align-top">
                      <.alternera_badge color={status_colour(fact.status)} class="whitespace-nowrap">
                        {status_label(fact.status)}
                      </.alternera_badge>
                    </td>
                    <td class="align-top"><.fact_value value={fact.definition} /></td>
                    <td class="align-top">
                      <.fact_value value={fact.pipeline} />
                      <p :if={fact.note} class="mt-1 text-gray-500 dark:text-gray-300">
                        {fact.note}
                      </p>
                    </td>
                  </tr>
                </tbody>
              </table>
            </div>
          </div>

          <section
            :if={report.undocumented != []}
            id={@dom_prefix <> "api-definition-undocumented"}
            class="space-y-1"
          >
            <h3 class="text-sm font-medium text-gray-700 dark:text-gray-300">
              Pipelines the definition does not describe
            </h3>
            <p class="text-xs text-gray-500 dark:text-gray-300">
              Under the definition's hosts, but no operation reaches them.
            </p>
            <ul class="space-y-0.5 text-xs">
              <li :for={pipeline <- report.undocumented}>
                <button
                  type="button"
                  id={@dom_prefix <> "api-definition-undocumented-#{pipeline.id}"}
                  phx-click="open_pipeline"
                  phx-value-id={pipeline.id}
                  phx-target={@myself}
                  class="text-blue-700 dark:text-blue-300 hover:underline"
                >
                  {pipeline.name}
                </button>
              </li>
            </ul>
          </section>
      <% end %>
    </div>
    """
  end

  attr :value, :any, required: true

  defp fact_value(assigns) do
    # An empty list says nothing either: no path parameters.
    value = if assigns.value == [], do: nil, else: assigns.value
    assigns = assign(assigns, value: value, short: short_value(value))

    ~H"""
    <%= cond do %>
      <% is_nil(@value) -> %>
        <span class="text-gray-400 dark:text-gray-500">none</span>
      <% @short -> %>
        <span class="font-mono break-all">{@short}</span>
      <% true -> %>
        <pre class="max-h-40 overflow-auto font-mono text-[11px] whitespace-pre-wrap break-all">{json_value(@value)}</pre>
    <% end %>
    """
  end

  # ---- Document ----

  attr :state, :map, required: true
  attr :dom_prefix, :string, required: true
  attr :myself, :any, required: true
  attr :uploads, :map, required: true

  defp document(assigns) do
    ~H"""
    <div id={@dom_prefix <> "api-definition-document"} class="flex flex-1 flex-col gap-3">
      <div class="flex flex-wrap items-center gap-2 shrink-0">
        <.form
          :if={@state.can_write?}
          for={%{}}
          as={:reimport}
          id={@dom_prefix <> "api-definition-reimport-form"}
          phx-change="reimport_validate"
          phx-submit="reimport"
          phx-target={@myself}
          class="flex flex-wrap items-center gap-2"
        >
          <label for={@uploads.openapi.ref} class="text-gray-600 dark:text-gray-300">
            Re-import from
          </label>
          <.live_file_input upload={@uploads.openapi} class="text-xs" />
          <button
            type="submit"
            id={@dom_prefix <> "api-definition-reimport"}
            data-confirm={
              if @state.document != @state.saved_document,
                do: "Re-import replaces the document; your unsaved edits to it are lost."
            }
            class="alternera-btn alternera-btn-secondary alternera-btn-xs"
          >
            <.icon name="hero-arrow-up-tray" class="w-3.5 h-3.5 mr-1" /> Re-import
          </button>
        </.form>
        <span class="flex-1"></span>
        <button
          type="button"
          id={@dom_prefix <> "api-definition-download-button"}
          phx-click="download"
          phx-target={@myself}
          title="The saved document, its schemas written back under components.schemas"
          class="alternera-btn alternera-btn-secondary alternera-btn-xs"
        >
          <.icon name="hero-arrow-down-tray" class="w-3.5 h-3.5 mr-1" /> Download
        </button>
      </div>

      <.callout
        :if={@state.reimport_error}
        id={@dom_prefix <> "api-definition-reimport-error"}
        kind={:error}
        size={:sm}
      >
        {@state.reimport_error}
      </.callout>

      <.callout
        :if={@state.reimport}
        id={@dom_prefix <> "api-definition-reimport-result"}
        kind={if(@state.reimport.dropped == [], do: :success, else: :warning)}
        size={:sm}
      >
        <:title>Re-imported</:title>
        <ApiDefinitionForm.import_summary
          id={@dom_prefix <> "api-definition-reimport-summary"}
          result={@state.reimport}
        />
      </.callout>

      <.form
        for={%{}}
        as={:document_form}
        id={@dom_prefix <> "api-definition-document-form"}
        phx-change="document_change"
        phx-submit="save"
        phx-target={@myself}
        class="flex flex-1 flex-col"
      >
        <div class="flex items-center justify-between">
          <label
            id={@dom_prefix <> "api-definition-document-label"}
            for={@dom_prefix <> "api-definition-document-text"}
            class="block text-sm font-medium text-gray-700 dark:text-gray-200"
          >
            OpenAPI document
          </label>
          <button
            :if={@state.can_write?}
            type="button"
            id={@dom_prefix <> "api-definition-document-format"}
            phx-click={
              JS.dispatch("code-editor:format",
                to: "#" <> @dom_prefix <> "api-definition-document-text"
              )
            }
            title="Format the document"
            class="text-xs px-2 py-0.5 text-blue-600 dark:text-blue-400 hover:text-blue-800 dark:hover:text-blue-300 hover:bg-blue-50 dark:hover:bg-blue-900/20 rounded transition-colors"
          >
            <.icon name="hero-sparkles" class="w-3 h-3 inline mr-1" /> Format
          </button>
        </div>
        <p class="text-xs text-gray-500 dark:text-gray-300">
          Schemas are referred to as <code class="font-mono">{"registry:<name>"}</code>; Download writes them back as components.
        </p>
        <div
          id={@dom_prefix <> "api-definition-document-cm"}
          class="mt-2 min-h-64 flex-1 basis-0"
          phx-update="ignore"
        >
        </div>
        <textarea
          id={@dom_prefix <> "api-definition-document-text"}
          name="document"
          rows="20"
          spellcheck="false"
          phx-hook="LuaEditor"
          data-language="json"
          data-editor-parent={@dom_prefix <> "api-definition-document-cm"}
          data-editor-src={~p"/assets/js/lua_editor.js"}
          data-labelled-by={@dom_prefix <> "api-definition-document-label"}
          data-read-only={to_string(not @state.can_write?)}
          data-format-error={@dom_prefix <> "api-definition-document-format-error"}
          data-fill="true"
          class={[
            "alternera-input mt-2 block w-full font-mono text-xs",
            document_messages(@state.field_errors) != [] && "alternera-input-error"
          ]}
        >{Phoenix.HTML.Form.normalize_value("textarea", @state.document)}</textarea>
        <p
          id={@dom_prefix <> "api-definition-document-format-error"}
          hidden
          class="mt-1 text-xs text-amber-700 dark:text-amber-300"
        >
          Not JSON, so it was left as it is.
        </p>
        <.error :for={message <- document_messages(@state.field_errors)}>{message}</.error>
      </.form>
    </div>
    """
  end
end
