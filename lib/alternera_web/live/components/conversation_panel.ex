defmodule AlterneraWeb.Live.Components.ConversationPanel do
  @moduledoc """
  The Conversation tab of a request, a system and a person (plan 072 phase
  4, `intake-page.html` and `system-page.html`): every message the subject
  shows (`Conversations.Threads.messages/3`), oldest first, each with who
  said it, where it came from and when, the request it is on when that is
  not the page's own, and for a request the answers it gave and the
  assistant's suggestions with Apply and Dismiss. Under them a box to add a
  note, a question (on a request), or what someone else said: who (from
  People), how (on a call, in a meeting, in a chat, by mail) and when, with
  a copy mailed to them so they can correct it (`Threads.record_said/5`). A
  message someone else said shows who recorded it. On a person the list is
  either what they said or what was written about them.

  Assigns: `id`, `subject` (`{:intake | :system | :person, id}`),
  `tenant_id`, `current_user`, `can_admin` (deletes anyone's message, adds
  a person to People), `tenant_query`, `label` (how the box names the
  subject: "the ERP"), and on a request `request` (for the questions'
  labels and the answers' sources) and `can_build` (a tenant admin or a
  developer: applies a suggestion to anyone's request and opens its tasks;
  left out, it is `can_admin`), `can_send_back` (the reader may say that
  what was built does not work: a fourth kind, Doesn't work, whose send
  takes the request back to Build, `Threads.send_back/3`) and `start_text`
  (`%{ref, text}`: that kind chosen with this text in the editor, once per
  `ref`; leaving it sends `:send_back_left`). After a change it sends
  the LiveView `{:conversation_changed, subject}`, which reloads what it
  shows of it.
  """

  use AlterneraWeb, :live_component

  require Logger

  alias Alternera.Conversations.Threads
  alias Alternera.ErrorMessage
  alias Alternera.Intakes.Versions
  alias Alternera.Landscape.People
  alias Alternera.SystemSettings
  alias AlterneraWeb.Components.RecordPage
  alias AlterneraWeb.RequestLive.Builder
  alias AlterneraWeb.Settings.Shared.TimezoneHelpers
  alias AlterneraWeb.SystemsLive.Components, as: SystemsComponents

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       kind: "note",
       how: "call",
       filter: "said",
       values: nil,
       error: nil,
       add_error: nil,
       notice: nil,
       messages: [],
       people: [],
       request: nil,
       can_send_back: false,
       start_text: nil,
       started_with: nil,
       written_before: ""
     )}
  end

  @impl true
  def update(assigns, socket) do
    socket =
      socket
      |> assign(assigns)
      # A host whose builders are more than its admins says so; the others
      # (a person's page) leave it out, and an admin builds everywhere.
      |> then(&assign(&1, :can_build, &1.assigns[:can_build] || &1.assigns[:can_admin] || false))
      |> assign(
        :zone,
        TimezoneHelpers.user_timezone(assigns[:current_user] || socket.assigns[:current_user])
      )
      |> load()

    socket = if socket.assigns.values, do: socket, else: first_time(socket)
    {:ok, socket |> start_with(socket.assigns.start_text) |> leave_kind()}
  end

  # The text of the Next step card's box, taken over: after what was being
  # written here already, which Cancel leaves as it was.
  defp start_with(%{assigns: %{started_with: ref}} = socket, %{ref: ref}), do: socket

  defp start_with(%{assigns: %{can_send_back: true}} = socket, %{ref: ref, text: text}) do
    before = socket.assigns.values["body"] || ""
    body = [before, text] |> Enum.reject(&(String.trim(&1) == "")) |> Enum.join("\n\n")

    socket
    |> assign(kind: "not_working", started_with: ref, add_error: nil, notice: nil)
    |> assign(:written_before, before)
    |> update(:values, &Map.put(&1, "body", body))
    |> push_event("prose-reset", %{id: "#{socket.assigns.id}-body", value: body, focus: true})
  end

  defp start_with(socket, _none), do: socket

  # Confirmed or sent back meanwhile: what was typed stays, as a note.
  defp leave_kind(%{assigns: %{kind: "not_working", can_send_back: false}} = socket),
    do: assign(socket, :kind, "note")

  defp leave_kind(socket), do: socket

  # Once, when the panel first shows: the composer's said-by fields, whether
  # mail goes out (read once: the settings are decrypted on every read),
  # and on a person the list that has something in it.
  defp first_time(socket) do
    filter =
      case socket.assigns.subject do
        {:person, _id} = subject ->
          if Threads.only(socket.assigns.messages, subject, "said") == [] and
               socket.assigns.messages != [],
             do: "about",
             else: "said"

        _subject ->
          socket.assigns.filter
      end

    socket
    |> assign(
      mail_on?: SystemSettings.email_enabled?(),
      may_copy?: Threads.may_copy?(socket.assigns.tenant_id, socket.assigns.current_user),
      filter: filter
    )
    |> then(&assign(&1, :values, fresh(&1)))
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
      saved_versions: saved_versions(socket.assigns[:request], user),
      mail_address: mail_address(tenant_id, subject, socket.assigns)
    )
  end

  # The request's saved versions, to tell an out-of-date suggestion.
  defp saved_versions(%{version: version} = request, user) when version > 0 do
    case Versions.list(request, user) do
      {:ok, %{saved: saved}} ->
        saved

      {:error, error} ->
        Logger.error(
          "Conversation: failed to read the versions of #{request.id}: #{inspect(error)}"
        )

        []
    end
  end

  defp saved_versions(_request, _user), do: []

  # The said-by fields as a new message starts: on a person, them; when,
  # now.
  defp fresh(socket) do
    now = local(DateTime.utc_now(), socket.assigns.zone)

    who =
      case socket.assigns.subject do
        {:person, id} -> Enum.find_value(socket.assigns.people, "", &(&1.id == id && &1.name))
        _subject -> ""
      end

    %{
      "who" => who,
      "day" => Date.to_iso8601(DateTime.to_date(now)),
      "time" => Calendar.strftime(now, "%H:%M"),
      "subject" => "",
      "body" => "",
      "copy" => "true"
    }
  end

  # The address mail about a system or request can be forwarded to (plan
  # 072 phase 8); nil for a person or when the installation receives no mail.
  defp mail_address(tenant_id, {:intake, id}, _assigns),
    do: Alternera.MailAddresses.for_request(tenant_id, %{id: id})

  defp mail_address(tenant_id, {:system, _id}, %{system: %{key: _} = system}),
    do: Alternera.MailAddresses.for_system(tenant_id, system)

  defp mail_address(_tenant_id, _subject, _assigns), do: nil

  @impl true
  def handle_event("kind", %{"kind" => kind}, socket) when kind in ~w(note question said),
    do: {:noreply, assign(socket, :kind, kind)}

  def handle_event("kind", %{"kind" => "not_working"}, socket),
    do:
      {:noreply,
       if(socket.assigns.can_send_back, do: assign(socket, :kind, "not_working"), else: socket)}

  def handle_event("leave_send_back", _params, socket) do
    send(self(), :send_back_left)
    before = socket.assigns.written_before

    {:noreply,
     socket
     |> assign(kind: "note", add_error: nil, written_before: "")
     |> assign(:values, Map.put(fresh(socket), "body", before))
     |> push_event("prose-reset", %{id: "#{socket.assigns.id}-body", value: before})}
  end

  def handle_event("how", %{"how" => how}, socket) when how in ~w(call meeting chat mail),
    do: {:noreply, assign(socket, :how, how)}

  def handle_event("filter", %{"filter" => filter}, socket) when filter in ~w(said about),
    do: {:noreply, assign(socket, :filter, filter)}

  def handle_event("change", %{"message" => params}, socket),
    do: {:noreply, assign(socket, :values, Map.merge(socket.assigns.values, params))}

  def handle_event("add", %{"message" => params}, socket) do
    socket = assign(socket, :values, Map.merge(socket.assigns.values, params))

    case add(socket, socket.assigns.kind, socket.assigns.values) do
      {:ok, message, copy} ->
        notify(socket)

        {:noreply,
         socket
         |> assign(
           error: nil,
           add_error: nil,
           notice: copy_notice(copy, message),
           kind: "note",
           written_before: "",
           filter: filter_for(socket.assigns.subject, message, socket.assigns.filter)
         )
         |> load()
         |> then(&assign(&1, :values, fresh(&1)))
         |> push_event("prose-reset", %{id: "#{socket.assigns.id}-body", value: ""})}

      {:error, error} ->
        Logger.error(
          "Conversation: failed to add a message to #{inspect(socket.assigns.subject)}: #{inspect(error)}"
        )

        {:noreply,
         assign(socket,
           error: nil,
           add_error: "Not added: " <> ErrorMessage.human(error),
           notice: nil
         )}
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

  defp add(socket, "said", values) do
    %{tenant_id: tenant_id, current_user: user, subject: subject, how: how} = socket.assigns

    with {:ok, said_at} <- said_at(values, socket.assigns.zone) do
      Threads.record_said(
        tenant_id,
        user,
        subject,
        %{
          name: values["who"],
          how: String.to_existing_atom(how),
          said_at: said_at,
          body: values["body"],
          subject: if(how == "mail", do: blank(values["subject"])),
          copy: values["copy"] == "true" and copy_to(socket.assigns) != nil
        },
        about: about(socket.assigns),
        reply_to: socket.assigns.mail_address
      )
    end
  end

  defp add(socket, "not_working", values) do
    %{current_user: user, request: request} = socket.assigns

    if blank(values["body"]) == nil do
      {:error, Threads.empty_send_back_text()}
    else
      with {:ok, _moved, message} <- Threads.send_back(request, user, values["body"]),
           do: {:ok, message, :none}
    end
  end

  defp add(socket, kind, values) do
    %{tenant_id: tenant_id, current_user: user, subject: subject} = socket.assigns

    with {:ok, message} <-
           Threads.add_message(tenant_id, user, subject, %{
             kind: String.to_existing_atom(kind),
             body: values["body"]
           }),
         do: {:ok, message, :none}
  end

  # The day and time typed are the member's own (their zone in user
  # settings); kept as UTC.
  defp said_at(%{"day" => day, "time" => time}, zone) do
    with {:ok, date} <- Date.from_iso8601(day || ""),
         {:ok, time} <- Time.from_iso8601((time || "") <> ":00"),
         {:ok, at} <- in_zone(DateTime.new(date, time, zone)) do
      DateTime.shift_zone(at, "Etc/UTC")
    else
      _ -> {:error, "When must be a day and a time"}
    end
  end

  # A time that happens twice when the clocks go back is the first; one
  # that does not happen when they go forward is refused.
  defp in_zone({:ok, at}), do: {:ok, at}
  defp in_zone({:ambiguous, first, _second}), do: {:ok, first}
  defp in_zone(other), do: other

  defp local(at, zone) do
    case DateTime.shift_zone(at, zone) do
      {:ok, local} ->
        local

      {:error, error} ->
        Logger.warning("Conversation: time zone #{inspect(zone)} not usable: #{inspect(error)}")
        at
    end
  end

  # What a copy says it is about.
  defp about(%{subject: {:intake, _}, request: %{title: title}}), do: "the request #{title}"
  defp about(%{subject: {:system, _}, label: label}), do: label
  defp about(_assigns), do: nil

  defp copy_notice({:not_sent, reason}, message),
    do: "Added. No copy: " <> not_sent_words(reason, message.author_name) <> "."

  defp copy_notice(:queued, message),
    do: "Added. The copy goes in #{message.author_name}'s morning summary."

  defp copy_notice(_copy, _message), do: nil

  defp not_sent_words(:no_person, name), do: "#{name} is not one person in People"
  defp not_sent_words(:no_address, name), do: "#{name} has no mail address"
  defp not_sent_words(:mail_off, _name), do: "mail is off"
  defp not_sent_words(:no_member, _name), do: "no member to count it for"
  defp not_sent_words(:may_not_copy, _name), do: "only an admin can mail one"

  defp not_sent_words(:member_limit, _name),
    do: "you mailed #{Threads.copy_limits().member} copies in the last hour"

  defp not_sent_words(:person_limit, name),
    do: "#{name} was mailed #{Threads.copy_limits().person} copies in the last hour"

  defp not_sent_words(:turned_off, name), do: "#{name} takes no mail about conversations"

  defp not_sent_words(:failed, name), do: "the mail to #{name} did not go; the log says why"

  # After an add, a person's page shows the list the new message is in.
  defp filter_for({:person, id}, %{author_person_id: id}, _filter), do: "said"
  defp filter_for({:person, _id}, _message, _filter), do: "about"
  defp filter_for(_subject, _message, filter), do: filter

  # The person the composer's Who names, matched case aside, or nil.
  defp named(values, people) do
    wanted = values |> Map.get("who", "") |> String.trim() |> String.downcase()

    case wanted != "" and Enum.filter(people, &(String.downcase(&1.name) == wanted)) do
      [person] -> person
      [_, _ | _] -> :ambiguous
      _none -> nil
    end
  end

  # Where a copy would go: the named person's address, when mail is on, the
  # member may send copies and what was said is not a mail of their own.
  defp copy_to(%{mail_on?: true, may_copy?: true, how: how, values: values, people: people})
       when how != "mail" do
    case named(values, people) do
      %{email: email} when is_binary(email) and email != "" -> email
      _ -> nil
    end
  end

  defp copy_to(_assigns), do: nil

  defp blank(nil), do: nil
  defp blank(text), do: if(String.trim(text) == "", do: nil, else: String.trim(text))

  # ---- For the template ---------------------------------------------------

  # Who said it, for the picture: their person when they are in People,
  # else their name on its colour; none for the assistant.
  defp author_picture(%{kind: :assistant}), do: nil
  defp author_picture(%{author_person: %Alternera.Landscape.Person{} = person}), do: person
  defp author_picture(%{author_name: name}), do: %{name: name}

  defp kind_label(%{kind: :mail, forwarded_by: by}) when is_binary(by),
    do: "Mail, forwarded by #{by}"

  defp kind_label(%{kind: :mail}), do: "Mail"
  defp kind_label(%{kind: :note}), do: "Note, in Alternera"
  defp kind_label(%{kind: :question}), do: "Question"
  defp kind_label(%{kind: :not_working}), do: "Doesn't work"
  defp kind_label(%{kind: :chat}), do: "In a chat"
  defp kind_label(%{kind: :call}), do: "On a call"
  defp kind_label(%{kind: :meeting}), do: "In a meeting"
  defp kind_label(%{kind: :pasted}), do: "Where it started"
  defp kind_label(%{kind: :assistant}), do: "In Alternera"

  defp when_said(at, zone), do: Calendar.strftime(local(at, zone), "%-d %b, %H:%M")

  # Under a message someone else said: who wrote it down, and whether they
  # were sent a copy.
  defp copy_words(%{copy_sent_to: to} = message) when is_binary(to),
    do: " · #{message.author_name} was mailed a copy"

  defp copy_words(%{kind: kind} = message) when kind in [:call, :meeting, :chat],
    do: " · #{message.author_name} was not sent a copy"

  defp copy_words(_message), do: ""

  defp who_hint(values, people, can_admin) do
    name = values |> Map.get("who", "") |> String.trim()

    case {name, named(values, people)} do
      {"", _} ->
        "Pick someone from People, or type a new name."

      {name, :ambiguous} ->
        "More than one person in People is called #{name}: it is kept as typed, linked to neither."

      {_, %{title: title}} when is_binary(title) and title != "" ->
        "In People: #{title}."

      {_, %{}} ->
        "In People."

      {name, nil} when can_admin ->
        "#{name} is not in People yet: added when you press Add."

      {name, nil} ->
        "#{name} is not in People. Only an admin adds people, so the name is kept as typed."
    end
  end

  defp empty_words({:person, _id}, "about", label),
    do: "Nothing about #{label} yet. Add a note about them."

  defp empty_words({:person, _id}, "said", label),
    do: "Nothing said by #{label} yet. Write down what they said with Someone said."

  defp empty_words(_subject, _filter, _label),
    do: "Nothing said yet. Add a note, or write down what someone said and where."

  defp no_copy_hint(%{mail_on?: false}), do: "No copy can be mailed: mail is off."

  defp no_copy_hint(%{values: values, people: people} = assigns) do
    case {values |> Map.get("who", "") |> String.trim(), named(values, people)} do
      {"", _} ->
        nil

      {_, %{email: email}} when is_binary(email) and email != "" and not assigns.may_copy? ->
        "No copy: only an admin can mail one."

      {name, :ambiguous} ->
        "No copy: more than one person is called #{name}."

      {_, %{name: name}} ->
        "No copy: #{name} has no mail address in People."

      {name, nil} ->
        "No copy: #{name} has no mail address."
    end
  end

  defp label_of(nil, key), do: key

  defp label_of(request, key) do
    case Enum.find(AlterneraWeb.RequestLive.Components.fields(request), &(&1["key"] == key)) do
      nil -> key
      field -> field["label"]
    end
  end

  defp value_text(nil), do: ""
  defp value_text(value) when is_list(value), do: Enum.map_join(value, ", ", &value_text/1)
  defp value_text(%{"name" => name}), do: name
  defp value_text(value), do: to_string(value)

  # The answers a message is the source of, on a request.
  defp gave(nil, _message), do: []

  defp gave(request, message) do
    for {key, id} <- request.answer_sources || %{}, id == message.id, do: label_of(request, key)
  end

  defp present?(value), do: not Versions.same?(value, nil)

  # A value too long to read struck through on one line: one with a line
  # break, or over a short sentence.
  defp long_text?(before, value), do: long?(before) or long?(value)

  defp long?(text) when is_binary(text),
    do: String.contains?(text, "\n") or String.length(text) > 120

  defp long?(_value), do: false

  # What Apply does: it writes the answer at once, or on the suggestion's
  # day when that is ahead (a coming change).
  defp apply_label(%{version: 0}, _suggestion), do: "Apply"

  defp apply_label(_request, suggestion) do
    with day when is_binary(day) <- suggestion["starts_on"],
         {:ok, date} <- Date.from_iso8601(day),
         true <- Date.after?(date, Date.utc_today()) do
      "Apply on #{Calendar.strftime(date, "%-d %b")}"
    else
      _ -> "Apply"
    end
  end

  defp stale?(saved, request, message, suggestion),
    do: Threads.stale?(saved, request, message, suggestion)

  defp yes_note(request, key) do
    if Versions.decision_keys(request, [key]) == [],
      do: "needs no new yes",
      else: "needs the decider's yes again"
  end

  defp can_delete?(message, user, can_admin), do: can_admin or message.author_user_id == user.id

  defp can_apply?(request, user, can_build),
    do: AlterneraWeb.RequestLive.Components.can_edit?(request, user, can_build)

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
        />. It lands here, and its attachments go to Documents.
      </p>

      <div :if={elem(@subject, 0) == :person} class="alternera-conversation-filter">
        <div class="alternera-segmented" role="radiogroup" aria-label="Which messages">
          <button
            :for={{value, text} <- [{"said", "Said by #{@label}"}, {"about", "About #{@label}"}]}
            type="button"
            id={"#{@id}-filter-#{value}"}
            class="alternera-segment px-3"
            role="radio"
            aria-checked={to_string(@filter == value)}
            phx-click="filter"
            phx-value-filter={value}
            phx-target={@myself}
          >
            {text}
          </button>
        </div>
        <span>
          {if @filter == "said",
            do: "Everything #{@label} said, on every request and system.",
            else: "Notes and mail about #{@label}."}
        </span>
      </div>

      <% shown = Threads.only(@messages, @subject, @filter) %>
      <p :if={shown == []} class="alternera-page-note mb-4" id={"#{@id}-empty"}>
        {empty_words(@subject, @filter, @label)}
      </p>

      <article
        :for={message <- shown}
        id={"message-#{message.id}"}
        class={["alternera-message", message.kind == :assistant && "alternera-message-quiet"]}
      >
        <header class="alternera-message-head">
          <.alternera_avatar
            for={author_picture(message)}
            shape={:round}
            size="sm"
            text="AI"
          />
          <b>{message.author_name}</b>
          <span class={[
            "alternera-pill",
            if(message.kind == :not_working,
              do: "alternera-pill-orange",
              else: "alternera-pill-gray"
            )
          ]}>{kind_label(message)}</span>
          <.link
            :if={message.on}
            class="alternera-pill alternera-pill-blue"
            style="text-decoration:none"
            title={message.on.title}
            navigate={
              SystemsComponents.href(@tenant_query, "/requests/#{message.on.id}", %{
                "tab" => "conversation"
              })
            }
          >
            On: {message.on.title}
          </.link>
          <%= if match?(%{title: _}, message.task) do %>
            <.link
              :if={opens_task?(message.task, @current_user, @can_build)}
              id={"message-task-#{message.id}"}
              class="alternera-pill alternera-pill-purple"
              style="text-decoration:none"
              title={message.task.title}
              navigate={task_href(@tenant_query, message.task)}
            >
              On task: {message.task.title}
            </.link>
            <%!-- Only a request's builders open its Tasks section: the others
             read which task it is about. --%>
            <span
              :if={not opens_task?(message.task, @current_user, @can_build)}
              id={"message-task-#{message.id}"}
              class="alternera-pill alternera-pill-purple"
              title={message.task.title}
            >
              On task: {message.task.title}
            </span>
          <% end %>
          <time class="alternera-message-time" datetime={DateTime.to_iso8601(message.said_at)}>
            {when_said(message.said_at, @zone)}
          </time>
        </header>
        <p :if={message.subject} class="alternera-message-sub">{message.subject}</p>
        <p
          :if={message.reply_to_id}
          class="alternera-message-sub"
          id={"message-reply-#{message.id}"}
        >
          Reply to {replied_to(@messages, message.reply_to_id)}
        </p>
        <%!-- What was written here is Markdown (the text a request was
             started from too); a mail that came in from outside reads as
             it was written. --%>
        <div
          :if={markdown?(message)}
          class="alternera-message-body alternera-md"
          id={"message-body-#{message.id}"}
        >
          {AlterneraWeb.Markdown.prose(message.body)}
        </div>
        <p
          :if={not markdown?(message)}
          class="alternera-message-body"
          id={"message-body-#{message.id}"}
        >
          {message.body}
        </p>
        <p :if={message.recorded_by} class="alternera-message-by" id={"recorded-#{message.id}"}>
          Recorded by <b>{message.recorded_by}</b>
          on {when_said(message.inserted_at, @zone)}{copy_words(message)}
        </p>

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
          data-stale={stale?(@saved_versions, @request, message, suggestion)}
        >
          <span class="grow">
            <b class="block text-xs font-semibold uppercase tracking-wide text-gray-500 dark:text-gray-400">Suggested change</b>
            <% before =
              if @request.version > 0, do: Versions.value(@request, suggestion["answer"]) %>
            <%!-- A long text is drawn as the Changes tab draws it: before
                 and after side by side, the unchanged lines folded. --%>
            <div :if={long_text?(before, suggestion["value"])} class="mt-1">
              <AlterneraWeb.RequestLive.Changes.change_rows
                changes={%{suggestion["answer"] => %{"from" => before, "to" => suggestion["value"]}}}
                fields={AlterneraWeb.RequestLive.Components.fields(@request)}
                view="side"
                id={"suggestion-#{suggestion["id"]}-rows"}
              />
            </div>
            <span :if={!long_text?(before, suggestion["value"])} class="block">
              {label_of(@request, suggestion["answer"])}:
              <del
                :if={
                  @request.version > 0 and
                    present?(Versions.value(@request, suggestion["answer"]))
                }
                class="text-gray-400 dark:text-gray-500"
              >{value_text(Versions.value(@request, suggestion["answer"]))}</del>
              <span :if={
                @request.version > 0 and
                  present?(Versions.value(@request, suggestion["answer"]))
              }>→</span>
              <ins class="no-underline font-semibold">{value_text(suggestion["value"])}</ins>
            </span>
            <small :if={suggestion["reason"]} class="block alternera-page-note">{suggestion["reason"]}</small>
            <small
              :if={stale?(@saved_versions, @request, message, suggestion)}
              id={"suggestion-#{suggestion["id"]}-stale"}
              class="block mt-1 font-semibold text-orange-700 dark:text-orange-400"
            >
              Out of date: this answer was changed after it was suggested, so applying it would undo that change.
            </small>
          </span>
          <span
            :if={can_apply?(@request, @current_user, @can_build)}
            class="flex flex-wrap items-center gap-2"
          >
            <button
              type="button"
              id={"apply-#{suggestion["id"]}"}
              class="alternera-btn alternera-btn-primary alternera-btn-xs"
              disabled={stale?(@saved_versions, @request, message, suggestion)}
              phx-click="apply"
              phx-target={@myself}
              phx-value-message={message.id}
              phx-value-suggestion={suggestion["id"]}
            >
              {apply_label(@request, suggestion)}
            </button>
            <button
              type="button"
              id={"dismiss-#{suggestion["id"]}"}
              class="alternera-link-btn"
              phx-click="dismiss"
              phx-target={@myself}
              phx-value-message={message.id}
              phx-value-suggestion={suggestion["id"]}
            >
              Dismiss
            </button>
            <small :if={@request.version > 0} class="alternera-page-note">
              {yes_note(@request, suggestion["answer"])}
            </small>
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
            text={"Read message #{message.id} on the request (intake #{elem(@subject, 1)}), change the answers it changes with update_request, and say what you changed."}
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

      <%!-- What became of the last Add shows by the composer, where Add was
           pressed: at the top of a long conversation it was out of view. --%>
      <.callout
        :if={@add_error}
        kind={:error}
        id={"#{@id}-add-error"}
        role="alert"
        class="mb-3"
      >
        {@add_error}
      </.callout>
      <.callout :if={@notice} kind={:warning} id={"#{@id}-notice"} role="status" class="mb-3">
        {@notice}
      </.callout>

      <form
        id={"#{@id}-form"}
        class="alternera-composer"
        phx-submit="add"
        phx-change="change"
        phx-target={@myself}
      >
        <div :if={@kind == "said"} class="alternera-said" id={"#{@id}-said"}>
          <div class="alternera-said-row">
            <label for={"#{@id}-who"}>Who</label>
            <input
              id={"#{@id}-who"}
              name="message[who]"
              value={@values["who"]}
              class="alternera-input-sm w-56"
              list={"#{@id}-people"}
              autocomplete="off"
              phx-debounce="200"
            />
            <datalist id={"#{@id}-people"}>
              <option :for={person <- @people} value={person.name} />
            </datalist>
            <span class="alternera-said-hint" id={"#{@id}-who-hint"}>
              {who_hint(@values, @people, @can_admin)}
            </span>
          </div>
          <div class="alternera-said-row">
            <span class="alternera-said-label">How</span>
            <div class="alternera-segmented" role="radiogroup" aria-label="How it was said">
              <button
                :for={
                  {value, text} <- [
                    {"call", "On a call"},
                    {"meeting", "In a meeting"},
                    {"chat", "In a chat"},
                    {"mail", "By mail"}
                  ]
                }
                type="button"
                id={"#{@id}-how-#{value}"}
                class="alternera-segment px-3"
                role="radio"
                aria-checked={to_string(@how == value)}
                phx-click="how"
                phx-value-how={value}
                phx-target={@myself}
              >
                {text}
              </button>
            </div>
          </div>
          <div class="alternera-said-row">
            <label for={"#{@id}-day"}>When</label>
            <input
              id={"#{@id}-day"}
              type="date"
              name="message[day]"
              value={@values["day"]}
              class="alternera-input-sm"
            />
            <input
              type="time"
              name="message[time]"
              value={@values["time"]}
              aria-label="Time"
              class="alternera-input-sm"
            />
            <span class="alternera-said-hint">when it was said, not when you write it down</span>
          </div>
          <div :if={@how == "mail"} class="alternera-said-row">
            <label for={"#{@id}-subject"}>Subject</label>
            <input
              id={"#{@id}-subject"}
              name="message[subject]"
              value={@values["subject"]}
              class="alternera-input-sm grow"
            />
          </div>
        </div>
        <div :if={@kind == "not_working"} class="alternera-said" id={"#{@id}-not-working"}>
          <p class="text-sm font-semibold">What doesn't work, or what should change?</p>
          <p class="alternera-said-hint">
            The builder sees this here, and the request goes back to Build.
          </p>
        </div>
        <%!-- Markdown, as the message is shown; the editor's textarea is the
             form's message[body], emptied after an Add ("prose-reset"). --%>
        <RecordPage.prose_field
          id={"#{@id}-body"}
          name="message[body]"
          value={@values["body"]}
          label="Message"
          empty={placeholder(@kind, @label, @subject, @values, @people)}
          composer
          send="adds it"
          debounce="300"
        />
        <div class="alternera-composer-row">
          <div class="alternera-segmented" role="radiogroup" aria-label="What it is">
            <button
              :for={{value, text} <- kinds(@subject, @can_send_back)}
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
          <% copy_to = @kind == "said" && copy_to(assigns) %>
          <label :if={copy_to} class="alternera-said-copy" title={"To #{copy_to}"}>
            <input type="hidden" name="message[copy]" value="false" />
            <input
              type="checkbox"
              id={"#{@id}-copy"}
              name="message[copy]"
              value="true"
              checked={@values["copy"] == "true"}
              class="alternera-check"
            /> Mail {named(@values, @people).name} a copy
          </label>
          <span
            :if={@kind == "said" && !copy_to && @how != "mail" && no_copy_hint(assigns)}
            class="alternera-said-hint"
            id={"#{@id}-no-copy"}
          >
            {no_copy_hint(assigns)}
          </span>
          <span class="grow"></span>
          <button
            :if={@kind == "not_working"}
            type="button"
            id={"#{@id}-leave-send-back"}
            class="alternera-btn alternera-btn-secondary alternera-btn-sm"
            phx-click="leave_send_back"
            phx-target={@myself}
          >
            Cancel
          </button>
          <button
            type="submit"
            id={"#{@id}-add"}
            class="alternera-btn alternera-btn-primary alternera-btn-sm"
          >
            {if @kind == "not_working", do: "Send back to Build", else: "Add"}
          </button>
        </div>
      </form>
    </div>
    """
  end

  # Whether a message is shown as Markdown: all but a mail that came in
  # from outside (Conversations.Inbound), which is plain text. A mail a
  # member wrote down (Someone said, By mail: `recorded_by` set) was
  # written in the Markdown composer. The text a request was started from
  # (:pasted) is written in the Markdown box of New request; a mail pasted
  # there reads as plain paragraphs, its line breaks kept.
  @doc false
  def markdown?(%{kind: :mail} = message), do: is_binary(Map.get(message, :recorded_by))
  def markdown?(%{kind: _kind}), do: true

  defp kinds({:intake, _}, can_send_back),
    do:
      [{"note", "Note"}, {"question", "Question"}, {"said", "Someone said"}] ++
        if(can_send_back, do: [{"not_working", "Doesn't work"}], else: [])

  defp kinds(_subject, _can_send_back), do: [{"note", "Note"}, {"said", "Someone said"}]

  defp placeholder("said", _label, _subject, values, people) do
    case {values |> Map.get("who", "") |> String.trim(), named(values, people)} do
      {"", _} -> "What they said, in their words or yours"
      {_, %{name: name}} -> "What #{name} said, in their words or yours"
      {name, _none_or_ambiguous} -> "What #{name} said, in their words or yours"
    end
  end

  defp placeholder("question", _label, _subject, _values, _people),
    do: "A question for the requester"

  defp placeholder("not_working", _label, _subject, _values, _people),
    do: "What you tried, what happened and what you expected"

  defp placeholder(_kind, _label, {:intake, _}, _values, _people),
    do: "Write a note, or a question for the requester"

  defp placeholder(_kind, label, _subject, _values, _people), do: "Write a note about #{label}"

  # Whether the reader can open a comment's task: a system's Tasks tab is
  # every member's; a request's Tasks section only its builders'
  # (`RequestLive.Builder.builder?/3`).
  defp opens_task?(%{intake_id: id, intake: %{} = request}, user, can_build) when is_binary(id),
    do: Builder.builder?(request, user, can_build)

  defp opens_task?(%{intake_id: id}, _user, _can_build) when is_binary(id), do: false
  defp opens_task?(_task, _user, _can_build), do: true

  # Where a comment's task opens: its request's Tasks section, else its
  # system's Tasks tab.
  defp task_href(tenant_query, %{intake_id: id} = task) when is_binary(id),
    do:
      SystemsComponents.href(tenant_query, "/requests/#{id}", %{
        "tab" => "work",
        "task" => task.id
      })

  defp task_href(tenant_query, %{system_id: id} = task) when is_binary(id),
    do:
      SystemsComponents.href(tenant_query, "/systems/#{id}", %{
        "tab" => "tasks",
        "task" => task.id
      })

  defp task_href(tenant_query, task),
    do:
      SystemsComponents.href(tenant_query, "/work", %{
        "list" => "tasks",
        "whose" => "everyone",
        "task" => task.id
      })

  defp replied_to(messages, id) do
    case Enum.find(messages, &(&1.id == id)) do
      %{author_name: name} -> name
      nil -> "a comment"
    end
  end
end
