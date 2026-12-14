defmodule AlterneraWeb.Live.Components.ConversationPanel do
  @moduledoc """
  The Conversation tab of a request, a system and a person (plan 072 phase
  4, `intake-page.html` and `system-page.html`): every message the subject
  shows (`Conversations.Threads.messages/3`), oldest first, each with who
  said it, where it came from and when, the request it is on when that is
  not the page's own, and for a request the answers it gave and the
  assistant's suggestions with Apply and Dismiss. Under them a box to add a
  note, a question (on a request) or a mail someone pasted.

  Assigns: `id`, `subject` (`{:intake | :system | :person, id}`),
  `tenant_id`, `current_user`, `can_admin`, `tenant_query`, `label` (how
  the box names the subject: "the ERP"), and on a request `request` (for
  the questions' labels and the answers' sources). After a change it sends
  the LiveView `{:conversation_changed, subject}`, which reloads what it
  shows of it.
  """

  use AlterneraWeb, :live_component

  require Logger

  import AlterneraWeb.Components.RecordPage, only: [initials: 1]

  alias Alternera.Conversations.Threads
  alias Alternera.ErrorMessage
  alias Alternera.Landscape.People
  alias AlterneraWeb.SystemsLive.Components, as: SystemsComponents

  @impl true
  def mount(socket) do
    {:ok, assign(socket, kind: "note", error: nil, messages: [], people: [], request: nil)}
  end

  @impl true
  def update(assigns, socket) do
    socket = socket |> assign(assigns) |> load()
    {:ok, socket}
  end

  defp load(socket) do
    %{tenant_id: tenant_id, current_user: user, subject: subject} = socket.assigns

    messages =
      case Threads.messages(tenant_id, user, subject) do
        {:ok, messages} ->
          messages

        {:error, error} ->
          Logger.error("Conversation: failed to read #{inspect(subject)}: #{inspect(error)}")
          []
      end

    people =
      case People.list(tenant_id, user) do
        {:ok, people} ->
          people

        {:error, error} ->
          Logger.error("Conversation: failed to list people of #{tenant_id}: #{inspect(error)}")
          []
      end

    assign(socket,
      messages: messages,
      people: people,
      mail_address: mail_address(tenant_id, subject, socket.assigns)
    )
  end

  # The address mail about a system or request can be forwarded to (plan
  # 072 phase 8); nil for a person or when the installation receives no mail.
  defp mail_address(tenant_id, {:intake, id}, _assigns),
    do: Alternera.MailAddresses.for_request(tenant_id, %{id: id})

  defp mail_address(tenant_id, {:system, _id}, %{system: %{key: _} = system}),
    do: Alternera.MailAddresses.for_system(tenant_id, system)

  defp mail_address(_tenant_id, _subject, _assigns), do: nil

  @impl true
  def handle_event("kind", %{"kind" => kind}, socket) when kind in ~w(note question mail),
    do: {:noreply, assign(socket, :kind, kind)}

  def handle_event("add", %{"message" => params}, socket) do
    %{tenant_id: tenant_id, current_user: user, subject: subject, kind: kind} = socket.assigns
    attrs = message_attrs(kind, params, socket.assigns.people)

    case Threads.add_message(tenant_id, user, subject, attrs) do
      {:ok, _message} ->
        notify(socket)
        {:noreply, socket |> assign(error: nil, kind: "note") |> load()}

      {:error, error} ->
        Logger.error(
          "Conversation: failed to add a message to #{inspect(subject)}: #{inspect(error)}"
        )

        {:noreply, assign(socket, :error, "Not added: " <> ErrorMessage.human(error))}
    end
  end

  def handle_event("apply", %{"message" => id, "suggestion" => suggestion}, socket),
    do: settle(socket, id, suggestion, &Threads.apply_suggestion/3, "applied")

  def handle_event("dismiss", %{"message" => id, "suggestion" => suggestion}, socket),
    do: settle(socket, id, suggestion, &Threads.dismiss_suggestion/3, "dismissed")

  def handle_event("delete", %{"message" => id}, socket) do
    with %{} = message <- Enum.find(socket.assigns.messages, &(&1.id == id)),
         :ok <- Threads.delete_message(message, socket.assigns.current_user) do
      notify(socket)
      {:noreply, load(socket)}
    else
      nil ->
        {:noreply, socket}

      {:error, error} ->
        Logger.error("Conversation: failed to delete message #{id}: #{inspect(error)}")
        {:noreply, assign(socket, :error, "Not deleted: " <> ErrorMessage.human(error))}
    end
  end

  defp settle(socket, id, suggestion, fun, what) do
    with %{} = message <- Enum.find(socket.assigns.messages, &(&1.id == id)),
         {:ok, _message} <- fun.(message, socket.assigns.current_user, suggestion) do
      notify(socket)
      {:noreply, socket |> assign(:error, nil) |> load()}
    else
      nil ->
        {:noreply, socket}

      {:error, error} ->
        Logger.error(
          "Conversation: suggestion #{suggestion} on #{id} not #{what}: #{inspect(error)}"
        )

        {:noreply, assign(socket, :error, "Not #{what}: " <> ErrorMessage.human(error))}
    end
  end

  defp notify(socket), do: send(self(), {:conversation_changed, socket.assigns.subject})

  defp message_attrs("mail", params, people) do
    from = String.trim(params["from"] || "")
    person = Enum.find(people, &(String.downcase(&1.name) == String.downcase(from)))

    %{
      kind: :mail,
      body: params["body"],
      subject: blank(params["subject"]),
      author_name: if(from == "", do: nil, else: from),
      author_person_id: person && person.id
    }
  end

  defp message_attrs(kind, params, _people),
    do: %{kind: String.to_existing_atom(kind), body: params["body"]}

  defp blank(nil), do: nil
  defp blank(text), do: if(String.trim(text) == "", do: nil, else: String.trim(text))

  # ---- For the template ---------------------------------------------------

  defp kind_label(%{kind: :mail, forwarded_by: by}) when is_binary(by),
    do: "Mail, forwarded by #{by}"

  defp kind_label(%{kind: :mail}), do: "Mail"
  defp kind_label(%{kind: :note}), do: "Note, in Alternera"
  defp kind_label(%{kind: :question}), do: "Question"
  defp kind_label(%{kind: :chat}), do: "Chat"
  defp kind_label(%{kind: :pasted}), do: "Where it started"
  defp kind_label(%{kind: :assistant}), do: "In Alternera"

  defp when_said(at), do: Calendar.strftime(at, "%-d %b, %H:%M")

  defp label_of(nil, key), do: key

  defp label_of(request, key) do
    case Enum.find(AlterneraWeb.RequestLive.Components.fields(request), &(&1["key"] == key)) do
      nil -> key
      field -> field["label"]
    end
  end

  defp value_text(value) when is_list(value), do: Enum.join(value, ", ")
  defp value_text(%{"name" => name}), do: name
  defp value_text(value), do: to_string(value)

  # The answers a message is the source of, on a request.
  defp gave(nil, _message), do: []

  defp gave(request, message) do
    for {key, id} <- request.answer_sources || %{}, id == message.id, do: label_of(request, key)
  end

  defp can_delete?(message, user, can_admin), do: can_admin or message.author_user_id == user.id

  defp can_apply?(nil, _user, _can_admin), do: false

  defp can_apply?(request, user, can_admin),
    do: AlterneraWeb.RequestLive.Components.can_edit?(request, user, can_admin)

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id} class="alternera-conversation">
      <.callout :if={@error} kind={:error} id={"#{@id}-error"} class="mb-3">{@error}</.callout>

      <p :if={@mail_address} class="alternera-mailto" id={"#{@id}-mailto"}>
        Mail about {@label} can be forwarded to
        <code>{@mail_address}</code><.copy_button
          id={"#{@id}-mailto-copy"}
          text={@mail_address}
          title="Copy address"
          size={:sm}
        />. It lands here, and its attachments go to Files.
      </p>

      <p :if={@messages == []} class="alternera-page-note mb-4" id={"#{@id}-empty"}>
        Nothing said yet. Add a note, or paste a mail or chat where this came up.
      </p>

      <article
        :for={message <- @messages}
        id={"message-#{message.id}"}
        class={["alternera-message", message.kind == :assistant && "alternera-message-quiet"]}
      >
        <header class="alternera-message-head">
          <span class="alternera-avatar alternera-avatar-lg" aria-hidden="true">
            {if message.kind == :assistant, do: "AI", else: initials(message.author_name)}
          </span>
          <b>{message.author_name}</b>
          <span class="alternera-pill alternera-pill-gray">{kind_label(message)}</span>
          <.link
            :if={message.on}
            class="alternera-pill alternera-pill-blue"
            style="text-decoration:none"
            navigate={
              SystemsComponents.href(@tenant_query, "/requests/#{message.on.id}", %{
                "tab" => "conversation"
              })
            }
          >
            On: {message.on.title}
          </.link>
          <time class="alternera-message-time" datetime={DateTime.to_iso8601(message.said_at)}>
            {when_said(message.said_at)}
          </time>
        </header>
        <p :if={message.subject} class="alternera-message-sub">{message.subject}</p>
        <p class="alternera-message-body">{message.body}</p>

        <% gave = gave(@request, message) %>
        <footer :if={gave != []} class="alternera-message-foot">
          {if message.kind == :pasted, do: "The request was written from this. It", else: "It"} gave the {if length(
                                                                                                               gave
                                                                                                             ) ==
                                                                                                               1,
                                                                                                             do:
                                                                                                               "answer",
                                                                                                             else:
                                                                                                               "answers"} to {Enum.join(
            gave,
            ", "
          )}.
        </footer>

        <footer
          :for={
            suggestion <-
              if(@request, do: Enum.filter(message.suggestions, &(&1["state"] == "open")), else: [])
          }
          class="alternera-message-foot alternera-suggestion"
          id={"suggestion-#{suggestion["id"]}"}
        >
          <span class="grow">
            <b>Suggested by the assistant:</b>
            set "{label_of(@request, suggestion["answer"])}" to "{value_text(suggestion["value"])}".
            <small :if={suggestion["reason"]} class="block alternera-page-note">{suggestion["reason"]}</small>
          </span>
          <span :if={can_apply?(@request, @current_user, @can_admin)} class="flex gap-2">
            <button
              type="button"
              id={"apply-#{suggestion["id"]}"}
              class="alternera-btn alternera-btn-primary alternera-btn-xs"
              phx-click="apply"
              phx-target={@myself}
              phx-value-message={message.id}
              phx-value-suggestion={suggestion["id"]}
            >
              Apply
            </button>
            <button
              type="button"
              id={"dismiss-#{suggestion["id"]}"}
              class="alternera-btn alternera-btn-secondary alternera-btn-xs"
              phx-click="dismiss"
              phx-target={@myself}
              phx-value-message={message.id}
              phx-value-suggestion={suggestion["id"]}
            >
              Dismiss
            </button>
          </span>
        </footer>
        <p
          :for={
            suggestion <-
              if(@request,
                do:
                  Enum.filter(
                    message.suggestions,
                    &(&1["state"] == "applied" and label_of(@request, &1["answer"]) not in gave)
                  ),
                else: []
              )
          }
          class="alternera-message-sub"
        >
          Applied once: "{label_of(@request, suggestion["answer"])}" was set to "{value_text(
            suggestion["value"]
          )}", and has been changed since.
        </p>

        <div class="alternera-message-actions">
          <AlterneraWeb.Components.AskAssistant.button
            :if={elem(@subject, 0) == :intake and message.kind not in [:assistant]}
            id={"ask-about-#{message.id}"}
            label="What does this change?"
            text={"Read message #{message.id} on the request (intake #{elem(@subject, 1)}) and suggest the answers it changes with suggest_answers. Do not change the request yourself."}
          />
          <button
            :if={can_delete?(message, @current_user, @can_admin)}
            type="button"
            id={"delete-message-#{message.id}"}
            class="alternera-link-btn"
            phx-click="delete"
            phx-target={@myself}
            phx-value-message={message.id}
            data-confirm="Delete this message?"
          >
            Delete
          </button>
        </div>
      </article>

      <form id={"#{@id}-form"} class="alternera-composer" phx-submit="add" phx-target={@myself}>
        <div :if={@kind == "mail"} class="flex flex-wrap gap-2 mb-2">
          <input
            name="message[from]"
            class="alternera-input-sm w-48"
            placeholder="From"
            aria-label="From"
            list={"#{@id}-people"}
          />
          <datalist id={"#{@id}-people"}>
            <option :for={person <- @people} value={person.name} />
          </datalist>
          <input
            name="message[subject]"
            class="alternera-input-sm grow"
            placeholder="Subject"
            aria-label="Subject"
          />
        </div>
        <textarea
          name="message[body]"
          rows="3"
          aria-label="Message"
          placeholder={placeholder(@kind, @label, @subject)}
        ></textarea>
        <div class="alternera-composer-row">
          <div class="alternera-segmented" role="radiogroup" aria-label="What it is">
            <button
              :for={{value, text} <- kinds(@subject)}
              type="button"
              id={"#{@id}-kind-#{value}"}
              class="alternera-segment px-3"
              role="radio"
              aria-checked={to_string(@kind == value)}
              phx-click="kind"
              phx-value-kind={value}
              phx-target={@myself}
            >
              {text}
            </button>
          </div>
          <span class="grow"></span>
          <button
            type="submit"
            id={"#{@id}-add"}
            class="alternera-btn alternera-btn-primary alternera-btn-sm"
          >
            Add
          </button>
        </div>
      </form>
    </div>
    """
  end

  defp kinds({:intake, _}), do: [{"note", "Note"}, {"question", "Question"}, {"mail", "A mail"}]
  defp kinds(_subject), do: [{"note", "Note"}, {"mail", "A mail"}]

  defp placeholder("mail", _label, _subject), do: "Paste the mail's text"
  defp placeholder("question", _label, _subject), do: "A question for the requester"

  defp placeholder(_kind, _label, {:intake, _}),
    do: "Write a note, or a question for the requester"

  defp placeholder(_kind, label, _subject), do: "Write a note about #{label}"
end
