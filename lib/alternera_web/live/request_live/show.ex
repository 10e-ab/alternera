defmodule AlterneraWeb.RequestLive.Show do
  @moduledoc """
  One request's page, `/requests/:id` (`intake-page.html`), drawn as the
  context module's record page: the title and one sentence edited in
  place, a property strip, tabs and a right rail.

    * **The request**: the answers whose section is The request.
    * **Systems and data**: the picture drawn from the request's systems,
      the systems from the registry with the role each plays (sends,
      receives, looked up), what happens flow by flow, the data that
      moves, and the answers whose section is Systems and data.
    * **Technical details**: the answers whose section is Technical
      details.

  On the three, a long answer is a prose section written in place, marked
  while it is the assistant's draft, and any other a row saved as it
  changes (`prose_cards/1`, `answer_rows/1`); a question's section decides
  the tab (`Intakes.Form.tab/1`).
    * **Conversation**: what was said about it, with the assistant's
      suggested changes.
    * **Changes**: every version, newest first, the coming changes above
      them; filtered to what changed since it was built or since a
      decider's yes, or two versions compared.
    * **Result and history**: what was built from it (the intake's links),
      each with the version it was built against, and its history.
    * **What the assistant reads**: the brief, the same Markdown an agent
      gets from `get_intake` and the Markdown export.
    * **Rail**: what is still missing, the details, the people.

  The answers are never locked. The requester, the builder and a tenant
  admin change them in any status (the resource's policies decide again):
  while the request is a draft directly, after its first submit through
  its draft change (`Intakes.Versions`), which the change bar at the
  bottom saves as the next version, a coming one with a start date, or
  throws away. An editor who has not joined an open draft change sees the
  saved version and a line saying the draft is open; changing an answer
  joins it. A tenant admin moves its status and picks its builder. Every
  write is logged when it fails.
  """

  use AlterneraWeb, :live_view

  require Logger

  import AlterneraWeb.Components.RecordPage
  import AlterneraWeb.Components.SideNav, only: [side_nav: 1]
  import AlterneraWeb.RequestLive.Components
  import AlterneraWeb.RequestLive.Changes

  alias Alternera.Conversations.Threads
  alias Alternera.ErrorMessage
  alias Alternera.Intakes.Built
  alias Alternera.Intakes.Flow
  alias Alternera.Intakes.Links
  alias Alternera.Intakes.Markdown
  alias Alternera.Intakes.Owners
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Versions
  alias Alternera.Landscape.People
  alias Alternera.Landscape.Systems
  alias Alternera.Work.Tasks
  alias AlterneraWeb.Components.Picture
  alias AlterneraWeb.RequestLive.Builder
  alias AlterneraWeb.SystemsLive.Components, as: SystemsComponents

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_required}

  @tabs ~w(request systems technical conversation documents changes result brief review scope work handover)
  @builder_tabs ~w(review scope work handover)
  @builder_events ~w(review_mark review_ask estimate plan_add_flow plan_remove_flow
                     plan_pick_flow record_yes
                     ask_yes waive_yes approve start_building handover check_line)
  @write_events ~w(inline_save save_answers pick_role add_system remove_system add_flow
                   remove_flow pick_flow add_data remove_data submit undo_change discard_change
                   save_change look_at_draft reschedule withdraw_coming)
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
     |> assign(:pipelines, [])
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
     |> assign(:task_open, false)
     |> assign(:open_task, nil)
     |> assign(:banner, false)
     |> assign(:asked, false)
     |> assign(:error, nil)
     |> assign(:submit_errors, %{})
     |> assign(:view, nil)
     |> assign(:draft, nil)
     |> assign(:drafting, false)
     |> assign(:looking, false)
     |> assign(:versions, %{saved: [], coming: []})
     |> assign(:marks, %{})
     |> assign(:changes_filter, "all")
     |> assign(:compare, nil)
     |> assign(:rescheduling, nil)}
  end

  @impl true
  def handle_params(%{"id" => id} = params, _uri, socket) do
    same_request? = match?(%{id: ^id}, socket.assigns.request)

    socket =
      if same_request?,
        do: socket,
        else: socket |> load(id) |> assign_banner()

    tab = shown_tab(socket, params["tab"])

    # An open task keeps its width while the section stays the same: its
    # panel is still mounted, with the task open.
    task_open = socket.assigns.task_open and same_request? and socket.assigns.tab == tab

    socket =
      socket
      |> assign(tab: tab, task_open: task_open, open_task: params["task"])
      |> assign_built()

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
      request.status == :submitted -> "review"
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

  # The tab asked for, if this user may see it; else The request. An
  # address from before Files was named Documents (`?tab=files`) opens
  # Documents.
  defp shown_tab(socket, "files"), do: shown_tab(socket, "documents")

  defp shown_tab(socket, asked) do
    tab = if asked in @tabs, do: asked, else: default_tab(socket)

    if tab in @builder_tabs and not builder_here?(socket) and not tasks_here?(socket, tab),
      do: "request",
      else: tab
  end

  # Tasks is a builder's tab, but a request's tasks are seen by everyone
  # once it has any, a draft's included.
  defp tasks_here?(%{assigns: %{tasks: [_ | _]}}, "work"), do: true
  defp tasks_here?(_socket, _tab), do: false

  # Someone who is not the builder sees Tasks only while there are tasks:
  # when the last one goes, they go back to The request.
  defp leave_empty_tasks(%{assigns: %{tab: "work"}} = socket) do
    if builder_here?(socket) or tasks_here?(socket, "work") do
      socket
    else
      push_patch(socket,
        to:
          SystemsComponents.href(
            socket.assigns.tenant_query,
            "/requests/#{socket.assigns.request.id}",
            %{"tab" => "request"}
          )
      )
    end
  end

  defp leave_empty_tasks(socket), do: socket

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

  def handle_info({:tasks_changed, _scope}, socket),
    do: {:noreply, socket |> reload() |> leave_empty_tasks()}

  # A task's page in the Tasks section takes the right-hand column's width.
  def handle_info({:task_open, open?}, socket), do: {:noreply, assign(socket, :task_open, open?)}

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

  def handle_event("changes_filter", %{"filter" => filter}, socket)
      when filter in ~w(all built yes) do
    {:noreply, assign(socket, changes_filter: filter, compare: nil)}
  end

  def handle_event("compare", %{"compare" => %{"from" => from, "to" => to}}, socket) do
    with {from, ""} <- Integer.parse(from),
         {to, ""} <- Integer.parse(to) do
      {:noreply, assign(socket, :compare, {min(from, to), max(from, to)})}
    else
      _ -> {:noreply, assign(socket, :compare, nil)}
    end
  end

  def handle_event("close_compare", _params, socket),
    do: {:noreply, assign(socket, :compare, nil)}

  def handle_event("open_reschedule", %{"id" => id}, socket),
    do: {:noreply, assign(socket, :rescheduling, id)}

  def handle_event("close_reschedule", _params, socket),
    do: {:noreply, assign(socket, :rescheduling, nil)}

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

  defp write_allowed?("submit", request, user, can_admin),
    do: Flow.submittable?(request.status) and (can_admin or requester?(request, user))

  defp write_allowed?(_event, request, user, can_admin), do: can_edit?(request, user, can_admin)

  # ---- Writes -------------------------------------------------------------

  defp write_event("inline_save", %{"field" => "title", "value" => value}, socket),
    do: save(socket, %{title: String.trim(value)}, "title")

  defp write_event("inline_save", %{"field" => "description", "value" => value}, socket),
    do: save(socket, %{description: blank(value)}, "description")

  defp write_event("inline_save", %{"field" => "answer:" <> key, "value" => value}, socket) do
    answers = Map.put(socket.assigns.view.answers, key, blank(value))
    save(socket, %{answers: answers}, key)
  end

  defp write_event("inline_save", %{"field" => field}, socket),
    do: {:noreply, refused(socket, "field", field)}

  defp write_event("save_answers", %{"answers" => given}, socket) do
    request = socket.assigns.view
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
      Enum.map(socket.assigns.view.systems, fn
        %{"id" => ^system_id} = system -> Map.put(system, "role", role)
        system -> system
      end)

    save(socket, %{systems: systems}, "systems")
  end

  defp write_event("add_system", %{"system" => %{"id" => id, "role" => role}}, socket)
       when id != "" do
    systems = socket.assigns.view.systems

    if Enum.any?(systems, &(&1["id"] == id)),
      do: {:noreply, socket},
      else: save(socket, %{systems: systems ++ [%{"id" => id, "role" => role}]}, "systems")
  end

  defp write_event("add_system", _params, socket), do: {:noreply, socket}

  defp write_event("remove_system", %{"id" => id}, socket),
    do:
      save(
        socket,
        %{systems: Enum.reject(socket.assigns.view.systems, &(&1["id"] == id))},
        "systems"
      )

  defp write_event("add_flow", %{"flow" => flow}, socket),
    do: save(socket, %{flows: socket.assigns.view.flows ++ [flow_params(flow)]}, "flows")

  defp write_event("pick_flow", %{"field" => field, "value" => value}, socket) do
    case pick_flow(socket.assigns.view.flows, field, value) do
      {:ok, flows} -> save(socket, %{flows: flows}, "flows")
      :error -> {:noreply, socket}
    end
  end

  defp write_event("remove_flow", %{"index" => index}, socket),
    do:
      save(
        socket,
        %{flows: List.delete_at(socket.assigns.view.flows, String.to_integer(index))},
        "flows"
      )

  defp write_event("add_data", %{"data" => row}, socket),
    do: save(socket, %{data_rows: socket.assigns.view.data_rows ++ [row]}, "data_rows")

  defp write_event("remove_data", %{"index" => index}, socket),
    do:
      save(
        socket,
        %{data_rows: List.delete_at(socket.assigns.view.data_rows, String.to_integer(index))},
        "data_rows"
      )

  defp write_event("submit", _params, socket), do: submit(socket, nil)

  # Looking at a draft change someone else opened: the page shows it, and
  # the next change joins it.
  defp write_event("look_at_draft", _params, socket),
    do: {:noreply, socket |> assign(:looking, true) |> reload()}

  defp write_event("undo_change", %{"key" => key}, socket) do
    %{request: request, current_user: user} = socket.assigns

    case Versions.undo(request, user, key) do
      {:ok, _draft} ->
        {:noreply, socket |> assign(:error, nil) |> reload()}

      {:error, error} ->
        Logger.error(
          "Requests: failed to undo #{key} in the draft of #{request.id}: #{inspect(error)}"
        )

        {:noreply, put_flash(socket, :error, "Not undone: " <> ErrorMessage.human(error))}
    end
  end

  defp write_event("discard_change", _params, socket) do
    %{request: request, current_user: user} = socket.assigns

    case Versions.discard(request, user) do
      :ok ->
        {:noreply,
         socket
         |> assign(error: nil, looking: false)
         |> reload()
         |> put_flash(:info, "The draft change was thrown away.")}

      {:error, error} ->
        Logger.error(
          "Requests: failed to throw away the draft of #{request.id}: #{inspect(error)}"
        )

        {:noreply, put_flash(socket, :error, "Not thrown away: " <> ErrorMessage.human(error))}
    end
  end

  defp write_event("save_change", %{"change" => params}, socket) do
    %{request: request, current_user: user} = socket.assigns

    starts_on =
      with "true" <- params["starts"],
           {:ok, day} <- Date.from_iso8601(params["starts_on"] || "") do
        day
      else
        _ -> nil
      end

    case Versions.save(request, user, why: params["why"], starts_on: starts_on) do
      {:ok, %{version: version}} ->
        {:noreply,
         socket
         |> assign(error: nil, looking: false)
         |> reload()
         |> put_flash(:info, "Saved as version #{version.number}.")}

      {:ok, %{coming: coming}} ->
        {:noreply,
         socket
         |> assign(error: nil, looking: false)
         |> reload()
         |> put_flash(:info, "Saved as a change coming on #{day(coming.starts_on)}.")}

      {:error, error} ->
        Logger.error("Requests: failed to save the draft of #{request.id}: #{inspect(error)}")
        {:noreply, assign(socket, :error, "Not saved: " <> ErrorMessage.human(error))}
    end
  end

  defp write_event("reschedule", %{"coming" => %{"id" => id, "starts_on" => day}}, socket) do
    %{request: request, current_user: user} = socket.assigns

    with %{} = coming <- Enum.find(socket.assigns.versions.coming, &(&1.id == id)),
         {:ok, day} <- Date.from_iso8601(day),
         {:ok, _} <- Versions.reschedule(coming, request, user, day) do
      {:noreply, socket |> assign(rescheduling: nil, error: nil) |> reload() |> saved()}
    else
      nil ->
        {:noreply, socket}

      {:error, error} ->
        Logger.error(
          "Requests: failed to move the coming change #{id} of #{request.id}: #{inspect(error)}"
        )

        {:noreply, assign(socket, :error, "Not moved: " <> ErrorMessage.human(error))}
    end
  end

  defp write_event("withdraw_coming", %{"id" => id}, socket) do
    %{request: request, current_user: user} = socket.assigns

    with %{} = coming <- Enum.find(socket.assigns.versions.coming, &(&1.id == id)),
         :ok <- Versions.withdraw(coming, request, user) do
      {:noreply, socket |> assign(rescheduling: nil, error: nil) |> reload() |> saved()}
    else
      nil ->
        {:noreply, socket}

      {:error, error} ->
        Logger.error(
          "Requests: failed to withdraw the coming change #{id} of #{request.id}: #{inspect(error)}"
        )

        {:noreply, assign(socket, :error, "Not withdrawn: " <> ErrorMessage.human(error))}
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
    flow = flow_params(flow)

    if String.trim(flow["name"] || "") == "",
      do: {:noreply, assign(socket, :error, "Give the flow a name.")},
      else: plan_or_save(socket, %{flows: socket.assigns.view.flows ++ [flow]}, "flows")
  end

  defp builder_event("plan_pick_flow", %{"field" => field, "value" => value}, socket) do
    case pick_flow(socket.assigns.view.flows, field, value) do
      {:ok, flows} -> plan_or_save(socket, %{flows: flows}, "flows")
      :error -> {:noreply, socket}
    end
  end

  defp builder_event("plan_remove_flow", %{"index" => index}, socket),
    do:
      plan_or_save(
        socket,
        %{flows: List.delete_at(socket.assigns.view.flows, String.to_integer(index))},
        "flows"
      )

  # The builder records a yes given elsewhere (on the phone, in a meeting).
  defp builder_event("record_yes", %{"system" => system_id} = params, socket) do
    yes =
      stamp(socket, %{
        "note" => blank(params["note"]),
        "version" => socket.assigns.request.version
      })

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
      holds: params["holds"] != "false",
      version: request.version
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

  # The builder brings what was built up to the request's version now.
  defp builder_event("built_against", %{"link" => id}, socket) do
    %{request: request, current_user: user} = socket.assigns

    with %{link: link} <- Enum.find(socket.assigns.links, &(&1.link.id == id)),
         {:ok, _} <- Submissions.built_against(link, request, user, request.version) do
      {:noreply, socket |> assign(:error, nil) |> reload() |> saved()}
    else
      nil ->
        {:noreply, socket}

      {:error, error} ->
        Logger.error(
          "Requests: failed to mark #{id} of #{request.id} as up to date: #{inspect(error)}"
        )

        {:noreply, assign(socket, :error, "Not marked: " <> ErrorMessage.human(error))}
    end
  end

  defp builder_event("approve", _params, socket), do: move(socket, :approved, nil)
  defp builder_event("start_building", _params, socket), do: move(socket, :in_progress, nil)

  # Hand over: the message goes into the conversation, the request is built
  # (as of its version now).
  defp builder_event("handover", %{"message" => text}, socket) do
    %{request: request, tenant_id: tenant_id, current_user: user} = socket.assigns

    with text when text != "" <- String.trim(text),
         {:ok, _} <-
           Threads.add_message(tenant_id, user, {:intake, request.id}, %{kind: :note, body: text}),
         {:ok, _} <- Submissions.transition(request, user, :built, text) do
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

  # The builder's plan writes the request directly until it is submitted,
  # then its flows are a change like any other.
  defp plan_or_save(%{assigns: %{request: %{version: 0}}} = socket, attrs, what),
    do: plan(socket, attrs, what)

  defp plan_or_save(socket, attrs, what), do: save(socket, attrs, what)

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

  # Before the first submit the request is written directly; after it, the
  # change goes into the draft change, and the bar opens.
  defp save(%{assigns: %{request: %{version: version}}} = socket, attrs, what)
       when version > 0 do
    %{request: request, view: view, current_user: user} = socket.assigns

    case Versions.put(request, user, draft_values(view, attrs)) do
      {:ok, _draft} ->
        {:noreply, socket |> assign(error: nil, looking: true) |> reload()}

      {:error, error} ->
        Logger.error(
          "Requests: failed to put #{what} of #{request.id} in its draft change: #{inspect(error)}"
        )

        {:noreply, put_flash(socket, :error, "Not changed: " <> ErrorMessage.human(error))}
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

  # The draft change's keys for what a write sets: each answer that differs
  # from what the editor sees, and each part by its key.
  defp draft_values(view, attrs) do
    parts = Map.new(Versions.parts(), fn {key, attribute} -> {attribute, key} end)

    Enum.reduce(attrs, %{}, fn
      {:answers, answers}, acc ->
        for {key, value} <- answers,
            not Versions.same?(Map.get(view.answers || %{}, key), value),
            into: acc,
            do: {key, value}

      {attribute, value}, acc ->
        case Map.fetch(parts, attribute) do
          {:ok, key} -> Map.put(acc, key, value)
          :error -> acc
        end
    end)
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
        |> load_versions(request)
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

  # The versions and coming changes, the draft change for someone who may
  # change the request, and what the page shows: the draft over the saved
  # version for whoever has joined it (or asked to look), the saved version
  # with a line about the draft for everyone else.
  defp load_versions(socket, request) do
    %{current_user: user, can_admin: can_admin} = socket.assigns

    versions =
      case Versions.list(request, user) do
        {:ok, versions} ->
          versions

        {:error, error} ->
          Logger.error(
            "Requests: failed to read the versions of #{request.id}: #{inspect(error)}"
          )

          %{saved: [], coming: []}
      end

    draft =
      if request.version > 0 and can_edit?(request, user, can_admin) do
        case Versions.draft(request, user) do
          {:ok, draft} ->
            draft

          {:error, error} ->
            Logger.error(
              "Requests: failed to read the draft change of #{request.id}: #{inspect(error)}"
            )

            nil
        end
      end

    drafting = draft != nil and (socket.assigns.looking or joined?(draft, user))
    view = if drafting, do: Versions.view(request, draft), else: request

    assign(socket,
      versions: versions,
      draft: draft,
      drafting: drafting,
      view: view,
      marks: change_marks(request, draft, drafting, versions)
    )
  end

  defp joined?(draft, user),
    do:
      draft.started_by_id == user.id or
        Enum.any?(draft.marks, fn {_key, mark} -> mark["by_id"] == user.id end)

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
           request.status == :submitted,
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

    assign(socket, registry: registry, deciders: deciders, pipelines: pipelines(tenant_id, user))
  end

  # The tenant's pipelines the user can see, `{id, name}` by name: what a
  # flow can be linked to once it is built.
  defp pipelines(tenant_id, user) do
    Alternera.Pipelines.Pipeline
    |> Ash.Query.select([:id, :name])
    |> Ash.Query.sort(name: :asc)
    |> Ash.read(actor: user, tenant: tenant_id)
    |> case do
      {:ok, pipelines} ->
        Enum.map(pipelines, &{to_string(&1.id), &1.name})

      {:error, error} ->
        Logger.error("Requests: failed to list the pipelines of #{tenant_id}: #{inspect(error)}")
        []
    end
  end

  # A flow from a form: its own keys, trimmed, blanks left out; `from` and
  # `to` hold one system each from the form, as a list of one, or "none"
  # (Alternera itself), an empty list.
  defp flow_params(flow) do
    for key <- ~w(starts_when name does from comes_through goes_through to pipeline_id),
        value = String.trim(flow[key] || ""),
        value != "",
        into: %{},
        do: {key, flow_value(key, value)}
  end

  defp flow_value(key, "none") when key in ~w(from to), do: []
  defp flow_value(key, value) when key in ~w(from to), do: String.split(value, ",", trim: true)
  defp flow_value(_key, value), do: value

  # A pick on one flow's row: `field` is "<index>:<key>", a `from` or `to`
  # value one id or several joined by commas, or "none"; an empty value
  # takes the key out (every sender, every system, straight to Alternera,
  # not built yet).
  defp pick_flow(flows, field, value) do
    with [index, key] when key in ~w(from comes_through goes_through to pipeline_id) <-
           String.split(field, ":"),
         {index, ""} <- Integer.parse(index),
         %{} = flow <- Enum.at(flows, index) do
      value = String.trim(value)

      flow =
        if value == "",
          do: Map.delete(flow, key),
          else: Map.put(flow, key, flow_value(key, value))

      {:ok, List.replace_at(flows, index, flow)}
    else
      _other ->
        Logger.warning("Requests: a pick on a flow named no flow: #{inspect(field)}")
        :error
    end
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

  @doc false
  # The registry's names by id, for the words of a change to the systems.
  def system_names(registry), do: Map.new(registry, &{&1.id, &1.name})

  # The long answers on a tab, as prose: each edited in place, with its
  # draft and version marks. One "drafted" note when the assistant wrote
  # every paragraph there is on the tab; a mark on each of its paragraphs
  # once a person has written some of the others.
  attr :tab, :string, required: true
  attr :view, :map, required: true
  attr :request, :map, required: true
  attr :marks, :map, required: true
  attr :asks, :any, required: true
  attr :sources, :any, required: true
  attr :editable, :boolean, required: true
  attr :all_fields, :list, required: true
  attr :names, :map, required: true
  attr :rest, :global

  defp prose_cards(assigns) do
    written =
      Enum.filter(
        prose_fields(assigns.request, assigns.tab),
        &(Map.get(assigns.view.answers, &1["key"]) not in [nil, ""])
      )

    drafted = Enum.filter(written, &(&1["key"] in assigns.request.drafted_fields))

    assigns =
      assign(assigns,
        fields: prose_fields(assigns.view, assigns.tab),
        all_drafted: drafted != [] and drafted == written
      )

    ~H"""
    <p
      :if={@all_drafted}
      class="alternera-drafted mb-4"
      id={if @tab == "request", do: "request-drafted-note", else: "request-#{@tab}-drafted-note"}
    >
      Drafted by the assistant from your text · click any paragraph to edit it
    </p>
    <div
      :for={field <- @fields}
      id={"request-prose-#{field["key"]}"}
      class="alternera-card alternera-prose-card px-5 py-4 mb-3.5"
    >
      <.prose_section
        id={"request-answer-#{field["key"]}"}
        heading={field["label"]}
        field={"answer:" <> field["key"]}
        value={Map.get(@view.answers, field["key"])}
        editable={@editable}
        drafted={field["key"] in @request.drafted_fields and not @all_drafted}
        source={source_line(@request, field["key"], @sources)}
        empty={field["help"] || "Nothing written yet."}
      />
      <.mark_line
        key={field["key"]}
        marks={@marks}
        request={@request}
        fields={@all_fields}
        names={@names}
        asks={@asks}
        editable={@editable}
      />
    </div>
    """
  end

  # The other answers on a tab, one row each, saved as they change. The
  # form of Technical details keeps the id `request-answers`.
  attr :tab, :string, required: true
  attr :heading, :string, required: true
  attr :view, :map, required: true
  attr :request, :map, required: true
  attr :marks, :map, required: true
  attr :asks, :any, required: true
  attr :sources, :any, required: true
  attr :options, :map, required: true
  attr :submit_errors, :map, required: true
  attr :editable, :boolean, required: true
  attr :missing, :list, required: true
  attr :submittable, :boolean, required: true
  attr :all_fields, :list, required: true
  attr :names, :map, required: true

  defp answer_rows(assigns) do
    assigns = assign(assigns, :fields, detail_fields(assigns.view, assigns.tab))

    ~H"""
    <form
      :if={@fields != []}
      id={if @tab == "technical", do: "request-answers", else: "request-answers-#{@tab}"}
      class="mb-3.5"
      phx-change="save_answers"
      phx-submit="save_answers"
    >
      <div class="alternera-page-group">{@heading}</div>
      <div class="alternera-card alternera-answers">
        <div
          :for={field <- @fields}
          class="alternera-answer-row"
          id={"request-field-#{field["key"]}"}
          data-missing={field in @missing}
          data-changed={match?(%{draft: %{}}, @marks[field["key"]])}
        >
          <div class="alternera-answer-label">
            {field["label"]}
            <span :if={field in @missing} class="alternera-needed">· {if @submittable,
              do: "needed before you can submit",
              else: "not answered yet"}</span>
            <span :if={field["required"] and field not in @missing}>· required</span>
            <small :if={field["help"]} class="block alternera-page-note">{field["help"]}</small>
          </div>
          <div class="alternera-answer-value">
            <.answer_control
              field={field}
              value={Map.get(@view.answers, field["key"])}
              options={Map.get(@options, field["type"], [])}
              editable={@editable}
            />
            <span :if={field["key"] in @request.drafted_fields} class="alternera-drafted-tag">drafted</span>
            <span :if={source_line(@request, field["key"], @sources)} class="alternera-source">
              {source_line(@request, field["key"], @sources)}
            </span>
            <.mark_line
              key={field["key"]}
              marks={@marks}
              request={@request}
              fields={@all_fields}
              names={@names}
              asks={@asks}
              editable={@editable}
            />
            <span :if={@submit_errors[field["key"]]} class="alternera-field-error">{@submit_errors[
              field["key"]
            ]}</span>
          </div>
        </div>
      </div>
    </form>
    """
  end
end
