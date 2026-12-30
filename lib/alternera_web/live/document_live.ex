defmodule AlterneraWeb.DocumentLive do
  @moduledoc """
  One document's page, `/documents/:id` (plan 072 phase 4), in the record
  page's shape: crumbs back to the request, system or person it is on, the
  name, where it came from, and its content.

    * A page is written in place: its name and its text, saved as they
      change, any member. The assistant's page is marked drafted until a
      person changes it.
    * A generated document shows what it is drawn from as it is now (a
      request's brief).
    * An uploaded file shows its size and type and downloads.

  Its author or a tenant admin deletes it from the actions menu.
  """

  use AlterneraWeb, :live_view

  require Logger

  import AlterneraWeb.Components.RecordPage

  alias Alternera.Conversations.Threads
  alias Alternera.ErrorMessage
  alias AlterneraWeb.SystemsLive.Components, as: SystemsComponents

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_required}

  @impl true
  def mount(_params, _session, socket) do
    user = socket.assigns.current_user
    tenant_id = user && user.current_tenant_id

    tenant_query =
      if socket.assigns[:tenant_from_url] && tenant_id, do: %{"tenant_id" => tenant_id}, else: %{}

    {:ok,
     socket
     |> assign(:page_title, "File")
     |> assign(:current_scope, user)
     |> assign(:tenant_id, tenant_id)
     |> assign(:tenant_query, tenant_query)
     |> assign(
       :can_admin,
       SystemsComponents.can_admin?(user, tenant_id, socket.assigns[:mount_memberships])
     )
     |> assign(document: nil, text: nil, crumb: nil)}
  end

  @impl true
  def handle_params(%{"id" => id}, _uri, socket), do: {:noreply, load(socket, id)}

  defp load(socket, id) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    case Threads.get_document(tenant_id, user, id) do
      {:ok, %{} = document} ->
        document =
          Ash.load!(document, [:intake, :system, :person], actor: user, tenant: tenant_id)

        text =
          case document.kind do
            :file ->
              nil

            _ ->
              case Threads.text(document, user) do
                {:ok, text} ->
                  text

                {:error, error} ->
                  Logger.error("Documents: failed to draw #{document.id}: #{inspect(error)}")
                  nil
              end
          end

        assign(socket,
          document: document,
          text: text,
          page_title: document.name,
          crumb: crumb(document)
        )

      {:ok, nil} ->
        socket
        |> put_flash(:error, "That file is not there.")
        |> push_navigate(to: SystemsComponents.href(socket.assigns.tenant_query, "/work"))

      {:error, error} ->
        Logger.error("Documents: failed to read #{id}: #{inspect(error)}")

        socket
        |> put_flash(:error, "The file could not be read: " <> ErrorMessage.human(error))
        |> push_navigate(to: SystemsComponents.href(socket.assigns.tenant_query, "/work"))
    end
  end

  defp crumb(%{intake: %{id: id, title: title}}),
    do: {[{"Requests", "/work"}, {title, "/requests/#{id}?tab=documents"}], "Documents"}

  defp crumb(%{system: %{id: id, name: name}}),
    do: {[{"Systems", "/systems"}, {name, "/systems/#{id}?tab=documents"}], "Documents"}

  defp crumb(%{person: %{id: id, name: name}}),
    do: {[{"People", "/people"}, {name, "/people/#{id}?tab=documents"}], "Documents"}

  defp crumb(_document), do: {[{"Specs", "/specs"}], "Documents"}

  @impl true
  def handle_event("inline_save", %{"field" => field, "value" => value}, socket)
      when field in ["name", "body"] do
    document = socket.assigns.document
    attrs = if field == "name", do: %{name: String.trim(value)}, else: %{body: value}

    case Threads.edit_page(document, socket.assigns.current_user, attrs) do
      {:ok, _page} ->
        {:noreply, socket |> load(document.id) |> saved()}

      {:error, error} ->
        Logger.error("Documents: failed to save #{field} of #{document.id}: #{inspect(error)}")
        {:noreply, put_flash(socket, :error, "Not saved: " <> ErrorMessage.human(error))}
    end
  end

  def handle_event("delete", _params, socket) do
    %{document: document, current_user: user} = socket.assigns

    case Threads.delete_document(document, user) do
      :ok ->
        {[_ | _] = items, _} = socket.assigns.crumb
        {_, back} = List.last(items)

        {:noreply,
         socket
         |> put_flash(:info, "#{document.name} was deleted.")
         |> push_navigate(to: SystemsComponents.href(socket.assigns.tenant_query, back))}

      {:error, error} ->
        Logger.error("Documents: failed to delete #{document.id}: #{inspect(error)}")
        {:noreply, put_flash(socket, :error, "Not deleted: " <> ErrorMessage.human(error))}
    end
  end

  defp crumbs({items, last}, tenant_query) do
    Enum.map(items, fn {text, path} -> {text, SystemsComponents.href(tenant_query, path)} end) ++
      [{last, nil}]
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      page={:record}
      flash={@flash}
      current_scope={@current_scope}
      current_user={@current_user}
      user_tenants={@user_tenants}
      environment_picker={assigns[:environment_picker]}
      default_tenant_id={@default_tenant_id}
      static_changed?={@static_changed?}
      alerts_count={assigns[:alerts_count]}
      current_uri={SystemsComponents.href(@tenant_query, "/work")}
      active_section={if(@document && @document.intake_id, do: :specs, else: :systems)}
    >
      <:heading :let={crumbs} :if={@document} crumbs={crumbs(@crumb, @tenant_query)}>
        <.page_heading
          id="document"
          title={@document.name}
          crumbs={crumbs}
          editable={@document.kind == :page}
        >
          <.help_link topic={:documents} />
        </.page_heading>
      </:heading>
      <:lede :if={@document}><.page_lede id="document" text={Threads.origin(@document)} /></:lede>
      <:actions :if={@document}>
        <.saved_mark id="document-saved" />
        <a
          id="document-download"
          class="alternera-btn alternera-btn-secondary alternera-btn-sm"
          href={SystemsComponents.href(@tenant_query, "/documents/#{@document.id}/download")}
        >
          Download
        </a>
        <button
          :if={@can_admin or @document.author_user_id == @current_user.id}
          type="button"
          id="delete-document"
          class="alternera-btn alternera-btn-danger-outline alternera-btn-sm"
          phx-click="delete"
          data-confirm={"Delete #{@document.name}?"}
        >
          Delete
        </button>
      </:actions>
      <div :if={@document} class="alternera-page" id="document-page">
        <div class="alternera-page-meta">
          <span>Added {Calendar.strftime(@document.inserted_at, "%-d %b %Y")}</span>
          <span :if={@document.size}>{@document.size} bytes</span>
          <span :if={@document.media_type && @document.kind == :file}>{@document.media_type}</span>
        </div>

        <section :if={@document.kind == :page} class="alternera-prose" id="document-text">
          <.prose_section
            id="document-body"
            heading="Text"
            field="body"
            value={@text}
            editable={true}
            empty="Nothing written yet: a decision, a note for whoever comes next, an example."
          />
        </section>

        <section :if={@document.kind == :generated} class="alternera-brief" id="document-generated">
          <p class="alternera-page-sub">
            Drawn from the request each time it is opened, so it follows the request.
          </p>
          <.code_block id="document-generated-text" phx-no-format>{@text}</.code_block>
        </section>

        <p :if={@document.kind == :file} class="alternera-page-note" id="document-file">
          Kept as it was uploaded. Download opens it with your own programs.
        </p>
      </div>
    </Layouts.app>
    """
  end
end
