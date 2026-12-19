defmodule AlterneraWeb.RequestLive.Show do
  @moduledoc """
  One request's page, `/requests/:id` (`intake-page.html`), drawn as the
  context module's record page: the title and one sentence edited in
  place, a property strip, tabs and a right rail.

    * **The request**: the long answers as prose sections written in
      place, each marked while it is the assistant's draft.
    * **Systems and data**: the picture drawn from the request's systems,
      the systems from the registry with the role each plays (sends,
      receives, looked up), what happens flow by flow, and the data that
      moves.
    * **Technical details**: every other answer, one row each, saved as it
      changes; the builder's question when the request needs information,
      answered here (the answer goes with the resubmission).
    * **Conversation**: the text the request was started from. Messages
      and files come in phase 4.
    * **Result and history**: what was built from it (the intake's links)
      and its history.
    * **What the assistant reads**: the brief, the same Markdown an agent
      gets from `get_intake` and the Markdown export.
    * **Rail**: what is still missing, the details, the people.

  The requester and a tenant admin write while the request is a draft or
  needs information (the resource's policies decide again); a tenant admin
  moves its status and picks its builder. Every write is logged when it
  fails.
  """

  use AlterneraWeb, :live_view

  require Logger

  import AlterneraWeb.Components.RecordPage
  import AlterneraWeb.RequestLive.Components

  alias Alternera.Conversations.Threads
  alias Alternera.ErrorMessage
  alias Alternera.Intakes.Built
  alias Alternera.Intakes.Flow
  alias Alternera.Intakes.Links
  alias Alternera.Intakes.Markdown
  alias Alternera.Intakes.Owners
  alias Alternera.Intakes.Submissions
  alias Alternera.Landscape.People
  alias Alternera.Landscape.Systems
  alias Alternera.Work.Tasks
  alias AlterneraWeb.Components.Picture
  alias AlterneraWeb.RequestLive.Builder
  alias AlterneraWeb.SystemsLive.Components, as: SystemsComponents

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_required}

  @tabs ~w(request systems technical conversation files result brief review scope work handover)
  @builder_tabs ~w(review scope work handover)
  @builder_events ~w(review_mark review_ask estimate plan_add_flow plan_remove_flow record_yes
                     ask_yes waive_yes approve start_building handover check_line)
  @write_events ~w(inline_save save_answers pick_role add_system remove_system add_flow
                   remove_flow add_data remove_data submit answer_question)
  @admin_events ~w(move assign delete_request)

  @impl true
  def mount(_params, _session, socket) do
    user = socket.assigns.current_user
    tenant_id = user && user.current_tenant_id

    tenant_query =
      if socket.assigns[:tenant_from_url] && tenant_id, do: %{"tenant_id" => tenant_id}, else: %{}

    {:ok,
     socket
     |> assign(:page_title, "Request")
     |> assign(:current_scope, user)
     |> assign(:tenant_id, tenant_id)
     |> assign(:tenant_query, tenant_query)
     |> assign(
       :can_admin,
       SystemsComponents.can_admin?(user, tenant_id, socket.assigns[:mount_memberships])
     )
     |> assign(:request, nil)
     |> assign(:registry, [])
     |> assign(:deciders, %{})
     |> assign(:options, %{})
     |> assign(:members, [])
     |> assign(:links, [])
     |> assign(:built, %{rows: [], tests: %{count: 0}, choices: [], by_id: %{}})
     |> assign(:checking, nil)
     |> assign(:counts, %{messages: 0, documents: 0})
     |> assign(:asks, [])
     |> assign(:tasks, [])
     |> assign(:time, %{agent: 0, people: 0})
     |> assign(:estimate_from, [])
     |> assign(:asking, nil)
     |> assign(:waiving, false)
     |> assign(:handover_text, nil)
     |> assign(:sources, %{})
     |> assign(:tab, "request")
     |> assign(:banner, false)
     |> assign(:asked, false)
     |> assign(:error, nil)
     |> assign(:submit_errors, %{})}
  end

  @impl true
  def handle_params(%{"id" => id} = params, _uri, socket) do
    socket =
      if socket.assigns.request && socket.assigns.request.id == id,
        do: socket,
        else: socket |> load(id) |> assign_banner()

    tab = if params["tab"] in @tabs, do: params["tab"], else: default_tab(socket)

    tab =
      if tab in @builder_tabs and not builder_here?(socket), do: "request", else: tab

    socket = socket |> assign(:tab, tab) |> assign_built()

    # Arrived from Draft the request: ask the assistant, once.
    socket =
      if params["draft"] == "1" and socket.assigns.request != nil and not socket.assigns.asked do
        socket
        |> assign(asked: true, banner: true)
        |> push_event("alternera:ask-assistant-now", %{
          text: draft_prompt(socket.assigns.request),
          fresh: true
        })
      else
        socket
      end

    {:noreply, socket}
  end

  # A builder lands on Review while a request waits for review, and on Work
  # once it is being built; everyone else on The request.
  defp default_tab(%{assigns: %{request: %{} = request}} = socket) do
    cond do
      not builder_here?(socket) -> "request"
      request.status in [:submitted, :needs_information] -> "review"
      request.status in [:approved, :in_progress] -> "work"
      true -> "request"
    end
  end

  defp default_tab(_socket), do: "request"

  defp builder_here?(%{
         assigns: %{request: %{} = request, current_user: user, can_admin: can_admin}
       }),
       do: Builder.builder?(request, user, can_admin)

  defp builder_here?(_socket), do: false

  # "Drafted from your text" while the assistant's draft is unchecked;
  # Got it puts it away for this visit.
  defp assign_banner(%{assigns: %{request: %{} = request}} = socket) do
    assign(
      socket,
      :banner,
      request.status == :draft and request.drafted_fields != [] and
        not is_nil(request.source_text)
    )
  end

  defp assign_banner(socket), do: socket

  @doc "The page's place for the assistant: a conversation started here works on this request."
  def assistant_page_context(%{request: %{id: id}}) when is_binary(id), do: [intake_id: id]
  def assistant_page_context(_assigns), do: []

  defp draft_prompt(request) do
    "Draft this request (intake #{request.id}) from the text it was started from: " <>
      "write its title, one-sentence description and answers, name its systems from the " <>
      "registry with the role each plays, and list its flows and the data that moves, with " <>
      "update_intake. Leave out what the text does not say: those stay unanswered for me."
  end

  @impl true
  def handle_info({:conversation_changed, _subject}, socket), do: {:noreply, reload(socket)}
  def handle_info({:tasks_changed, _scope}, socket), do: {:noreply, reload(socket)}

  # Anything else (the test mail adapter tells the sending process of each
  # mail, and a copy of what someone said is mailed from this page) is not
  # for this page.
  def handle_info(_message, socket), do: {:noreply, socket}

  @impl true
  def handle_event("tab", %{"tab" => tab}, socket) when tab in @tabs do
    {:noreply,
     push_patch(socket,
       to:
         SystemsComponents.href(
           socket.assigns.tenant_query,
           "/requests/#{socket.assigns.request.id}",
           %{"tab" => tab}
         )
     )}
  end

  def handle_event("dismiss_banner", _params, socket),
    do: {:noreply, assign(socket, :banner, false)}

  def handle_event("inline_save", %{"field" => "decisions", "value" => value}, socket) do
    if builder_here?(socket),
      do: plan(socket, %{decisions: blank(value)}, "decisions"),
      else: {:noreply, refused(socket, "field", "decisions")}
  end

  def handle_event("handover_draft", %{"message" => text}, socket),
    do: {:noreply, assign(socket, :handover_text, text)}

  def handle_event("open_ask", %{"section" => key}, socket),
    do: {:noreply, assign(socket, :asking, key)}

  def handle_event("close_ask", _params, socket), do: {:noreply, assign(socket, :asking, nil)}

  def handle_event("open_check", %{"index" => index}, socket),
    do: {:noreply, assign(socket, :checking, String.to_integer(index))}

  def handle_event("close_check", _params, socket),
    do: {:noreply, assign(socket, :checking, nil)}

  def handle_event("open_waive", _params, socket), do: {:noreply, assign(socket, :waiving, true)}

  def handle_event("close_waive", _params, socket),
    do: {:noreply, assign(socket, :waiving, false)}

  def handle_event(event, params, socket) when event in @builder_events do
    if builder_here?(socket) do
      builder_event(event, params, socket)
    else
      Logger.error(
        "Requests: #{event} on #{socket.assigns.request.id} refused for user #{socket.assigns.current_user.id}: not its builder"
      )

      {:noreply,
       put_flash(socket, :error, "Only the request's builder or a tenant admin can do that.")}
    end
  end

  def handle_event(event, params, socket) when event in @write_events do
    %{request: request, current_user: user, can_admin: can_admin} = socket.assigns

    if write_allowed?(event, request, user, can_admin) do
      write_event(event, params, socket)
    else
      Logger.error("Requests: #{event} on #{request.id} refused for user #{user.id}")
      {:noreply, put_flash(socket, :error, "This request cannot be changed by you now.")}
    end
  end

  def handle_event(event, params, socket) when event in @admin_events do
    if socket.assigns.can_admin do
      admin_event(event, params, socket)
    else
      Logger.error(
        "Requests: #{event} refused for user #{socket.assigns.current_user.id}: not a tenant admin"
      )

      {:noreply, put_flash(socket, :error, "Only a tenant admin can do that.")}
    end
  end

  defp write_allowed?(event, request, user, can_admin)
       when event in ["submit", "answer_question"],
       do: Flow.submittable?(request.status) and (can_admin or requester?(request, user))

  defp write_allowed?(_event, request, user, can_admin), do: can_edit?(request, user, can_admin)

  # ---- Writes -------------------------------------------------------------

  defp write_event("inline_save", %{"field" => "title", "value" => value}, socket),
    do: save(socket, %{title: String.trim(value)}, "title")

  defp write_event("inline_save", %{"field" => "description", "value" => value}, socket),
    do: save(socket, %{description: blank(value)}, "description")

  defp write_event("inline_save", %{"field" => "answer:" <> key, "value" => value}, socket) do
    answers = Map.put(socket.assigns.request.answers, key, blank(value))
    save(socket, %{answers: answers}, key)
  end

  defp write_event("inline_save", %{"field" => field}, socket),
    do: {:noreply, refused(socket, "field", field)}

  defp write_event("save_answers", %{"answers" => given}, socket) do
    request = socket.assigns.request
    fields = fields(request)

    answers =
      Enum.reduce(given, request.answers, fn {key, value}, acc ->
        case Enum.find(fields, &(&1["key"] == key)) do
          nil -> acc
          field -> Map.put(acc, key, form_value(field, value, socket.assigns.options))
        end
      end)

    save(socket, %{answers: answers}, "answers")
  end

  defp write_event("pick_role", %{"field" => system_id, "value" => role}, socket) do
    systems =
      Enum.map(socket.assigns.request.systems, fn
        %{"id" => ^system_id} = system -> Map.put(system, "role", role)
        system -> system
      end)

    save(socket, %{systems: systems}, "systems")
  end

  defp write_event("add_system", %{"system" => %{"id" => id, "role" => role}}, socket)
       when id != "" do
    systems = socket.assigns.request.systems

    if Enum.any?(systems, &(&1["id"] == id)),
      do: {:noreply, socket},
      else: save(socket, %{systems: systems ++ [%{"id" => id, "role" => role}]}, "systems")
  end

  defp write_event("add_system", _params, socket), do: {:noreply, socket}

  defp write_event("remove_system", %{"id" => id}, socket),
    do:
      save(
        socket,
        %{systems: Enum.reject(socket.assigns.request.systems, &(&1["id"] == id))},
        "systems"
      )

  defp write_event("add_flow", %{"flow" => flow}, socket),
    do: save(socket, %{flows: socket.assigns.request.flows ++ [flow]}, "flows")

  defp write_event("remove_flow", %{"index" => index}, socket),
    do:
      save(
        socket,
        %{flows: List.delete_at(socket.assigns.request.flows, String.to_integer(index))},
        "flows"
      )

  defp write_event("add_data", %{"data" => row}, socket),
    do: save(socket, %{data_rows: socket.assigns.request.data_rows ++ [row]}, "data_rows")

  defp write_event("remove_data", %{"index" => index}, socket),
    do:
      save(
        socket,
        %{data_rows: List.delete_at(socket.assigns.request.data_rows, String.to_integer(index))},
        "data_rows"
      )

  defp write_event("submit", _params, socket), do: submit(socket, nil)

  defp write_event("answer_question", %{"answer" => answer}, socket) do
    case String.trim(answer) do
      "" -> {:noreply, assign(socket, :error, "Write the answer first.")}
      text -> submit(socket, text)
    end
  end

  # ---- The builder's work --------------------------------------------------

  defp builder_event("review_mark", %{"section" => key}, socket) when is_binary(key) do
    review =
      Map.put(socket.assigns.request.review || %{}, key, stamp(socket, %{"state" => "checked"}))

    plan(socket, %{review: review}, "the review of #{key}")
  end

  # A question on a section goes into the request's conversation, where the
  # requester answers it; the section stays Asked until it is checked.
  defp builder_event("review_ask", %{"section" => key, "question" => question}, socket) do
    %{request: request, tenant_id: tenant_id, current_user: user} = socket.assigns

    with text when text != "" <- String.trim(question),
         {:ok, _message} <-
           Threads.add_message(tenant_id, user, {:intake, request.id}, %{
             kind: :question,
             body: text
           }) do
      review =
        Map.put(
          request.review || %{},
          key,
          stamp(socket, %{"state" => "asked", "question" => text})
        )

      socket |> assign(:asking, nil) |> plan(%{review: review}, "the review of #{key}")
    else
      "" ->
        {:noreply, assign(socket, :error, "Write the question first.")}

      {:error, error} ->
        Logger.error("Requests: failed to ask on #{request.id}: #{inspect(error)}")
        {:noreply, put_flash(socket, :error, "Not asked: " <> ErrorMessage.human(error))}
    end
  end

  defp builder_event("estimate", %{"field" => field, "value" => value}, socket)
       when field in ["agent", "people", "until"] do
    value = if field == "until", do: value, else: String.to_integer(value)
    estimate = Map.put(socket.assigns.request.estimate || %{}, field, value)
    plan(socket, %{estimate: estimate}, "the estimate")
  end

  defp builder_event("plan_add_flow", %{"flow" => flow}, socket) do
    flow = Map.take(flow, ["starts_when", "name", "does"])

    if String.trim(flow["name"] || "") == "",
      do: {:noreply, assign(socket, :error, "Give the flow a name.")},
      else: plan(socket, %{flows: socket.assigns.request.flows ++ [flow]}, "flows")
  end

  defp builder_event("plan_remove_flow", %{"index" => index}, socket),
    do:
      plan(
        socket,
        %{flows: List.delete_at(socket.assigns.request.flows, String.to_integer(index))},
        "flows"
      )

  # The builder records a yes given elsewhere (on the phone, in a meeting).
  defp builder_event("record_yes", %{"system" => system_id} = params, socket) do
    yes = stamp(socket, %{"note" => blank(params["note"])})

    plan(
      socket,
      %{yeses: Map.put(socket.assigns.request.yeses || %{}, system_id, yes)},
      "the yes for #{system_id}"
    )
  end

  # Asks the person who decides: a question in their conversation.
  defp builder_event("ask_yes", %{"system" => system_id}, socket) do
    %{request: request, tenant_id: tenant_id, current_user: user, asks: asks} = socket.assigns

    with %{} = ask <- Enum.find(asks, &(&1.system_id == system_id)),
         {:ok, _} <-
           Threads.add_message(tenant_id, user, {:person, ask.decider_id}, %{
             kind: :question,
             body:
               "May we build \"#{request.title}\" against #{ask.system}? What it needs is on the request."
           }) do
      {:noreply,
       socket |> put_flash(:info, "#{ask.decider} was asked, in their conversation.") |> reload()}
    else
      nil ->
        {:noreply, socket}

      {:error, error} ->
        Logger.error("Requests: failed to ask for a yes on #{request.id}: #{inspect(error)}")
        {:noreply, put_flash(socket, :error, "Not asked: " <> ErrorMessage.human(error))}
    end
  end

  # Approve without the yes: the reason is kept, and every owner whose yes is
  # missing is told in their conversation.
  defp builder_event("waive_yes", %{"reason" => reason}, socket) do
    %{request: request, tenant_id: tenant_id, current_user: user, asks: asks} = socket.assigns

    case String.trim(reason) do
      "" ->
        {:noreply, assign(socket, :error, "Say why it goes on without the yes.")}

      reason ->
        with {:ok, request} <-
               Submissions.plan(request, user, %{yes_waived: stamp(socket, %{"reason" => reason})}),
             :ok <- tell_owners(tenant_id, user, request, asks, reason),
             {:ok, _} <-
               Submissions.transition(
                 request,
                 user,
                 :approved,
                 "Approved without every owner's yes: " <> reason
               ) do
          {:noreply, socket |> assign(waiving: false, error: nil) |> reload() |> saved()}
        else
          {:error, error} ->
            Logger.error(
              "Requests: failed to approve #{request.id} without a yes: #{inspect(error)}"
            )

            {:noreply,
             socket |> reload() |> assign(:error, "Not approved: " <> ErrorMessage.human(error))}
        end
    end
  end

  # What checks a line of What should happen: the tests picked for it, a
  # note on what else checks it, and a written verdict.
  defp builder_event("check_line", %{"check" => params}, socket) do
    request = socket.assigns.request

    attrs = %{
      test_ids: Map.get(params, "test_ids", []) |> List.wrap() |> Enum.reject(&(&1 == "")),
      note: params["note"],
      verdict: params["verdict"],
      holds: params["holds"] != "false"
    }

    allowed =
      case socket.assigns[:built] do
        %{choices: choices} -> Enum.map(choices, & &1.id)
        _ -> Built.choice_ids(socket.assigns.tenant_id, socket.assigns.links)
      end

    case Built.put_check(request.checks, params["line"], attrs, allowed) do
      {:ok, checks} ->
        socket |> assign(:checking, nil) |> plan(%{checks: checks}, "the checks")

      {:error, message} ->
        Logger.warning("Requests: check on #{request.id} refused: #{message}")
        {:noreply, assign(socket, :error, message)}
    end
  end

  defp builder_event("approve", _params, socket), do: move(socket, :approved, nil)
  defp builder_event("start_building", _params, socket), do: move(socket, :in_progress, nil)

  # Hand over: the message goes into the conversation, the request is done.
  defp builder_event("handover", %{"message" => text}, socket) do
    %{request: request, tenant_id: tenant_id, current_user: user} = socket.assigns

    with text when text != "" <- String.trim(text),
         {:ok, _} <-
           Threads.add_message(tenant_id, user, {:intake, request.id}, %{kind: :note, body: text}),
         {:ok, _} <- Submissions.transition(request, user, :done, text) do
      {:noreply, socket |> assign(:handover_text, nil) |> reload() |> saved()}
    else
      "" ->
        {:noreply,
         assign(
           socket,
           :error,
           "Write the message to #{person_name(request.requester, "the requester")} first."
         )}

      {:error, error} ->
        Logger.error("Requests: failed to hand over #{request.id}: #{inspect(error)}")
        {:noreply, assign(socket, :error, "Not handed over: " <> ErrorMessage.human(error))}
    end
  end

  defp builder_event(event, params, socket) do
    Logger.error("Requests: #{event} with #{inspect(params)} refused: unknown")
    {:noreply, refused(socket, "action", event)}
  end

  defp tell_owners(tenant_id, user, request, asks, reason) do
    asks
    |> Enum.filter(&is_nil(&1.yes))
    |> Enum.reduce_while(:ok, fn ask, :ok ->
      body =
        "#{Submissions.user_name(user)} approved \"#{request.title}\" against #{ask.system} without your yes: #{reason}"

      case Threads.add_message(tenant_id, user, {:person, ask.decider_id}, %{
             kind: :note,
             body: body
           }) do
        {:ok, _} -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp move(socket, to, note) do
    request = socket.assigns.request

    case Submissions.transition(request, socket.assigns.current_user, to, note) do
      {:ok, _} ->
        {:noreply, socket |> assign(:error, nil) |> reload() |> saved()}

      {:error, error} ->
        Logger.error("Requests: failed to move #{request.id} to #{to}: #{inspect(error)}")
        {:noreply, assign(socket, :error, "Not moved: " <> ErrorMessage.human(error))}
    end
  end

  defp plan(socket, attrs, what) do
    request = socket.assigns.request

    case Submissions.plan(request, socket.assigns.current_user, attrs) do
      {:ok, _} ->
        {:noreply, socket |> assign(:error, nil) |> reload() |> saved()}

      {:error, error} ->
        Logger.error("Requests: failed to save #{what} of #{request.id}: #{inspect(error)}")
        {:noreply, put_flash(socket, :error, "Not saved: " <> ErrorMessage.human(error))}
    end
  end

  defp stamp(socket, map) do
    Map.merge(map, %{
      "by" => Submissions.user_name(socket.assigns.current_user),
      "at" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    })
  end

  defp admin_event("move", %{"to" => to} = params, socket) do
    request = socket.assigns.request
    note = blank(params["note"])

    with to when not is_nil(to) <- Flow.parse(to),
         {:ok, _} <- Submissions.transition(request, socket.assigns.current_user, to, note) do
      {:noreply, socket |> reload() |> saved()}
    else
      nil ->
        {:noreply, refused(socket, "status", to)}

      {:error, error} ->
        Logger.error("Requests: failed to move #{request.id} to #{to}: #{inspect(error)}")
        {:noreply, put_flash(socket, :error, "Not moved: " <> ErrorMessage.human(error))}
    end
  end

  defp admin_event("assign", %{"value" => value}, socket) do
    request = socket.assigns.request
    assignee = if value in ["", "none"], do: nil, else: value

    case Submissions.assign(request, socket.assigns.current_user, assignee) do
      {:ok, _} ->
        {:noreply, socket |> reload() |> saved()}

      {:error, error} ->
        Logger.error(
          "Requests: failed to assign #{request.id} to #{inspect(assignee)}: #{inspect(error)}"
        )

        {:noreply, put_flash(socket, :error, "Not assigned: " <> ErrorMessage.human(error))}
    end
  end

  defp admin_event("delete_request", _params, socket) do
    request = socket.assigns.request

    case Submissions.delete(request, socket.assigns.current_user) do
      :ok ->
        {:noreply,
         socket
         |> put_flash(:info, "#{request.title} was deleted.")
         |> push_navigate(to: SystemsComponents.href(socket.assigns.tenant_query, "/work"))}

      {:error, error} ->
        Logger.error("Requests: failed to delete #{request.id}: #{inspect(error)}")
        {:noreply, put_flash(socket, :error, "Could not delete: " <> ErrorMessage.human(error))}
    end
  end

  defp save(socket, attrs, what) do
    request = socket.assigns.request

    case Submissions.save(request, socket.assigns.current_user, attrs) do
      {:ok, _updated} ->
        {:noreply, socket |> assign(:error, nil) |> reload() |> saved()}

      {:error, error} ->
        Logger.error("Requests: failed to save #{what} of #{request.id}: #{inspect(error)}")
        {:noreply, put_flash(socket, :error, "Not saved: " <> ErrorMessage.human(error))}
    end
  end

  defp submit(socket, note) do
    request = socket.assigns.request

    case Submissions.submit(request, socket.assigns.current_user, %{}, nil, note) do
      {:ok, _submitted} ->
        {:noreply,
         socket |> assign(error: nil, submit_errors: %{}, banner: false) |> reload() |> saved()}

      {:error, error} ->
        Logger.error("Requests: failed to submit #{request.id}: #{inspect(error)}")
        errors = Submissions.field_errors(error)

        message =
          if errors == %{},
            do: "Not submitted: " <> ErrorMessage.human(error),
            else: "Not submitted: some required answers are missing."

        {:noreply, assign(socket, error: message, submit_errors: errors)}
    end
  end

  defp form_value(%{"type" => type}, value, options)
       when type in ~w(system environment pipeline api_definition) do
    case blank(value) do
      nil ->
        nil

      id ->
        name =
          options
          |> Map.get(type, [])
          |> Enum.find_value(id, fn
            {name, ^id} -> name
            _ -> nil
          end)

        %{"id" => id, "name" => name}
    end
  end

  defp form_value(%{"type" => "multiple_choice"}, value, _options),
    do: value |> List.wrap() |> Enum.reject(&(&1 in [nil, ""]))

  defp form_value(_field, value, _options), do: blank(value)

  defp blank(nil), do: nil

  defp blank(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      text -> text
    end
  end

  defp blank(value), do: value

  # ---- Loading ------------------------------------------------------------

  defp reload(socket), do: load(socket, socket.assigns.request.id)

  defp load(socket, id) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    case Submissions.get(tenant_id, user, id) do
      {:ok, nil} ->
        not_found(socket, "That request is not there.")

      {:ok, request} ->
        socket
        |> assign(:request, request)
        |> assign(:page_title, request.title)
        |> assign(:links, Submissions.resolve_links(request))
        |> load_conversation(request)
        |> load_registry()
        |> load_work(request)
        |> load_options(request)
        |> assign_new(:members, fn -> Submissions.members(tenant_id) end)
        |> assign_built()

      {:error, error} ->
        Logger.error("Requests: failed to read #{id}: #{inspect(error)}")
        not_found(socket, "The request could not be read: " <> ErrorMessage.human(error))
    end
  end

  # What was built, for Hand over: read only while that tab is open, since
  # where each pipeline runs reads every environment's set.
  defp assign_built(%{assigns: %{tab: "handover", request: %{}}} = socket),
    do:
      assign(
        socket,
        :built,
        Built.built(socket.assigns.tenant_id, socket.assigns.links, socket.assigns.request.checks)
      )

  defp assign_built(socket), do: socket

  # The owners' yeses, the tasks and their time, and what finished requests
  # against the same systems took: the builder's tabs and rail.
  defp load_work(socket, request) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    asks =
      case Owners.asks(request) do
        {:ok, asks} ->
          asks

        {:error, error} ->
          Logger.error(
            "Requests: failed to read who decides for #{request.id}: #{inspect(error)}"
          )

          []
      end

    tasks =
      case Tasks.list(tenant_id, user, %{intake_id: request.id}) do
        {:ok, tasks} ->
          tasks

        {:error, error} ->
          Logger.error("Requests: failed to list the tasks of #{request.id}: #{inspect(error)}")
          []
      end

    estimate_from =
      if Builder.builder?(request, user, socket.assigns.can_admin) and
           request.status in [:submitted, :needs_information],
         do:
           Tasks.suggest_estimate(tenant_id, user, Enum.map(request.systems, & &1["id"]))
           |> Enum.reject(&(&1.id == request.id)),
         else: []

    assign(socket,
      asks: asks,
      tasks: tasks,
      time: Tasks.totals(tenant_id, tasks),
      estimate_from: estimate_from
    )
  end

  # The tab counts, and the messages answers were taken from.
  defp load_conversation(socket, request) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns
    subject = {:intake, request.id}

    sources =
      if map_size(request.answer_sources || %{}) == 0 do
        %{}
      else
        case Threads.messages(tenant_id, user, subject) do
          {:ok, messages} ->
            Map.new(messages, &{&1.id, &1})

          {:error, error} ->
            Logger.error(
              "Requests: failed to read the messages of #{request.id}: #{inspect(error)}"
            )

            %{}
        end
      end

    assign(socket, counts: Threads.counts(tenant_id, user, subject), sources: sources)
  end

  @doc false
  def source_line(request, key, sources) do
    with id when is_binary(id) <- Map.get(request.answer_sources || %{}, key),
         %{} = message <- Map.get(sources, id) do
      what = if message.kind == :mail, do: "mail", else: "message"
      "From #{message.author_name}'s #{what}, #{Calendar.strftime(message.said_at, "%-d %b")}"
    else
      _ -> nil
    end
  end

  defp not_found(socket, message) do
    socket
    |> put_flash(:error, message)
    |> push_navigate(to: SystemsComponents.href(socket.assigns.tenant_query, "/work"))
  end

  defp load_registry(socket) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    registry =
      case Systems.list(tenant_id, user) do
        {:ok, systems} ->
          systems

        {:error, error} ->
          Logger.error("Requests: failed to list the systems of #{tenant_id}: #{inspect(error)}")
          []
      end

    deciders =
      case People.deciders(tenant_id, user) do
        {:ok, deciders} ->
          deciders

        {:error, error} ->
          Logger.error("Requests: failed to read the deciders of #{tenant_id}: #{inspect(error)}")
          %{}
      end

    assign(socket, registry: registry, deciders: deciders)
  end

  defp load_options(socket, request) do
    kinds =
      request
      |> fields()
      |> Enum.map(& &1["type"])
      |> Enum.filter(&(&1 in ~w(system environment pipeline api_definition)))
      |> Enum.uniq()

    options =
      Map.new(kinds, fn kind ->
        case Links.options(socket.assigns.tenant_id, String.to_existing_atom(kind)) do
          {:ok, options} -> {kind, options}
          {:error, _error} -> {kind, []}
        end
      end)

    assign(socket, :options, options)
  end

  # ---- For the template ---------------------------------------------------

  @doc false
  def request_systems(request, registry, deciders) do
    by_id = Map.new(registry, &{&1.id, &1})

    for %{"id" => id} = entry <- request.systems do
      system = Map.get(by_id, id)

      %{
        id: id,
        role: entry["role"] || "other",
        name: if(system, do: system.name, else: "Removed system"),
        system: system,
        owner: Map.get(deciders, id)
      }
    end
  end

  @doc false
  def brief(request, links), do: Markdown.render(request, links: links)
end
