defmodule AlterneraWeb.Live.Components.FilesPanel do
  @moduledoc """
  The Documents tab of a request, a system and a person (plan 072 phase 4,
  `intake-page.html`): every document the subject shows
  (`Conversations.Threads.documents/3`), newest first, with where it came
  from, when it was added and where else it shows; **Add a file** (or a
  drop on the box under the list), **Write a page**, and on a request
  **Add the brief**, a document that follows the request.

  A file is uploaded as soon as it is picked, at most
  `Document.max_bytes/0` and five at a time. A page opens on its own page
  (`DocumentLive`), where it is written in place.

  Assigns: `id`, `subject`, `tenant_id`, `current_user`, `can_admin`,
  `tenant_query`, and on a request `request` and `system_names` (the
  systems it names, shown under "Also shown on"). Sends the LiveView
  `{:conversation_changed, subject}` after a change.
  """

  use AlterneraWeb, :live_component

  require Logger

  alias Alternera.Conversations.Document
  alias Alternera.Conversations.Threads
  alias Alternera.ErrorMessage
  alias AlterneraWeb.Components.RecordPage
  alias AlterneraWeb.SystemsLive.Components, as: SystemsComponents

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(documents: [], error: nil, request: nil, system_names: [])
     |> allow_upload(:files,
       accept: :any,
       max_entries: 5,
       max_file_size: Document.max_bytes(),
       auto_upload: true,
       progress: &progress/3
     )}
  end

  @impl true
  def update(assigns, socket), do: {:ok, socket |> assign(assigns) |> load()}

  defp load(socket) do
    %{tenant_id: tenant_id, current_user: user, subject: subject} = socket.assigns

    case Threads.documents(tenant_id, user, subject) do
      {:ok, documents} ->
        assign(socket, :documents, documents)

      {:error, error} ->
        Logger.error("Files: failed to read #{inspect(subject)}: #{inspect(error)}")
        assign(socket, :documents, [])
    end
  end

  defp progress(:files, entry, socket) do
    if entry.done? do
      %{tenant_id: tenant_id, current_user: user, subject: subject} = socket.assigns

      result =
        consume_uploaded_entry(socket, entry, fn %{path: path} ->
          case File.read(path) do
            {:ok, data} ->
              {:ok,
               Threads.upload(tenant_id, user, subject, %{
                 name: entry.client_name,
                 media_type: entry.client_type,
                 data: data
               })}

            {:error, reason} ->
              {:ok, {:error, "the upload could not be read (#{reason})"}}
          end
        end)

      case result do
        {:ok, _document} ->
          send(self(), {:conversation_changed, subject})
          {:noreply, socket |> assign(:error, nil) |> load()}

        {:error, error} ->
          Logger.error(
            "Files: failed to keep #{entry.client_name} on #{inspect(subject)}: #{inspect(error)}"
          )

          {:noreply,
           assign(
             socket,
             :error,
             "#{entry.client_name} was not kept: " <> ErrorMessage.human(error)
           )}
      end
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("validate", _params, socket), do: {:noreply, socket}

  def handle_event("cancel", %{"ref" => ref}, socket),
    do: {:noreply, cancel_upload(socket, :files, ref)}

  def handle_event("write_page", _params, socket) do
    %{tenant_id: tenant_id, current_user: user, subject: subject} = socket.assigns

    case Threads.write_page(tenant_id, user, subject, %{name: "New page", body: ""}) do
      {:ok, page} ->
        {:noreply,
         push_navigate(socket,
           to: SystemsComponents.href(socket.assigns.tenant_query, "/documents/#{page.id}")
         )}

      {:error, error} ->
        Logger.error("Files: failed to write a page on #{inspect(subject)}: #{inspect(error)}")
        {:noreply, assign(socket, :error, "No page was added: " <> ErrorMessage.human(error))}
    end
  end

  def handle_event("add_brief", _params, socket) do
    %{tenant_id: tenant_id, current_user: user, request: request} = socket.assigns

    case Threads.add_brief(tenant_id, user, request) do
      {:ok, _document} ->
        send(self(), {:conversation_changed, socket.assigns.subject})
        {:noreply, socket |> assign(:error, nil) |> load()}

      {:error, error} ->
        Logger.error("Files: failed to add the brief of #{request.id}: #{inspect(error)}")

        {:noreply,
         assign(socket, :error, "The brief was not added: " <> ErrorMessage.human(error))}
    end
  end

  def handle_event("delete", %{"document" => id}, socket) do
    with %{} = document <- Enum.find(socket.assigns.documents, &(&1.id == id)),
         :ok <- Threads.delete_document(document, socket.assigns.current_user) do
      send(self(), {:conversation_changed, socket.assigns.subject})
      {:noreply, load(socket)}
    else
      nil ->
        {:noreply, socket}

      {:error, error} ->
        Logger.error("Files: failed to delete document #{id}: #{inspect(error)}")
        {:noreply, assign(socket, :error, "Not deleted: " <> ErrorMessage.human(error))}
    end
  end

  # ---- For the template ---------------------------------------------------

  defp badge(%{kind: :page}), do: "PAGE"
  defp badge(%{kind: :generated}), do: "MD"

  defp badge(%{name: name}) do
    case name |> Path.extname() |> String.trim_leading(".") |> String.upcase() do
      "" -> "FILE"
      ext -> String.slice(ext, 0, 4)
    end
  end

  defp added(%{kind: :generated}), do: "Follows the request"
  defp added(%{inserted_at: at}), do: Calendar.strftime(at, "%-d %b")

  defp shown_on(%{on: %{title: title}}, _names), do: "From " <> title

  defp shown_on(%{intake_id: id}, names) when is_binary(id) and names != [],
    do: Enum.join(names, ", ")

  defp shown_on(%{intake_id: id}, _names) when is_binary(id), do: "This request"
  defp shown_on(_document, _names), do: "Here only"

  defp can_delete?(document, user, can_admin), do: can_admin or document.author_user_id == user.id

  defp size(bytes) when bytes < 1024, do: "#{bytes} B"
  defp size(bytes) when bytes < 1024 * 1024, do: "#{div(bytes, 1024)} KB"
  defp size(bytes), do: "#{Float.round(bytes / (1024 * 1024), 1)} MB"

  defp upload_error(:too_large), do: "is larger than #{div(Document.max_bytes(), 1024 * 1024)} MB"
  defp upload_error(:too_many_files), do: "is one too many: five at a time"
  defp upload_error(error), do: "was refused (#{error})"

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id} class="alternera-files">
      <.callout :if={@error} kind={:error} id={"#{@id}-error"} class="mb-3">{@error}</.callout>
      <%!-- The buttons in a card's head: a column starts with a card, level
           with the columns beside it. --%>
      <div class="alternera-card mb-3.5" id={"#{@id}-head"}>
        <RecordPage.card_head title="Documents">
          <:actions>
            <form
              id={"#{@id}-upload"}
              phx-change="validate"
              phx-target={@myself}
              class="alternera-filebar"
            >
              <label
                class="alternera-btn alternera-btn-secondary alternera-btn-sm cursor-pointer"
                for={@uploads.files.ref}
              >
                Add a file
              </label>
              <.live_file_input upload={@uploads.files} class="sr-only" />
              <button
                type="button"
                id={"#{@id}-write-page"}
                class="alternera-btn alternera-btn-secondary alternera-btn-sm"
                phx-click="write_page"
                phx-target={@myself}
              >
                Write a page
              </button>
              <button
                :if={
                  @request &&
                    not Enum.any?(
                      @documents,
                      &(&1.generated_from == "brief" and &1.intake_id == @request.id)
                    )
                }
                type="button"
                id={"#{@id}-add-brief"}
                class="alternera-btn alternera-btn-secondary alternera-btn-sm"
                phx-click="add_brief"
                phx-target={@myself}
              >
                Add the brief
              </button>
            </form>
          </:actions>
        </RecordPage.card_head>
      </div>

      <div
        :for={entry <- @uploads.files.entries}
        class="alternera-page-note mb-2"
        id={"upload-#{entry.ref}"}
      >
        {entry.client_name}: {entry.progress}%
        <span :for={error <- upload_errors(@uploads.files, entry)} class="alternera-needed">
          {upload_error(error)}
        </span>
        <button
          type="button"
          class="alternera-link-btn"
          phx-click="cancel"
          phx-value-ref={entry.ref}
          phx-target={@myself}
        >
          Cancel
        </button>
      </div>
      <p :for={error <- upload_errors(@uploads.files)} class="alternera-needed text-sm mb-2">
        {upload_error(error)}
      </p>

      <div :if={@documents != []} class="alternera-card" style="overflow-x:auto">
        <table class="alternera-table" id={"#{@id}-table"}>
          <thead>
            <tr>
              <th>Name</th><th>Where it came from</th><th>Added</th><th>Also shown on</th><th></th>
            </tr>
          </thead>
          <tbody>
            <tr :for={document <- @documents} id={"document-#{document.id}"}>
              <td>
                <span class="inline-flex items-center gap-2">
                  <span class="alternera-file-kind" aria-hidden="true">{badge(document)}</span>
                  <%= if document.kind == :file do %>
                    <a
                      class="alternera-row-link"
                      href={
                        SystemsComponents.href(@tenant_query, "/documents/#{document.id}/download")
                      }
                    >
                      {document.name}
                    </a>
                  <% else %>
                    <.link
                      class="alternera-row-link"
                      navigate={SystemsComponents.href(@tenant_query, "/documents/#{document.id}")}
                    >
                      {document.name}
                    </.link>
                  <% end %>
                </span>
                <small :if={document.size} class="block alternera-page-note">{size(document.size)}</small>
              </td>
              <td>{Threads.origin(document)}</td>
              <td>{added(document)}</td>
              <td>{shown_on(document, @system_names)}</td>
              <td class="text-right">
                <button
                  :if={can_delete?(document, @current_user, @can_admin)}
                  type="button"
                  class="alternera-icon-btn"
                  aria-label={"Delete #{document.name}"}
                  phx-click="delete"
                  phx-target={@myself}
                  phx-value-document={document.id}
                  data-confirm={"Delete #{document.name}?"}
                >
                  <.icon name="hero-trash" class="h-4 w-4" />
                </button>
              </td>
            </tr>
          </tbody>
        </table>
      </div>

      <div class="alternera-dropzone" phx-drop-target={@uploads.files.ref} id={"#{@id}-drop"}>
        Drop files here, up to {div(Alternera.Conversations.Document.max_bytes(), 1024 * 1024)} MB each.
      </div>
    </div>
    """
  end
end
