defmodule AlterneraWeb.GuestLive.Request do
  @moduledoc """
  One request a guest may read (plan 072 phase 9, `stakeholder-page.html`
  screen 2), at `/guest/requests/:id`: what it is, what it means for the
  systems they decide about, the whole request, its conversation, and, when
  it waits for their yes, their answer.

  **Your answer** (only for a system they decide about that has no yes
  yet): **Yes, go ahead** records the yes on the request
  (`Intake.yeses`, as the builder's "record a yes" does) with the note,
  **Ask a question first** and **No** add the note to the conversation
  (a no needs a reason). Every write goes through `GuestLive.Scope`.

  When a change touches what they said yes to, their yes no longer counts
  and the page opens on a change since their yes (`Scope.since_yes/2`):
  what changes their decision first, everything else that changed since
  for reading only, and **Yes, as it is now** or **Not this** (a sentence
  to the request's conversation; the change stays).
  """

  use AlterneraWeb, :live_view

  require Logger

  alias Alternera.ErrorMessage
  alias Alternera.Intakes.Flow
  alias Alternera.Intakes.FlowPath
  alias Alternera.Intakes.Owners
  alias AlterneraWeb.Components.RecordPage
  alias AlterneraWeb.GuestLive.{Scope, System}
  alias AlterneraWeb.HomeLive
  alias AlterneraWeb.Live.Components.ConversationPanel

  on_mount {AlterneraWeb.GuestAuth, :guest_required}

  @tabs ["decide", "request", "talk"]

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    case load(socket, id) do
      {:ok, socket} ->
        tab = if socket.assigns.open_asks != [], do: "decide", else: "request"

        {:ok,
         socket
         |> assign(tab: tab, note: "", error: nil)
         |> assign(:page_title, socket.assigns.request.title)}

      :not_found ->
        {:ok,
         socket
         |> put_flash(:error, "That request is not in your view.")
         |> push_navigate(to: "/guest/requests")}
    end
  end

  defp load(socket, id) do
    %{tenant_id: tenant_id, person: person, current_user: user} = socket.assigns

    with {:ok, request} <- Scope.request(tenant_id, person, user.id, id) do
      mine = Scope.my_asks(request, person)

      {:ok,
       assign(socket,
         request: request,
         asks: Scope.asks(request),
         my_asks: mine,
         open_asks: Enum.filter(mine, &is_nil(&1.yes)),
         since_yes: Scope.since_yes(request, mine),
         answers: Scope.answers(request),
         flow_systems: Owners.flow_systems(request),
         messages: Scope.messages(tenant_id, {:intake, request.id})
       )}
    end
  end

  defp fresh(socket) do
    with {:ok, person} <- AlterneraWeb.GuestAuth.current_person(socket),
         {:ok, socket} <- load(assign(socket, :person, person), socket.assigns.request.id) do
      {:ok, socket}
    else
      _ -> :gone
    end
  end

  defp reload(socket) do
    case load(socket, socket.assigns.request.id) do
      {:ok, socket} -> socket
      :not_found -> push_navigate(socket, to: "/guest/requests")
    end
  end

  @impl true
  def handle_event("tab", %{"tab" => tab}, socket) when tab in @tabs,
    do: {:noreply, assign(socket, :tab, tab)}

  def handle_event("note", %{"note" => note}, socket),
    do: {:noreply, assign(socket, note: note, error: nil)}

  # A write reads the person's parts again first: one taken away while the
  # page was open stops here, not at the next mount.
  def handle_event(event, params, socket) when event in ["yes", "ask", "no", "post"] do
    case fresh(socket) do
      {:ok, socket} ->
        write(event, params, socket)

      :gone ->
        {:noreply,
         socket
         |> put_flash(:error, "That request is no longer in your view.")
         |> push_navigate(to: "/guest/requests")}
    end
  end

  defp write("yes", %{"system" => system_id}, socket) do
    %{tenant_id: tenant_id, person: person, request: request, note: note} = socket.assigns

    case Scope.say_yes(tenant_id, person, request, system_id, note) do
      {:ok, _request} ->
        {:noreply,
         socket |> assign(note: "") |> put_flash(:info, "Your yes is on the request.") |> reload()}

      {:error, error} ->
        Logger.error("Guest request: the yes on #{request.id} failed: #{inspect(error)}")
        {:noreply, assign(socket, :error, words(error))}
    end
  end

  defp write("ask", _params, socket) do
    %{tenant_id: tenant_id, person: person, request: request, note: note} = socket.assigns

    if String.trim(note) == "" do
      {:noreply, assign(socket, :error, "Write your question first.")}
    else
      case Scope.say(tenant_id, person, request, :question, String.trim(note)) do
        {:ok, _} ->
          {:noreply,
           socket
           |> assign(note: "", tab: "talk")
           |> put_flash(:info, "Your question is in the conversation.")
           |> reload()}

        {:error, error} ->
          Logger.error("Guest request: the question on #{request.id} failed: #{inspect(error)}")
          {:noreply, assign(socket, :error, words(error))}
      end
    end
  end

  defp write("no", _params, socket) do
    %{tenant_id: tenant_id, person: person, request: request, note: note} = socket.assigns

    case Scope.say_no(tenant_id, person, request, note) do
      {:ok, _} ->
        {:noreply,
         socket
         |> assign(note: "", tab: "talk")
         |> put_flash(:info, "Your no and the reason are in the conversation.")
         |> reload()}

      {:error, error} ->
        Logger.error("Guest request: the no on #{request.id} failed: #{inspect(error)}")
        {:noreply, assign(socket, :error, words(error))}
    end
  end

  defp write("post", %{"body" => body}, socket) do
    %{tenant_id: tenant_id, person: person, request: request} = socket.assigns

    if String.trim(body) == "" do
      {:noreply, socket}
    else
      case Scope.say(tenant_id, person, request, :note, String.trim(body)) do
        {:ok, _} ->
          {:noreply,
           socket |> reload() |> push_event("prose-reset", %{id: "guest-request-body", value: ""})}

        {:error, error} ->
          Logger.error("Guest request: posting on #{request.id} failed: #{inspect(error)}")
          {:noreply, put_flash(socket, :error, "Not sent: " <> words(error))}
      end
    end
  end

  defp words(error) when is_binary(error), do: error
  defp words(error), do: ErrorMessage.human(error)

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.guest
      flash={@flash}
      current_user={@current_user}
      person={@person}
      tenants={@guest_tenants}
      tenant_id={@tenant_id}
      clients={@guest_clients}
      active={:requests}
    >
      <div class="alternera-page" id="guest-request">
        <div class="alternera-page-crumbs">
          <.link navigate="/guest">Home</.link>
          / <.link navigate="/guest/requests">Requests</.link>
          / <b>{@request.title}</b>
        </div>
        <div class="alternera-page-titlebar">
          <div>
            <h1 class="alternera-page-title" id="guest-request-title">{@request.title}</h1>
            <p :if={@request.description} class="alternera-page-lede">{@request.description}</p>
          </div>
        </div>
        <div class="alternera-page-meta">
          <.alternera_badge color={status_colour(@request, @open_asks)} id="guest-request-status">
            {status_words(@request, @open_asks)}
          </.alternera_badge>
          <span>Asked by <strong>{System.asked_by(@request, @current_user)}</strong>, {HomeLive.day(
            @request.submitted_at || @request.inserted_at
          )}</span>
          <span :if={@request.assignee}>Builder <strong>{name_of(@request.assignee)}</strong></span>
        </div>

        <.alternera_tabs
          id="guest-request-tabs"
          active={@tab}
          on_change="tab"
          size="page"
          nav_label="Sections of this request"
        >
          <:tab :if={@my_asks != []} id="decide" label="For you to decide" />
          <:tab id="request" label="The whole request" />
          <:tab id="talk" label="Conversation" count={length(@messages)} />
        </.alternera_tabs>

        <div class="alternera-page-grid mt-6">
          <div>
            <div
              :if={@tab == "decide" and @since_yes}
              class="alternera-card mb-6 overflow-hidden"
              id="guest-since-yes"
            >
              <div class="px-[18px] py-3.5 border-b border-gray-200 dark:border-gray-700">
                <b class="text-base">{@request.title}: a change since you said yes</b>
                <span class="block text-sm alternera-page-sub">
                  You said yes{if @since_yes.since,
                    do: " on #{Calendar.strftime(@since_yes.since, "%-d %b")}"}. Since then the request changed what you decided about. Everything else that changed since your yes is listed below it, for reading only.
                </span>
              </div>
              <div class="px-[18px] py-3.5 grid gap-3 text-sm">
                <div :if={@since_yes.decides != []} id="guest-since-yes-decides">
                  <div class="alternera-page-note mb-1">Changes what you decided about</div>
                  <.since_row :for={row <- @since_yes.decides} row={row} />
                </div>
                <div :if={@since_yes.other != []} id="guest-since-yes-other">
                  <div class="alternera-page-note mb-1">Also changed since your yes</div>
                  <.since_row :for={row <- @since_yes.other} row={row} />
                </div>
              </div>
              <form
                id="guest-since-yes-answer"
                phx-change="note"
                class="flex flex-wrap items-center gap-2.5 px-[18px] py-3 border-t border-gray-200 dark:border-gray-700"
              >
                <input
                  name="note"
                  value={@note}
                  class="alternera-input-sm grow"
                  placeholder="A word with your answer (shown on the request)"
                  aria-label="Your note"
                />
                <button
                  type="button"
                  class="alternera-btn alternera-btn-outline alternera-btn-sm"
                  phx-click="no"
                  id="guest-not-this"
                >
                  Not this
                </button>
                <button
                  :for={ask <- @open_asks}
                  type="button"
                  class="alternera-btn alternera-btn-primary alternera-btn-sm"
                  phx-click="yes"
                  phx-value-system={ask.system_id}
                  id={"guest-yes-version-#{ask.system_id}"}
                >
                  {if length(@open_asks) == 1,
                    do: "Yes, as it is now",
                    else: "Yes for #{ask.system}, as it is now"}
                </button>
              </form>
              <p :if={@error} class="text-sm text-red-700 dark:text-red-300 px-[18px] pb-3">
                {@error}
              </p>
            </div>
            <section :if={@tab == "decide"} id="guest-request-decide" class="alternera-prose">
              <%= for ask <- @my_asks do %>
                <h3>What it means for {ask.system}</h3>
                <p>
                  {if ask.required,
                    do: "Nothing is built against #{ask.system} without your yes.",
                    else:
                      "You decide about #{ask.system}, so you are asked for a yes before it is built."}
                  {if ask.yes, do: "You said yes on #{yes_day(ask.yes)}.", else: ""}
                </p>
              <% end %>
              <h3>What the team decided so far</h3>
              <div
                :if={@request.decisions not in [nil, ""]}
                id="guest-request-decisions"
                class="alternera-prose-text alternera-md"
              >
                {AlterneraWeb.Markdown.prose(@request.decisions)}
              </div>
              <p :if={@request.decisions in [nil, ""]} class="alternera-page-sub">
                Nothing written yet.
              </p>
              <h3 :if={@request.flows != []}>What would be built</h3>
              <ul :if={@request.flows != []}>
                <li :for={{flow, index} <- Enum.with_index(@request.flows)} id={"guest-flow-#{index}"}>
                  <b>{flow["name"]}</b>{if flow["starts_when"], do: ", when #{flow["starts_when"]}"}{if flow[
                                                                                                          "does"
                                                                                                        ],
                                                                                                        do:
                                                                                                          ": #{flow["does"]}"}
                  <span class="block alternera-page-note">
                    {FlowPath.path_words(flow, @flow_systems)} · {if FlowPath.built?(flow),
                      do: "built",
                      else: "planned"}
                  </span>
                </li>
              </ul>
            </section>

            <section :if={@tab == "request"} id="guest-request-whole" class="alternera-prose">
              <p :if={@answers == [] and @request.source_text in [nil, ""]} class="alternera-page-sub">
                Nothing written yet.
              </p>
              <%= for {label, text, long?} <- @answers do %>
                <h3>{label}</h3>
                <div :if={long?} class="alternera-prose-text alternera-md">
                  {AlterneraWeb.Markdown.prose(text)}
                </div>
                <div :if={not long?} class="alternera-prose-text text-sm">{text}</div>
              <% end %>
              <h3 :if={@request.source_text not in [nil, ""]}>In the asker's words</h3>
              <div :if={@request.source_text not in [nil, ""]} class="alternera-prose-text">
                {@request.source_text}
              </div>
              <p class="alternera-page-sub mt-4">
                You can read the request. The asker and the builder change it.
              </p>
            </section>

            <section :if={@tab == "talk"} id="guest-request-talk">
              <p :if={@messages == []} class="alternera-page-note mb-3">Nothing has been said yet.</p>
              <div
                :for={message <- @messages}
                class="alternera-card p-4 mb-3"
                id={"guest-message-#{message.id}"}
              >
                <div class="flex items-center gap-2 text-sm mb-1">
                  <b>{if message.author_person_id == @person.id,
                    do: "You",
                    else: message.author_name || "Someone"}</b>
                  <.alternera_badge :if={message.kind == :question} color="amber">
                    Question
                  </.alternera_badge>
                  <%!-- A comment on one of the builders' tasks: the guest
                   reads which task, and cannot open it. --%>
                  <.alternera_badge
                    :if={match?(%{title: _}, message.task)}
                    id={"guest-message-task-#{message.id}"}
                    color="purple"
                  >
                    On task: {message.task.title}
                  </.alternera_badge>
                  <span class="alternera-page-sub">{HomeLive.day(message.said_at)} {Calendar.strftime(
                    message.said_at,
                    "%H:%M"
                  )}</span>
                </div>
                <p
                  :if={message.reply_to_id}
                  class="alternera-page-sub text-xs mb-1"
                  id={"guest-message-reply-#{message.id}"}
                >
                  Reply to {replied_to(@messages, message.reply_to_id)}
                </p>
                <div
                  :if={ConversationPanel.markdown?(message)}
                  class="alternera-prose-text alternera-md text-sm"
                  id={"guest-message-body-#{message.id}"}
                >
                  {AlterneraWeb.Markdown.prose(message.body)}
                </div>
                <div
                  :if={not ConversationPanel.markdown?(message)}
                  class="alternera-prose-text text-sm"
                  id={"guest-message-body-#{message.id}"}
                >
                  {message.body}
                </div>
              </div>
              <.form for={%{}} as={:message} id="guest-request-post" phx-submit="post" class="mt-4">
                <RecordPage.prose_field
                  id="guest-request-body"
                  name="body"
                  label="Your message"
                  empty="Write to the asker and the builder"
                  composer
                  send="sends it"
                />
                <div class="flex justify-end mt-2">
                  <button
                    type="submit"
                    class="alternera-btn alternera-btn-primary alternera-btn-sm"
                    id="guest-request-send"
                  >Send</button>
                </div>
              </.form>
            </section>
          </div>

          <aside class="space-y-4" aria-label="Your answer and the people">
            <div
              :if={@open_asks != [] and is_nil(@since_yes)}
              class="alternera-card p-4"
              id="guest-answer"
            >
              <h4 class="text-sm font-semibold mb-2">Your answer</h4>
              <p class="text-sm mb-3">
                You decide about {Enum.map_join(@open_asks, " and ", & &1.system)}, so this {if Enum.any?(
                                                                                                  @open_asks,
                                                                                                  & &1.required
                                                                                                ),
                                                                                                do:
                                                                                                  "cannot be built without your yes",
                                                                                                else:
                                                                                                  "waits for your yes"}.
              </p>
              <.form for={%{}} as={:answer} id="guest-answer-form" phx-change="note">
                <textarea
                  name="note"
                  id="guest-answer-note"
                  rows="3"
                  class="alternera-input-sm w-full"
                  placeholder="A condition, a question or a reason, if you have one"
                  aria-label="A condition, a question or a reason"
                >{@note}</textarea>
              </.form>
              <p
                :if={@error}
                class="text-sm text-red-700 dark:text-red-300 mt-2"
                id="guest-answer-error"
              >
                {@error}
              </p>
              <div class="flex flex-col gap-2 mt-3">
                <button
                  :for={ask <- @open_asks}
                  type="button"
                  class="alternera-btn alternera-btn-primary"
                  phx-click="yes"
                  phx-value-system={ask.system_id}
                  id={"guest-yes-#{ask.system_id}"}
                >
                  {if length(@open_asks) == 1, do: "Yes, go ahead", else: "Yes for #{ask.system}"}
                </button>
                <button
                  type="button"
                  class="alternera-btn alternera-btn-secondary"
                  phx-click="ask"
                  id="guest-ask-first"
                >
                  Ask a question first
                </button>
                <button
                  type="button"
                  class="alternera-btn alternera-btn-danger-outline"
                  phx-click="no"
                  id="guest-no"
                >No</button>
              </div>
            </div>
            <div class="alternera-card p-4" id="guest-request-people">
              <h4 class="text-sm font-semibold mb-3">People</h4>
              <.alternera_detail_list layout="rows" size="xs">
                <:item label="Asked by">{System.asked_by(@request, @current_user)}</:item>
                <:item label="Builder">
                  {if @request.assignee, do: name_of(@request.assignee), else: "Nobody yet"}
                </:item>
                <:item :for={ask <- @asks} label={ask.system}>
                  {if ask.decider_id == @person.id, do: "You decide", else: "#{ask.decider} decides"}{if ask.yes,
                    do: " · said yes"}
                </:item>
              </.alternera_detail_list>
            </div>
          </aside>
        </div>
      </div>
    </Layouts.guest>
    """
  end

  attr :row, :map, required: true

  defp since_row(assigns) do
    ~H"""
    <div class="alternera-change-row">
      <span>{@row.label}</span>
      <div>
        <%= if Alternera.Intakes.Versions.same?(@row.from, nil) do %>
          <ins class="no-underline font-semibold">{Alternera.Intakes.Markdown.plain(@row.to)}</ins>
        <% else %>
          <del class="text-gray-400 dark:text-gray-500">{Alternera.Intakes.Markdown.plain(@row.from)}</del>
          → <ins class="no-underline font-semibold">{Alternera.Intakes.Markdown.plain(@row.to)}</ins>
        <% end %>
        <div :if={@row.by} class="alternera-change-src">
          Changed {Calendar.strftime(@row.by.applied_at || @row.by.inserted_at, "%-d %b")}{if @row.by.author_name,
            do: ", #{@row.by.author_name}"}{if @row.by.why,
            do: ": “#{@row.by.why}”"}
        </div>
      </div>
    </div>
    """
  end

  defp status_words(request, open) do
    if open != [] and request.status not in [:draft, :declined],
      do: "Waiting for your yes",
      else: Flow.label(request.status)
  end

  defp status_colour(request, open) do
    if open != [] and request.status not in [:draft, :declined],
      do: "amber",
      else: Flow.color(request.status)
  end

  defp name_of(%{name: name}) when is_binary(name) and name != "", do: name
  defp name_of(%{email: email}), do: to_string(email)

  defp yes_day(%{"at" => at}) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, at, _} -> HomeLive.day(at)
      _ -> "a while ago"
    end
  end

  defp yes_day(_yes), do: "a while ago"

  # Who wrote the comment a reply answers, as the page names them.
  defp replied_to(messages, id) do
    case Enum.find(messages, &(&1.id == id)) do
      %{author_name: name} when is_binary(name) -> name
      _ -> "a comment"
    end
  end
end
