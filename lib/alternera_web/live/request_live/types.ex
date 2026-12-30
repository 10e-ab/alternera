defmodule AlterneraWeb.RequestLive.Types do
  @moduledoc """
  The request types, `/requests/types` and `/requests/types/:id` (plan 072
  phase 3): a tenant admin or a developer defines what a type of request
  asks, in the
  record page's style. The list on the left; the chosen type's name and one
  sentence edited in place, and its questions as rows (label, type,
  required, section, choices) that are edited, added, moved and removed in
  the page. The section is one of the request page's three tabs of
  answers (`Intakes.Form.sections/0`) and decides where the answer shows.
  The questions are saved together as a new version (`Intakes.Types.save/5`):
  requests already started keep the version they were started on. A
  question marked "Changes the decision", and the systems and the data
  that moves when ticked, ask the deciders for a fresh yes when a saved
  version of a request changes them (`IntakeTypeVersion.decision_keys`).

  Copy makes a new type from this one; Archive stops new requests of it.
  Only a tenant admin or a developer reaches the page
  (`SystemsLive.Components.can_build?/3`).
  """

  use AlterneraWeb, :live_view

  require Logger

  import AlterneraWeb.Components.RecordPage

  alias Alternera.ErrorMessage
  alias Alternera.Intakes.Form
  alias Alternera.Intakes.Types
  alias AlterneraWeb.SystemsLive.Components, as: SystemsComponents

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_required}

  @impl true
  def mount(_params, _session, socket) do
    user = socket.assigns.current_user
    tenant_id = user && user.current_tenant_id

    tenant_query =
      if socket.assigns[:tenant_from_url] && tenant_id, do: %{"tenant_id" => tenant_id}, else: %{}

    can_build = SystemsComponents.can_build?(user, tenant_id, socket.assigns[:mount_memberships])

    socket =
      socket
      |> assign(:page_title, "Request types")
      |> assign(:current_scope, user)
      |> assign(:tenant_id, tenant_id)
      |> assign(:tenant_query, tenant_query)
      |> assign(:can_build, can_build)
      |> assign(:types, [])
      |> assign(:type, nil)
      |> assign(:fields, [])
      |> assign(:decides, [])
      |> assign(:dirty, false)
      |> assign(:errors, [])

    if can_build do
      {:ok, load_types(socket)}
    else
      Logger.error(
        "Requests: request types refused for user #{user && user.id}: neither a tenant admin nor a developer"
      )

      {:ok,
       socket
       |> put_flash(:error, "Only a tenant admin or a developer can change request types.")
       |> push_navigate(to: SystemsComponents.href(tenant_query, "/work"))}
    end
  end

  @impl true
  def handle_params(%{"id" => id}, _uri, socket), do: {:noreply, open(socket, id)}

  def handle_params(_params, _uri, socket) do
    case socket.assigns.types do
      [first | _] -> {:noreply, open(socket, first.id)}
      [] -> {:noreply, socket}
    end
  end

  defp load_types(socket) do
    case Types.list(socket.assigns.tenant_id, socket.assigns.current_user, include_archived: true) do
      {:ok, types} ->
        assign(socket, :types, types)

      {:error, error} ->
        Logger.error("Requests: failed to list request types: #{inspect(error)}")
        put_flash(socket, :error, "The request types could not be read.")
    end
  end

  defp open(socket, id) do
    case Enum.find(socket.assigns.types, &(&1.id == id)) do
      nil ->
        socket

      type ->
        {fields, decides} =
          case Types.current_version(type, socket.assigns.current_user) do
            {:ok, nil} ->
              {[], ["_systems", "_data_rows"]}

            {:ok, version} ->
              {version.fields, version.decision_keys}

            {:error, error} ->
              Logger.error("Requests: failed to read the fields of #{type.id}: #{inspect(error)}")
              {[], []}
          end

        assign(socket,
          type: type,
          fields: fields,
          decides: decides,
          dirty: false,
          errors: [],
          page_title: type.name
        )
    end
  end

  @impl true
  def handle_event(event, params, socket) do
    if socket.assigns.can_build do
      edit(event, params, socket)
    else
      Logger.error("Requests: #{event} refused for user #{socket.assigns.current_user.id}")

      {:noreply,
       put_flash(socket, :error, "Only a tenant admin or a developer can change request types.")}
    end
  end

  defp edit("inline_save", %{"field" => field, "value" => value}, socket)
       when field in ["name", "description"] do
    type = socket.assigns.type
    attrs = %{String.to_existing_atom(field) => String.trim(value)}

    case Types.save(type, socket.assigns.current_user, attrs, nil) do
      {:ok, _type, _version} ->
        {:noreply, socket |> load_types() |> open(type.id) |> saved()}

      {:error, error} ->
        Logger.error("Requests: failed to rename type #{type.id}: #{inspect(error)}")
        {:noreply, put_flash(socket, :error, "Not saved: " <> ErrorMessage.human(error))}
    end
  end

  defp edit("change_fields", %{"fields" => given} = params, socket) do
    fields =
      given
      |> Enum.sort_by(fn {index, _} -> String.to_integer(index) end)
      |> Enum.map(fn {_index, field} -> field_from_form(field) end)

    decides = for {key, "true"} <- params["decides"] || %{}, do: key

    {:noreply, assign(socket, fields: fields, decides: decides, dirty: true)}
  end

  defp edit("add_field", _params, socket) do
    n = length(socket.assigns.fields) + 1

    field = %{
      "key" => "question_#{n}",
      "label" => "New question",
      "type" => "short_text",
      "section" => Form.tab_name("technical")
    }

    {:noreply, assign(socket, fields: socket.assigns.fields ++ [field], dirty: true)}
  end

  defp edit("remove_field", %{"index" => index}, socket),
    do:
      {:noreply,
       assign(socket,
         fields: List.delete_at(socket.assigns.fields, String.to_integer(index)),
         dirty: true
       )}

  defp edit("move_field", %{"index" => index, "by" => by}, socket) do
    index = String.to_integer(index)
    to = index + String.to_integer(by)
    fields = socket.assigns.fields

    if to < 0 or to >= length(fields) do
      {:noreply, socket}
    else
      {field, rest} = List.pop_at(fields, index)
      {:noreply, assign(socket, fields: List.insert_at(rest, to, field), dirty: true)}
    end
  end

  defp edit("discard", _params, socket), do: {:noreply, open(socket, socket.assigns.type.id)}

  defp edit("save_fields", _params, socket) do
    %{type: type, fields: fields, decides: decides, current_user: user} = socket.assigns
    keys = MapSet.new(fields, & &1["key"])

    decides =
      Enum.filter(decides, &(&1 in ["_systems", "_data_rows"] or MapSet.member?(keys, &1)))

    with {:ok, fields} <- Form.normalize(fields),
         {:ok, _type, _version} <- Types.save(type, user, %{decision_keys: decides}, fields) do
      {:noreply,
       socket
       |> load_types()
       |> open(type.id)
       |> put_flash(:info, "Saved. New requests ask these questions.")}
    else
      {:error, messages} when is_list(messages) ->
        Logger.error("Requests: fields of #{type.id} refused: #{inspect(messages)}")
        {:noreply, assign(socket, :errors, messages)}

      {:error, error} ->
        Logger.error("Requests: failed to save the fields of #{type.id}: #{inspect(error)}")
        {:noreply, assign(socket, :errors, [ErrorMessage.human(error)])}
    end
  end

  defp edit("new_type", _params, socket) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns
    n = length(socket.assigns.types) + 1
    attrs = %{name: "New request type", key: "request-type-#{n}", description: nil}

    fields = [
      %{
        "key" => "what_is_needed",
        "label" => "What is needed",
        "type" => "long_text",
        "required" => true,
        "section" => Form.tab_name("request")
      }
    ]

    case Types.create(tenant_id, user, attrs, fields) do
      {:ok, type} ->
        {:noreply,
         socket
         |> load_types()
         |> push_patch(
           to: SystemsComponents.href(socket.assigns.tenant_query, "/requests/types/#{type.id}")
         )}

      {:error, error} ->
        Logger.error("Requests: failed to add a request type: #{inspect(error)}")
        {:noreply, put_flash(socket, :error, "Not added: " <> ErrorMessage.human(error))}
    end
  end

  defp edit("copy_type", _params, socket) do
    type = socket.assigns.type

    case Types.copy(type, socket.assigns.current_user, %{}) do
      {:ok, copy} ->
        {:noreply,
         socket
         |> load_types()
         |> push_patch(
           to: SystemsComponents.href(socket.assigns.tenant_query, "/requests/types/#{copy.id}")
         )}

      {:error, error} ->
        Logger.error("Requests: failed to copy type #{type.id}: #{inspect(error)}")
        {:noreply, put_flash(socket, :error, "Not copied: " <> ErrorMessage.human(error))}
    end
  end

  defp edit("archive_type", _params, socket) do
    type = socket.assigns.type
    action = if type.archived_at, do: &Types.restore/2, else: &Types.archive/2

    case action.(type, socket.assigns.current_user) do
      {:ok, _type} ->
        {:noreply, socket |> load_types() |> open(type.id) |> saved()}

      {:error, error} ->
        Logger.error("Requests: failed to archive or restore type #{type.id}: #{inspect(error)}")
        {:noreply, put_flash(socket, :error, "Not changed: " <> ErrorMessage.human(error))}
    end
  end

  # The page's sections by the tab names a request shows; The request is
  # the What is asked part.
  defp section_label("request", name), do: "#{name} (What is asked)"
  defp section_label(_tab, name), do: name

  defp field_from_form(field) do
    options =
      (field["options"] || "")
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    %{
      "key" => field["key"],
      "label" => field["label"],
      "type" => field["type"],
      "help" => field["help"],
      "section" => field["section"],
      "required" => field["required"] == "true",
      "options" => options
    }
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      page={:settings}
      flash={@flash}
      current_scope={@current_scope}
      current_user={@current_user}
      user_tenants={@user_tenants}
      environment_picker={assigns[:environment_picker]}
      default_tenant_id={@default_tenant_id}
      static_changed?={@static_changed?}
      alerts_count={assigns[:alerts_count]}
      current_uri={SystemsComponents.href(@tenant_query, "/requests/types")}
      active_section={:specs}
    >
      <:heading
        :let={crumbs}
        crumbs={
          [
            {"Specs", SystemsComponents.href(@tenant_query, "/specs")},
            {"Requests", SystemsComponents.href(@tenant_query, "/work")}
          ] ++
            if(@type, do: [{"Request types", nil}], else: [])
        }
      >
        <%!-- "Request types" is words only: their list is on this page.
             The id carries the type: the title and the sentence are kept by
             the browser while they are edited (`phx-update="ignore"`), so a
             patch to another type must replace them, not keep them. --%>
        <.page_heading
          id={if @type, do: "request-type-title-#{@type.id}", else: "request-types"}
          title={if @type, do: @type.name, else: "Request types"}
          crumbs={crumbs}
          editable={@type != nil}
        >
          <.help_link topic={:request_types} />
        </.page_heading>
      </:heading>
      <:lede :if={@type}>
        <.page_lede
          id={"request-type-title-#{@type.id}"}
          text={@type.description}
          editable
          placeholder="Say in one sentence when to use this type."
        />
      </:lede>
      <:actions :if={@type}>
        <.saved_mark id={"request-type-title-#{@type.id}-saved"} />
        <.actions_menu id="request-type-actions" palette_scope="Request type">
          <:group>
            <button
              type="button"
              id="copy-request-type"
              class="alternera-menu-item"
              phx-click="copy_type"
            >Copy</button>
            <button
              type="button"
              id="archive-request-type"
              class="alternera-menu-item"
              phx-click="archive_type"
            >
              {if @type.archived_at, do: "Use again", else: "Archive"}
            </button>
          </:group>
        </.actions_menu>
      </:actions>
      <div class="alternera-page" id="request-types-page">
        <div class="alternera-request-types">
          <nav class="alternera-card p-2" aria-label="Request types" id="request-type-list">
            <.link
              :for={type <- @types}
              id={"request-type-link-#{type.id}"}
              class="alternera-menu-item"
              patch={SystemsComponents.href(@tenant_query, "/requests/types/#{type.id}")}
              aria-current={if @type && @type.id == type.id, do: "page"}
            >
              {type.name}
              <small :if={type.archived_at} class="alternera-page-note">archived</small>
            </.link>
            <button
              type="button"
              id="new-request-type"
              class="alternera-btn alternera-btn-secondary alternera-btn-sm w-full mt-2"
              phx-click="new_type"
            >
              Add a request type
            </button>
          </nav>

          <div :if={@type} id="request-type">
            <div class="alternera-page-meta">
              <span>Version <strong>{@type.current_version}</strong></span>
              <span :if={@type.archived_at} class="alternera-pill alternera-pill-gray">Archived: no new requests</span>
              <span>Requests already started keep the questions they were started with.</span>
            </div>

            <.callout :if={@errors != []} kind={:error} id="request-type-errors" class="mb-3">
              <ul>
                <li :for={message <- @errors}>{message}</li>
              </ul>
            </.callout>

            <form id="request-type-fields" phx-change="change_fields" phx-submit="save_fields">
              <div class="alternera-card" style="overflow-x:auto">
                <table class="alternera-table alternera-table-compact">
                  <thead>
                    <tr>
                      <th>Question</th><th>Answer</th><th>Section</th><th>Choices, one a line</th><th>
                      </th>
                    </tr>
                  </thead>
                  <tbody>
                    <tr
                      :for={{field, index} <- Enum.with_index(@fields)}
                      id={"request-type-field-#{index}"}
                    >
                      <td style="min-width:11rem;width:38%">
                        <input type="hidden" name={"fields[#{index}][key]"} value={field["key"]} />
                        <input
                          name={"fields[#{index}][label]"}
                          value={field["label"]}
                          class="alternera-input-sm w-full"
                          aria-label="Question"
                        />
                        <input
                          name={"fields[#{index}][help]"}
                          value={field["help"]}
                          class="alternera-input-xs w-full mt-1"
                          placeholder="A hint under it"
                          aria-label="Hint"
                        />
                      </td>
                      <td>
                        <select
                          name={"fields[#{index}][type]"}
                          class="alternera-input-sm"
                          aria-label="Kind of answer"
                        >
                          <option
                            :for={type <- Form.types()}
                            value={type}
                            selected={field["type"] == type}
                          >
                            {Form.type_label(type)}
                          </option>
                        </select>
                        <label class="flex items-center gap-1.5 mt-1 text-xs">
                          <input type="hidden" name={"fields[#{index}][required]"} value="false" />
                          <input
                            type="checkbox"
                            class="alternera-check"
                            name={"fields[#{index}][required]"}
                            value="true"
                            checked={field["required"] == true}
                          /> Required
                        </label>
                        <label class="flex items-center gap-1.5 mt-1 text-xs">
                          <input type="hidden" name={"decides[#{field["key"]}]"} value="false" />
                          <input
                            type="checkbox"
                            class="alternera-check"
                            name={"decides[#{field["key"]}]"}
                            value="true"
                            checked={field["key"] in @decides}
                          /> Changes the decision
                        </label>
                      </td>
                      <td>
                        <select
                          name={"fields[#{index}][section]"}
                          id={"request-type-field-#{index}-section"}
                          class="alternera-input-sm w-60"
                          aria-label="Section"
                        >
                          <option
                            :for={{tab, name} <- Form.sections()}
                            value={name}
                            selected={Form.tab(field) == tab}
                          >
                            {section_label(tab, name)}
                          </option>
                        </select>
                      </td>
                      <td>
                        <textarea
                          :if={field["type"] in Form.choice_types()}
                          name={"fields[#{index}][options]"}
                          rows="2"
                          class="alternera-input-sm w-36"
                          aria-label="Choices"
                        >{Enum.join(field["options"] || [], "\n")}</textarea>
                      </td>
                      <td class="text-right whitespace-nowrap">
                        <button
                          type="button"
                          class="alternera-icon-btn"
                          aria-label="Move up"
                          phx-click="move_field"
                          phx-value-index={index}
                          phx-value-by="-1"
                        >
                          <.icon name="hero-arrow-up" class="h-4 w-4" />
                        </button>
                        <button
                          type="button"
                          class="alternera-icon-btn"
                          aria-label="Move down"
                          phx-click="move_field"
                          phx-value-index={index}
                          phx-value-by="1"
                        >
                          <.icon name="hero-arrow-down" class="h-4 w-4" />
                        </button>
                        <button
                          type="button"
                          class="alternera-icon-btn"
                          aria-label="Remove this question"
                          phx-click="remove_field"
                          phx-value-index={index}
                        >
                          <.icon name="hero-x-mark" class="h-4 w-4" />
                        </button>
                      </td>
                    </tr>
                  </tbody>
                </table>
              </div>
              <fieldset class="alternera-card p-4 mt-3" id="request-type-decides">
                <legend class="sr-only">What changes the decision</legend>
                <p class="text-sm mb-2">
                  <b>Changes the decision.</b>
                  <span class="alternera-page-note">
                    When a saved version of a request changes one of these, whoever decides about its systems is asked for a fresh yes, and a release built against it waits for that yes. Any other change only tells the builder.
                  </span>
                </p>
                <div class="flex flex-wrap gap-4 text-sm">
                  <label
                    :for={
                      {key, label} <- [{"_systems", "Systems"}, {"_data_rows", "Data that moves"}]
                    }
                    class="inline-flex items-center gap-1.5"
                  >
                    <input type="hidden" name={"decides[#{key}]"} value="false" />
                    <input
                      type="checkbox"
                      class="alternera-check"
                      name={"decides[#{key}]"}
                      value="true"
                      checked={key in @decides}
                      id={"request-type-decides#{key}"}
                    /> {label}
                  </label>
                  <span class="alternera-page-note">and each question ticked "Changes the decision" above</span>
                </div>
              </fieldset>
              <div class="flex items-center gap-2 mt-3">
                <button
                  type="button"
                  id="add-request-field"
                  class="alternera-btn alternera-btn-secondary alternera-btn-sm"
                  phx-click="add_field"
                >
                  Add a question
                </button>
                <span class="grow"></span>
                <button
                  :if={@dirty}
                  type="button"
                  id="discard-request-fields"
                  class="alternera-btn alternera-btn-danger-outline alternera-btn-sm"
                  phx-click="discard"
                >
                  Discard
                </button>
                <button
                  type="submit"
                  id="save-request-fields"
                  class="alternera-btn alternera-btn-primary alternera-btn-sm"
                  disabled={not @dirty}
                >
                  Save as version {@type.current_version + 1}
                </button>
              </div>
            </form>
          </div>
        </div>
      </div>
    </Layouts.app>
    """
  end
end
