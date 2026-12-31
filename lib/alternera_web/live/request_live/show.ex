defmodule AlterneraWeb.RequestLive.Show do
  @moduledoc """
  One request's page, `/requests/:id` (`intake-page.html`), drawn as the
  context module's record page: the title and one sentence edited in
  place, a property strip, tabs and a right rail.

    * **The request**: the answers whose section is The request.
    * **Landscape**: the picture drawn from the request's systems,
      the systems from the registry with the role each plays (sends,
      receives, sends and receives, looked up), what happens flow by flow, the data that
      moves, and the answers whose section is Landscape.
    * **Features**: the scenarios the request adds to, rewords in and
      removes from its spec, feature by feature, each with its proof
      (`RequestLive.Features`, over `Intakes.ScenarioChanges`); a build
      writes them into the spec.
    * **Technical details**: the answers whose section is Technical
      details.

  On the three, a long answer is a prose section written in place, marked
  while it is the assistant's draft, and any other a row saved as it
  changes (`prose_cards/1`, `answer_rows/1`); a question's section decides
  the tab (`Intakes.Form.tab/1`).
    * **Draft**: the drafts the request holds of the pipelines it links to or names on a flow, each
      a copy worked on while its pipeline stays as it is
      (`RequestLive.Drafts`, over `Intakes.Drafts`). A tenant admin's and a
      developer's from the start, the builder's once the request is
      submitted, and everyone's once there is a draft.
    * **Conversation**: what was said about it, with the assistant's
      suggested changes.
    * **Changes**: one timeline, newest first: each person's changes
      folded together, what happened to it on the way (submitted, a yes
      given or gone stale, moved, built with the version it stamped), the
      coming changes above; filtered to what happened since it was built
      or since a decider's yes.
    * **Pipeline changes**: the pipeline revisions saved for its tasks,
      grouped by the build they went into (`Work.PipelineChanges`).
    * **Result and history**: what was built from it (the intake's links),
      each with how far the request had got when it was built, where each
      runs with the linked pipelines' tests, and its history.
    * **What the assistant reads**: the brief, the same Markdown an agent
      gets from `get_request` and the Markdown export.
    * **Rail**: the next step (for the builder of a request in progress:
      how far its changed scenarios are proven and Mark version N as built, which
      opens the dialog with the message to the requester), the proof of
      the change, what is still missing, the details, the people.

  The answers are never locked. The requester, the builder, a tenant admin
  and a developer change them in any status (the resource's policies decide
  again),
  and each change is saved as it is made: while the request is a draft
  without a history, after its first submit through
  `Intakes.Versions.write/4`, which keeps it on the Changes tab. A tenant
  admin or a developer moves its status, picks its builder and deletes it
  (`:can_build`); deleting someone else's message or file stays the tenant
  admin's (`:can_admin`, passed to the panels). Every write is logged when
  it fails.
  """

  use AlterneraWeb, :live_view

  require Logger

  import AlterneraWeb.Components.RecordPage
  import AlterneraWeb.Components.SideNav, only: [side_nav: 1]
  import AlterneraWeb.RequestLive.Components
  import AlterneraWeb.RequestLive.Changes

  alias Alternera.Alerts.DraftRules
  alias Alternera.Conversations.Requests
  alias Alternera.Conversations.Threads
  alias Alternera.ErrorMessage
  alias Alternera.Intakes.Built
  alias Alternera.Intakes.Drafts
  alias Alternera.Intakes.Estimate
  alias Alternera.Intakes.Flow
  alias Alternera.Intakes.FlowStates
  alias Alternera.Intakes.GoingLive
  alias Alternera.Intakes.Links
  alias Alternera.Intakes.LiveChanges
  alias Alternera.Intakes.Markdown
  alias Alternera.Intakes.Owners
  alias Alternera.Intakes.Particulars
  alias Alternera.Intakes.Plan
  alias Alternera.Intakes.ScenarioChanges
  alias Alternera.Intakes.StartPipeline
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.TestAgreements
  alias Alternera.Intakes.Versions
  alias Alternera.Landscape.People
  alias Alternera.Landscape.Systems
  alias Alternera.Pipelines.Releases
  alias Alternera.Pipelines.RequestDraft
  alias Alternera.Testing.PipelineTestNotifier
  alias Alternera.Testing.PipelineTests
  alias Alternera.Work.PipelineChanges
  alias Alternera.Work.Tasks
  alias AlterneraWeb.Components.Disclosure
  alias AlterneraWeb.Components.Picture
  alias AlterneraWeb.LandscapeRows
  alias AlterneraWeb.MigrationsLive.Components, as: MigrationsComponents
  alias AlterneraWeb.PipelinesLive.FlowComponents
  alias AlterneraWeb.PipelinesLive.FlowRequestDraft
  alias AlterneraWeb.RequestLive.Builder
  alias AlterneraWeb.RequestLive.ChangedMarks
  alias AlterneraWeb.RequestLive.Drafts, as: DraftsSection
  alias AlterneraWeb.RequestLive.EditDialog
  alias AlterneraWeb.RequestLive.EstimateCard
  alias AlterneraWeb.RequestLive.Features
  alias AlterneraWeb.RequestLive.NextStep
  alias AlterneraWeb.RequestLive.SpecMarks
  alias AlterneraWeb.RequestLive.StartPipeline, as: StartPipelineForm
  alias AlterneraWeb.RequestLive.TestWord
  alias AlterneraWeb.SystemsLive.Components, as: SystemsComponents
  alias AlterneraWeb.Workbench

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_required}

  @tabs ~w(request systems features technical conversation documents changes result pipelines brief check plan draft work migrations)
  @builder_tabs ~w(check plan draft work)
  # A request opens on Landscape (the tab `systems`), for everyone and in every state:
  # the picture of what it connects is the quickest way into it.
  @default_tab "systems"
  @builder_events ~w(check_mark check_ask plan_right no_tasks skip_step bring_back_step save_estimate open_estimate close_estimate record_yes
                     ask_yes waive_yes approve start_building handover open_build)
  @write_events ~w(inline_save save_answers pick_role add_system remove_system add_flow
                   remove_flow add_data remove_data submit reschedule withdraw_coming undo_version undo_step restore_version
                   open_scenario save_scenario drop_scenario set_estimate_wanted
                   open_edit_request save_edit_request)
  @build_events ~w(move delete_request take_draft put_draft_into_pipeline
                   discard_draft open_start_pipeline start_pipeline_how start_pipeline_change
                   start_pipeline)
  # The events that add a flow, a system or a data row from their modal, or
  # save one edited there (the form then carries `index`, the row's place,
  # or for a system its id): the modal closes once the row is saved, and
  # stays open, with what was typed, when it is not.
  @add_events ~w(add_flow add_system add_data)
  @add_kinds ~w(flow system data)

  @impl true
  def mount(_params, _session, socket) do
    user = socket.assigns.current_user
    tenant_id = user && user.current_tenant_id

    tenant_query =
      if socket.assigns[:tenant_from_url] && tenant_id, do: %{"tenant_id" => tenant_id}, else: %{}

    # What changes elsewhere shows here at once: drafts taken, saved or
    # discarded, pipelines saved, their tests written and run. The request's
    # own changes have its topic (`follow/2`).
    if connected?(socket) && tenant_id do
      for topic <- [
            RequestDraft.topic(tenant_id),
            "pipelines:#{tenant_id}",
            PipelineTestNotifier.topic(tenant_id),
            "pipeline_tests:#{tenant_id}",
            "pipelines:releases"
          ],
          do: Phoenix.PubSub.subscribe(Alternera.PubSub, topic)
    end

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
     |> assign(
       :can_build,
       SystemsComponents.can_build?(user, tenant_id, socket.assigns[:mount_memberships])
     )
     |> assign(:request, nil)
     |> assign(:registry, [])
     |> assign(:pipelines, [])
     |> assign(:deciders, %{})
     |> assign(:options, %{})
     |> assign(members: nil, editing: nil)
     |> assign(:links, [])
     |> assign(:pipeline_work, [])
     |> assign(:built, %{rows: [], tests: %{count: 0}, choices: [], by_id: %{}})
     |> assign(:migrations, MigrationsComponents.available?(tenant_id))
     |> assign(:scenario_view, nil)
     |> assign(:open_scenarios, MapSet.new())
     |> assign(:shown_features, MapSet.new())
     |> assign(scenario_modal: nil, scenario_form: nil, scenario_tests: [], scenario_error: nil)
     |> assign(:test_choices, nil)
     |> assign(:build_open, false)
     |> assign(:counts, %{messages: 0, documents: 0})
     |> assign(:asks, [])
     |> assign(:tasks, [])
     |> assign(:into_told, nil)
     |> assign(
       drafts: [],
       draft_changes: %{},
       draft_candidates: [],
       draft_start: :none,
       release_control: false
     )
     |> assign(:time, %{agent: 0, people: 0})
     |> assign(:estimate_from, [])
     |> assign(:asking, nil)
     |> assign(:waiving, false)
     |> assign(sending_back: nil, start_text: nil, can_send_back: false, going: nil)
     |> assign(:sources, %{})
     |> assign(:tab, @default_tab)
     |> assign(:task_open, false)
     |> assign(open_task: nil, page_uri: nil)
     |> assign(:asked, false)
     |> assign(:error, nil)
     |> assign(:submit_errors, %{})
     |> assign(:view, nil)
     |> assign(:flow_states, %{})
     |> assign(:spec_marks, %{spec: nil, changes: nil})
     |> assign(:versions, %{saved: [], coming: []})
     |> assign(:marks, %{})
     |> assign(:changes_filter, "all")
     |> assign(:changes_view, "side")
     |> assign(:rescheduling, nil)
     |> assign(:adding, nil)
     |> assign(:starting, nil)
     |> assign(edit_at: nil, edit_row: nil)
     |> assign(rev: 0, refresh_due: nil, changed_marks: %{}, changed_said: "")
     |> assign(:estimate_errors, %{})
     |> assign(:estimate_editing, false)
     |> assign(:can_confirm, false)
     |> assign(:word, TestWord.nobody())
     |> assign(:can_accept_estimate, false)
     |> assign(:picture_selected, nil)}
  end

  @impl true
  def handle_params(%{"id" => id} = params, uri, socket) do
    same_request? = match?(%{id: ^id}, socket.assigns.request)

    socket =
      if same_request?,
        do: socket,
        else: socket |> follow(id) |> assign(changed_marks: %{}, changed_said: "") |> load(id)

    tab = shown_tab(socket, params["tab"])

    # An open task keeps its width while the section stays the same: its
    # panel is still mounted, with the task open.
    task_open = socket.assigns.task_open and same_request? and socket.assigns.tab == tab

    socket =
      socket
      |> assign(tab: tab, task_open: task_open, open_task: params["task"], page_uri: uri)
      |> then(&if(tab == "conversation", do: &1, else: assign(&1, :start_text, nil)))
      |> assign_built()
      |> assign_features()
      |> assign_draft_changes()
      |> count_down()

    {:noreply, socket |> ask_for_draft(params["draft"]) |> scroll_to_place(params["at"])}
  end

  # Arrived from Draft the request: ask the assistant, once.
  defp ask_for_draft(socket, draft) do
    if draft == "1" and socket.assigns.request != nil and not socket.assigns.asked do
      socket
      |> assign(asked: true)
      |> push_event("alternera:ask-assistant-now", %{
        text: draft_prompt(socket.assigns.request),
        fresh: true
      })
    else
      socket
    end
  end

  # `at` names a place on the tab to bring into view (a line of Before
  # you approve), once this render has drawn it.
  defp scroll_to_place(socket, at) when is_binary(at) and at != "",
    do: push_event(socket, "request:scroll_to", %{id: at})

  defp scroll_to_place(socket, _none), do: socket

  defp default_tab(_socket), do: @default_tab

  # ---- What changes elsewhere ---------------------------------------------

  # Several changes in a row (an assistant's turn) are read once.
  @refresh_after_ms 250

  @doc """
  After an assistant turn that wrote (`AssistantHook`). Each write has been
  followed as it was made, so the page only reads itself again, in place: a
  text being written and an open dialog stay.
  """
  def assistant_refresh(%{assigns: %{request: %{}}} = socket), do: refresh_soon(socket)
  def assistant_refresh(socket), do: socket

  # The topic of the request on the page, in place of the one before.
  defp follow(socket, id) do
    if connected?(socket) do
      with %{id: before} <- socket.assigns.request, do: LiveChanges.unsubscribe(before)

      with {:error, error} <- LiveChanges.subscribe(id),
           do: Logger.error("Requests: the changes of #{id} are not followed: #{inspect(error)}")
    end

    socket
  end

  defp refresh_soon(%{assigns: %{refresh_due: nil}} = socket),
    do: assign(socket, :refresh_due, Process.send_after(self(), :refresh, @refresh_after_ms))

  defp refresh_soon(socket), do: socket

  # The page as it is now, with what the reader has open kept: the tab, a
  # dialog and what is typed in it, an open task. Unlike `load/2`, a failed
  # read leaves the page as it was.
  defp refresh(%{assigns: %{request: %{id: id}, tenant_id: tenant_id}} = socket) do
    case Submissions.get(tenant_id, socket.assigns.current_user, id) do
      {:ok, %{} = request} ->
        choices = socket.assigns.test_choices
        socket = socket |> show(request) |> update(:rev, &(&1 + 1)) |> leave_empty()

        if socket.assigns.scenario_modal,
          do: assign(socket, :test_choices, choices),
          else: socket

      {:ok, nil} ->
        not_found(socket, "That request is not there any more.")

      {:error, error} ->
        Logger.error("Requests: #{id} changed and could not be read again: #{inspect(error)}")
        socket
    end
  end

  # nil: a draft that follows something else, which nobody is named for.
  defp mark_changed(socket, _parts, nil), do: socket

  defp mark_changed(socket, parts, meta) do
    %{changed_marks: marks, request: request, current_user: user} = socket.assigns
    fields = fields(request)
    {marks, new} = ChangedMarks.put(marks, parts, meta, user, fields)

    if new == [] do
      socket
    else
      socket
      |> assign(changed_marks: marks, changed_said: ChangedMarks.sentence(marks, new, fields))
      |> count_down()
    end
  end

  # Each mark on screen goes after a while; the others wait for their section.
  defp count_down(socket) do
    {marks, begun} = ChangedMarks.shown(socket.assigns.changed_marks, socket.assigns.tab)

    for {part, ref} <- begun,
        do: Process.send_after(self(), {:changed_mark_over, part, ref}, ChangedMarks.shown_ms())

    assign(socket, :changed_marks, marks)
  end

  defp about_pipeline?(%{assigns: assigns}, id) do
    id = to_string(id)

    Enum.any?(assigns.links, &(&1.link.kind == :pipeline and to_string(&1.link.target_id) == id)) or
      Enum.any?(assigns.drafts, &(to_string(&1.draft.pipeline_id) == id)) or
      id in Drafts.named(assigns.request)
  end

  defp builder_here?(%{
         assigns: %{request: %{} = request, current_user: user, can_build: can_build}
       }),
       do: Builder.builder?(request, user, can_build)

  defp builder_here?(_socket), do: false

  # The tab asked for, if this user may see it; else Landscape. An
  # address from before Files was named Documents (`?tab=files`) opens
  # Documents, and `?tab=tasks`, the section's name, opens Tasks (`work`).
  defp shown_tab(socket, "files"), do: shown_tab(socket, "documents")
  defp shown_tab(socket, "tasks"), do: shown_tab(socket, "work")

  defp shown_tab(socket, asked) do
    tab =
      if asked in @tabs and (asked != "migrations" or socket.assigns.migrations),
        do: asked,
        else: default_tab(socket)

    if tab in @builder_tabs and not builder_here?(socket) and not shown_anyway?(socket, tab),
      do: @default_tab,
      else: tab
  end

  # Tasks and Draft are a builder's tabs, but a request's tasks and drafts
  # are seen by everyone once it has any, a request not submitted yet
  # included, and who may take a draft sees Draft from the start.
  defp shown_anyway?(%{assigns: %{tasks: [_ | _]}}, "work"), do: true

  defp shown_anyway?(%{assigns: assigns}, "draft"),
    do: DraftsSection.shown?(assigns.drafts, assigns.can_build)

  defp shown_anyway?(_socket, _tab), do: false

  # Someone who is not the builder sees Tasks only while there are tasks,
  # and Draft while there are drafts (or they may take one): when the last
  # one goes, they go back to Landscape.
  defp leave_empty(%{assigns: %{tab: tab}} = socket) when tab in ~w(work draft) do
    if builder_here?(socket) or shown_anyway?(socket, tab) do
      socket
    else
      push_patch(socket,
        to:
          SystemsComponents.href(
            socket.assigns.tenant_query,
            "/requests/#{socket.assigns.request.id}",
            %{"tab" => @default_tab}
          )
      )
    end
  end

  defp leave_empty(socket), do: socket

  @doc "The page's place for the assistant: a conversation started here works on this request."
  def assistant_page_context(%{request: %{id: id}}) when is_binary(id), do: [intake_id: id]
  def assistant_page_context(_assigns), do: []

  defp draft_prompt(request) do
    "Draft this request (intake #{request.id}) from the text it was started from: " <>
      "write its title, one-sentence description and answers, name its systems from the " <>
      "registry with the role each plays, and list its flows and the data that moves, with " <>
      "update_request. Leave out what the text does not say: those stay unanswered for me."
  end

  @impl true
  def handle_info({:conversation_changed, _subject}, socket), do: {:noreply, reload(socket)}

  def handle_info({:tasks_changed, _scope}, socket),
    do: {:noreply, socket |> reload() |> leave_empty()}

  # Something of this request changed (`Intakes.LiveChanges`): on another
  # page, through the assistant or an MCP client, or in a worker. What this
  # page wrote itself it has read again already.
  def handle_info({:request_changed, id, change}, %{assigns: %{request: %{id: id}}} = socket) do
    if change.meta.origin == self(),
      do: {:noreply, socket},
      else: {:noreply, socket |> mark_changed(change.parts, change.meta) |> refresh_soon()}
  end

  # A draft of this request was taken, saved or discarded, here or on
  # another page; the topic carries the whole tenant's.
  def handle_info(
        {tag, _tenant_id, _draft_id, %{intake_id: id} = about},
        %{assigns: %{request: %{id: id}}} = socket
      )
      when tag in [:request_draft_changed, :request_draft_deleted],
      do:
        {:noreply,
         socket
         |> load_drafts(socket.assigns.request)
         |> leave_empty()
         |> mark_changed([:drafts], about[:by])
         |> refresh_soon()}

  # A pipeline of the tenant was saved or deleted, or a test of one written:
  # this request shows it when it links to, names or holds a draft of it.
  def handle_info(
        {:pipeline_changed, _tenant_id, id, _meta},
        %{assigns: %{request: %{}}} = socket
      ),
      do: {:noreply, if(about_pipeline?(socket, id), do: refresh_soon(socket), else: socket)}

  def handle_info(
        {:pipelines_deleted, _tenant_id, ids, _meta},
        %{assigns: %{request: %{}}} = socket
      ),
      do:
        {:noreply,
         if(Enum.any?(ids, &about_pipeline?(socket, &1)), do: refresh_soon(socket), else: socket)}

  # A test of another request's draft is not this one's.
  def handle_info(
        {:pipeline_test_changed, _tenant_id, _id, about},
        %{assigns: %{request: %{}, drafts: drafts}} = socket
      ) do
    ours? =
      if about.request_draft_id,
        do: Enum.any?(drafts, &(&1.draft.id == about.request_draft_id)),
        else: about_pipeline?(socket, about.pipeline_id)

    if ours?,
      do: {:noreply, socket |> mark_changed([:tests], about.meta) |> refresh_soon()},
      else: {:noreply, socket}
  end

  # The pipeline's tests ran after a draft went into it (or anywhere else):
  # a scenario may be proven now. Only that is read again: a run may be of any
  # pipeline of the tenant, and a dialog may be open.
  # A release was activated or rolled back, or release control changed: what
  # is live may be another.
  def handle_info(
        {tag, tenant_id, _node},
        %{assigns: %{request: %{tenant_id: tenant_id}}} = socket
      )
      when tag in [:pipelines_released, :release_settings_changed],
      do: {:noreply, refresh_soon(socket)}

  # The same of a named environment, where the requester may try it.
  def handle_info(
        {:pipelines_released, tenant_id},
        %{assigns: %{request: %{tenant_id: tenant_id}}} = socket
      ),
      do: {:noreply, refresh_soon(socket)}

  # The Conversation's editor was left without sending the request back: to
  # the section it was opened from.
  def handle_info(:send_back_left, socket) do
    case socket.assigns.start_text do
      %{from: from} when from != "conversation" ->
        {:noreply, push_patch(socket, to: tab_path(socket, from))}

      _opened_there ->
        {:noreply, assign(socket, :start_text, nil)}
    end
  end

  def handle_info({:pipeline_test_run, _run_id, _counts}, %{assigns: %{request: %{}}} = socket),
    do: {:noreply, refresh_proof(socket)}

  def handle_info(:refresh, %{assigns: %{request: %{}}} = socket),
    do: {:noreply, socket |> assign(:refresh_due, nil) |> refresh()}

  def handle_info({:changed_mark_over, part, ref}, socket),
    do: {:noreply, update(socket, :changed_marks, &ChangedMarks.over(&1, part, ref))}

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

  # A line of Before you approve: its tab, with the place on it that
  # settles it, which `handle_params/3` brings into view once drawn.
  def handle_event("go_to_check", %{"to" => to} = params, socket) do
    tab = if params["tab"] in @tabs, do: params["tab"], else: socket.assigns.tab

    {:noreply,
     push_patch(socket,
       to:
         SystemsComponents.href(
           socket.assigns.tenant_query,
           "/requests/#{socket.assigns.request.id}",
           %{"tab" => tab, "at" => to}
         )
     )}
  end

  def handle_event("changes_filter", %{"filter" => filter}, socket)
      when filter in ~w(all built yes) do
    {:noreply, assign(socket, :changes_filter, filter)}
  end

  # Inline or side by side; the browser keeps the choice (the ChangesView
  # hook sends it again when the tab is drawn).
  def handle_event("changes_view", %{"view" => view}, socket) when view in ~w(inline side),
    do: {:noreply, assign(socket, :changes_view, view)}

  def handle_event("open_reschedule", %{"id" => id}, socket),
    do: {:noreply, assign(socket, :rescheduling, id)}

  def handle_event("close_reschedule", _params, socket),
    do: {:noreply, assign(socket, :rescheduling, nil)}

  def handle_event("inline_save", %{"field" => field, "value" => value}, socket)
      when field in ["analysis", "decisions"] do
    if builder_here?(socket),
      do: plan(socket, %{String.to_existing_atom(field) => blank(value)}, field),
      else: {:noreply, refused(socket, "field", field)}
  end

  # The message is kept on the request as it is written, where the
  # assistant's draft (plan_request's handover) lands too.
  def handle_event("handover_draft", %{"message" => text}, socket) do
    %{request: request, current_user: user} = socket.assigns
    text = if String.trim(text) == "", do: nil, else: text

    if text == request.handover_draft do
      {:noreply, socket}
    else
      case Submissions.plan(request, user, %{handover_draft: text}) do
        {:ok, request} ->
          {:noreply,
           assign(socket, :request, %{
             socket.assigns.request
             | handover_draft: request.handover_draft
           })}

        {:error, error} ->
          Logger.error(
            "Requests: failed to keep the hand-over draft of #{request.id}: #{inspect(error)}"
          )

          {:noreply,
           assign(socket, :error, "The message was not kept: " <> ErrorMessage.human(error))}
      end
    end
  end

  def handle_event("edit_request_typed", %{"request" => params}, socket) do
    {:noreply, update(socket, :editing, &(&1 && EditDialog.typed(&1, params)))}
  end

  def handle_event("close_edit_request", _params, socket),
    do: {:noreply, assign(socket, :editing, nil)}

  def handle_event("open_ask", %{"section" => key}, socket),
    do: {:noreply, assign(socket, :asking, key)}

  def handle_event("close_ask", _params, socket), do: {:noreply, assign(socket, :asking, nil)}

  # A scenario of Features opens in place, and a feature the request
  # leaves alone lists its scenarios, for everyone who reads the request.
  def handle_event("toggle_scenario_change", %{"key" => key}, socket),
    do: {:noreply, update(socket, :open_scenarios, &toggle(&1, key))}

  def handle_event("toggle_unchanged", %{"feature" => name}, socket),
    do: {:noreply, update(socket, :shown_features, &toggle(&1, name))}

  # The scenario dialog's values as they are typed and its tests as they
  # are picked, so the chips follow each pick.
  def handle_event("scenario_form_change", %{"f" => params}, socket) do
    {:noreply,
     assign(socket,
       scenario_form: to_form(params, as: :f),
       scenario_tests: Features.picked(params)
     )}
  end

  def handle_event("close_scenario", _params, socket), do: {:noreply, close_scenario(socket)}

  def handle_event("close_build", _params, socket),
    do: {:noreply, assign(socket, build_open: false, error: nil)}

  def handle_event("open_waive", _params, socket), do: {:noreply, assign(socket, :waiving, true)}

  def handle_event("open_add", %{"kind" => kind}, socket) when kind in @add_kinds,
    do: {:noreply, assign(socket, adding: kind, edit_at: nil, edit_row: nil, error: nil)}

  # The same modal, with the row at `at` in it (a flow's or data row's
  # index, a system's id), to edit it. The row is kept as it was opened: the
  # rows may change under the open modal.
  def handle_event("open_edit", %{"kind" => kind, "at" => at}, socket) when kind in @add_kinds do
    rows = %{"flow" => :flows, "data" => :data_rows}
    row = rows[kind] && edited_row(Map.fetch!(socket.assigns.view, rows[kind]), at)
    {:noreply, assign(socket, adding: kind, edit_at: at, edit_row: row, error: nil)}
  end

  # A click on a box or flow of the request's picture selects it, as on
  # the Systems map; a second click on it, its close button or Escape lets
  # go.
  def handle_event("select_on_picture", %{"id" => id} = params, socket) do
    case Picture.select_intent(params) do
      :toggle ->
        {:noreply,
         update(socket, :picture_selected, fn selected -> if selected == id, do: nil, else: id end)}

      :clear ->
        {:noreply, assign(socket, :picture_selected, nil)}

      :ignore ->
        {:noreply, socket}
    end
  end

  def handle_event("clear_picture_selection", _params, socket),
    do: {:noreply, assign(socket, :picture_selected, nil)}

  def handle_event("close_add", _params, socket),
    do: {:noreply, assign(socket, adding: nil, edit_at: nil, edit_row: nil, error: nil)}

  # The requester's word that what was built works as asked (`:confirm`:
  # the requester or a tenant admin, once built).
  def handle_event("confirm", _params, socket) do
    %{request: request, current_user: user} = socket.assigns

    case Submissions.confirm(request, user) do
      {:ok, _confirmed} ->
        {:noreply, socket |> assign(:error, nil) |> reload() |> saved()}

      {:error, error} ->
        Logger.error("Requests: failed to confirm #{request.id}: #{inspect(error)}")
        {:noreply, put_flash(socket, :error, "Not confirmed: " <> ErrorMessage.human(error))}
    end
  end

  # It doesn't work: a box in the Next step card, with what is typed kept here
  # so a render leaves it. From the top bar the card has scrolled away.
  def handle_event("open_send_back", params, socket) do
    socket =
      if socket.assigns.can_send_back,
        do: assign(socket, :sending_back, %{text: "", error: nil}),
        else: socket

    {:noreply,
     if(params["from"] == "bar",
       do: push_event(socket, "request:scroll_to", %{id: "request-next-step"}),
       else: socket
     )}
  end

  # The top bar's way back to the card.
  def handle_event("show_next_step", _params, socket),
    do: {:noreply, push_event(socket, "request:scroll_to", %{id: "request-next-step"})}

  def handle_event("send_back_typed", %{"text" => text}, socket),
    do: {:noreply, assign(socket, :sending_back, %{text: text, error: nil})}

  def handle_event("close_send_back", _params, socket),
    do: {:noreply, assign(socket, :sending_back, nil)}

  # The same text in the Conversation's editor, for a table or a list.
  def handle_event("send_back", %{"text" => text, "to" => "conversation"}, socket) do
    start = %{ref: make_ref(), text: text, from: socket.assigns.tab}

    {:noreply,
     socket
     |> assign(sending_back: nil, start_text: start)
     |> push_patch(to: tab_path(socket, "conversation"))}
  end

  def handle_event("send_back", %{"text" => text}, socket) do
    %{request: request, current_user: user} = socket.assigns

    if String.trim(text) == "" do
      {:noreply,
       assign(socket, :sending_back, %{text: text, error: Threads.empty_send_back_text()})}
    else
      case Threads.send_back(request, user, text) do
        {:ok, _moved, _message} ->
          {:noreply, socket |> assign(error: nil, sending_back: nil) |> reload() |> saved()}

        {:error, error} ->
          Logger.error("Requests: failed to send back #{request.id}: #{inspect(error)}")

          {:noreply,
           assign(socket, :sending_back, %{
             text: text,
             error: "Not sent: " <> ErrorMessage.human(error)
           })}
      end
    end
  end

  # The message a request was sent back with, in its conversation.
  def handle_event("open_sent_back", _params, socket) do
    %{request: request, current_user: user, tenant_id: tenant_id} = socket.assigns

    at =
      case Threads.messages(tenant_id, user, {:intake, request.id}) do
        {:ok, messages} ->
          messages |> Enum.filter(&(&1.kind == :not_working)) |> List.last()

        {:error, error} ->
          Logger.error(
            "Requests: failed to read the messages of #{request.id}: #{inspect(error)}"
          )

          nil
      end

    {:noreply,
     push_patch(socket, to: tab_path(socket, "conversation", if(at, do: "message-#{at.id}")))}
  end

  # A person's word that a scenario's tests are right (`TestAgreements`): of
  # the scenario as this page shows it.
  def handle_event("agree_test", %{"key" => key} = params, socket) do
    socket.assigns.scenario_view
    |> TestWord.waiting()
    |> Enum.filter(&(&1.id == key))
    |> then(&agree(socket, &1, in_place: params["in-place"] == "true"))
  end

  # Of all at once, for the one who asked for the request and builds it. One
  # changed since it was agreed on is looked at by itself.
  def handle_event("agree_all_tests", _params, %{assigns: %{word: %{own?: true}}} = socket) do
    socket.assigns.scenario_view
    |> TestWord.waiting()
    |> Enum.reject(&(&1.standing == :changed))
    |> then(&agree(socket, &1))
  end

  # Features, with every scenario that waits for a word opened.
  def handle_event("show_waiting_tests", _params, socket) do
    keys = socket.assigns.scenario_view |> TestWord.waiting() |> MapSet.new(& &1.id)

    handle_event(
      "tab",
      %{"tab" => "features"},
      update(socket, :open_scenarios, &MapSet.union(&1, keys))
    )
  end

  # Features, with one scenario opened and brought into view.
  def handle_event("show_scenario", %{"key" => key}, socket) do
    params = %{"tab" => "features", "at" => "request-scenario-#{key}"}
    path = "/requests/#{socket.assigns.request.id}"

    {:noreply,
     socket
     |> update(:open_scenarios, &MapSet.put(&1, key))
     |> push_patch(to: SystemsComponents.href(socket.assigns.tenant_query, path, params))}
  end

  # The requester's word on an estimate they asked for (`:accept_estimate`:
  # the requester or a tenant admin, while there is one to accept).
  def handle_event("accept_estimate", _params, socket) do
    %{request: request, current_user: user} = socket.assigns

    case Submissions.accept_estimate(request, user) do
      {:ok, _accepted} ->
        {:noreply, socket |> assign(:error, nil) |> reload() |> saved()}

      {:error, error} ->
        Logger.error(
          "Requests: failed to accept the estimate of #{request.id}: #{inspect(error)}"
        )

        {:noreply, put_flash(socket, :error, "Not accepted: " <> ErrorMessage.human(error))}
    end
  end

  def handle_event("close_start_pipeline", _params, socket),
    do: {:noreply, assign(socket, starting: nil, error: nil)}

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
       put_flash(
         socket,
         :error,
         "Only the request's builder, a tenant admin or a developer can do that."
       )}
    end
  end

  def handle_event(event, params, socket) when event in @write_events do
    %{request: request, current_user: user, can_build: can_build} = socket.assigns

    if write_allowed?(event, request, user, can_build) do
      if event in @add_events,
        do: event |> add_event(params, clear_flash(socket, :error)) |> close_added(),
        else: write_event(event, params, socket)
    else
      Logger.error("Requests: #{event} on #{request.id} refused for user #{user.id}")
      {:noreply, put_flash(socket, :error, "This request cannot be changed by you now.")}
    end
  end

  def handle_event(event, params, socket) when event in @build_events do
    if socket.assigns.can_build do
      build_event(event, params, socket)
    else
      Logger.error(
        "Requests: #{event} refused for user #{socket.assigns.current_user.id}: neither a tenant admin nor a developer"
      )

      {:noreply, put_flash(socket, :error, "Only a tenant admin or a developer can do that.")}
    end
  end

  # An edited row is found again where it is now. One that someone else
  # changed or removed while the modal was open is not written over: the
  # modal stays, with what was typed, and says so.
  defp add_event(event, params, %{assigns: %{edit_row: %{} = row}} = socket) do
    rows =
      if event == "add_flow", do: socket.assigns.view.flows, else: socket.assigns.view.data_rows

    case Enum.find_index(rows, &(&1 == row)) do
      nil ->
        Logger.warning(
          "Requests: #{event} of a row of #{socket.assigns.request.id} changed meanwhile"
        )

        {:noreply,
         assign(
           socket,
           :error,
           "Someone else changed or removed this row while you had it open. Nothing was saved: close this and open the row again."
         )}

      index ->
        write_event(event, Map.put(params, "index", to_string(index)), socket)
    end
  end

  defp add_event(event, params, socket), do: write_event(event, params, socket)

  # An add closes its modal once it is saved; a refusal (`:error`) or a
  # failed save (an error flash) keeps it open with what was typed.
  defp close_added({:noreply, socket}) do
    if socket.assigns.error || Phoenix.Flash.get(socket.assigns.flash, :error),
      do: {:noreply, socket},
      else: {:noreply, assign(socket, adding: nil, edit_at: nil, edit_row: nil)}
  end

  defp write_allowed?("submit", request, user, can_build),
    do: Flow.submittable?(request.status) and (can_build or requester?(request, user))

  defp write_allowed?(_event, request, user, can_build), do: can_edit?(request, user, can_build)

  # ---- Writes -------------------------------------------------------------

  # Edit, in the title bar: the request's particulars in one dialog, saved
  # as one change (`Intakes.Particulars`).
  defp write_event("open_edit_request", _params, socket) do
    %{request: request, members: members, current_user: user, can_build: can_build} =
      socket.assigns

    {:noreply, assign(socket, :editing, EditDialog.open(request, members, can_build && user))}
  end

  defp write_event("save_edit_request", _params, %{assigns: %{editing: nil}} = socket),
    do: {:noreply, socket}

  defp write_event("save_edit_request", %{"request" => params}, socket) do
    %{request: request, current_user: user, editing: editing, can_build: can_build} =
      socket.assigns

    editing = EditDialog.typed(editing, params)

    with {:ok, wanted} <- EditDialog.wanted(editing, can_build),
         {:ok, _saved} <- Particulars.save(request, user, editing.opened, wanted) do
      {:noreply, socket |> assign(editing: nil, error: nil) |> reload() |> saved()}
    else
      {:error, {:changed, now}} ->
        Logger.warning("Requests: #{request.id} changed while its Edit was open")
        {:noreply, socket |> reload() |> assign(:editing, EditDialog.changed(editing, now))}

      {:error, {:field, _key, _message} = refused} ->
        Logger.warning("Requests: Edit of #{request.id} not saved: #{inspect(refused)}")
        {:noreply, assign(socket, :editing, EditDialog.refused(editing, refused))}

      {:error, error} ->
        Logger.error("Requests: failed to save Edit of #{request.id}: #{inspect(error)}")

        {:noreply,
         assign(socket, :editing, EditDialog.failed(editing, ErrorMessage.human(error)))}
    end
  end

  defp write_event("inline_save", %{"field" => "answer:" <> key, "value" => value}, socket) do
    answers = Map.put(socket.assigns.view.answers, key, blank(value))
    save(socket, %{answers: answers}, key)
  end

  # Whether the requester asks for an estimate before the build.
  defp write_event("set_estimate_wanted", %{"wanted" => wanted}, socket),
    do: save(socket, %{estimate_wanted: wanted == "true"}, "estimate_wanted")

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

  defp write_event("add_system", %{"index" => id, "system" => %{"role" => role}}, socket),
    do: write_event("pick_role", %{"field" => id, "value" => role}, socket)

  # The system is named in the dialog's picker, one of those the request
  # does not have yet (`Components.picked_system/2`).
  defp write_event("add_system", %{"system" => %{"role" => role} = system}, socket) do
    %{view: %{systems: systems}, registry: registry} = socket.assigns

    case picked_system(free_systems(systems, registry), system["name"]) do
      {:ok, id} -> save(socket, %{systems: systems ++ [%{"id" => id, "role" => role}]}, "systems")
      {:error, message} -> {:noreply, assign(socket, :error, message)}
    end
  end

  # No part came with it (the dialog always sends one; a hand-made event
  # may not): the dialog stays open and says so.
  defp write_event("add_system", _params, socket),
    do: {:noreply, assign(socket, :error, "Pick the part it plays.")}

  defp write_event("remove_system", %{"id" => id}, socket),
    do:
      save(
        socket,
        %{systems: Enum.reject(socket.assigns.view.systems, &(&1["id"] == id))},
        "systems"
      )

  defp write_event("add_flow", %{"flow" => flow} = params, socket) do
    case LandscapeRows.added_flow(flow, socket.assigns.pipelines) do
      {:ok, %{"name" => _} = flow} ->
        save(
          socket,
          %{flows: LandscapeRows.put_row(socket.assigns.view.flows, flow, params)},
          "flows"
        )

      {:ok, _nameless} ->
        {:noreply, assign(socket, :error, "Give the flow a name.")}

      {:error, message} ->
        {:noreply, assign(socket, :error, message)}
    end
  end

  defp write_event("remove_flow", %{"index" => index}, socket),
    do:
      save(
        socket,
        %{flows: List.delete_at(socket.assigns.view.flows, String.to_integer(index))},
        "flows"
      )

  defp write_event("add_data", %{"data" => row} = params, socket) do
    if String.trim(row["what"] || "") == "",
      do: {:noreply, assign(socket, :error, "Say what the data is.")},
      else:
        save(
          socket,
          %{data_rows: LandscapeRows.put_row(socket.assigns.view.data_rows, row, params)},
          "data_rows"
        )
  end

  defp write_event("remove_data", %{"index" => index}, socket),
    do:
      save(
        socket,
        %{data_rows: List.delete_at(socket.assigns.view.data_rows, String.to_integer(index))},
        "data_rows"
      )

  defp write_event("submit", _params, socket), do: submit(socket, nil)

  # ---- The scenarios the request changes (Features) -----------------------

  defp write_event("open_scenario", params, socket) do
    %{request: request, scenario_view: view} = socket.assigns

    case Features.open(view, request, params) do
      {:ok, modal, values} ->
        {:noreply,
         socket
         |> assign(
           scenario_modal: modal,
           scenario_form: to_form(values, as: :f),
           scenario_tests: Features.picked(values),
           scenario_error: nil
         )
         |> assign_test_choices()}

      :error ->
        Logger.warning(
          "Requests: the scenario dialog of #{request.id} was asked for #{inspect(params)}, which is not there"
        )

        {:noreply,
         socket |> reload() |> put_flash(:error, "That scenario is not there any more.")}
    end
  end

  defp write_event("save_scenario", %{"f" => params}, socket) do
    %{request: request, current_user: user, scenario_view: view, scenario_modal: modal} =
      socket.assigns

    case modal && Features.save(request, user, view, modal, params, builder_here?(socket)) do
      {:ok, _request} ->
        {:noreply, socket |> close_scenario() |> assign(:error, nil) |> reload() |> saved()}

      {:error, error} ->
        Logger.warning(
          "Requests: a scenario change of #{request.id} was not saved: #{inspect(error)}"
        )

        {:noreply,
         assign(socket,
           scenario_form: to_form(params, as: :f),
           scenario_tests: Features.picked(params),
           scenario_error: ScenarioChanges.error_message(error)
         )}

      nil ->
        {:noreply, socket}
    end
  end

  defp write_event("drop_scenario", %{"key" => key}, socket) do
    %{request: request, current_user: user} = socket.assigns

    case ScenarioChanges.drop(request, user, key) do
      {:ok, _request} ->
        {:noreply, socket |> assign(:error, nil) |> reload() |> saved()}

      {:error, error} ->
        Logger.warning(
          "Requests: the scenario change #{key} of #{request.id} was not dropped: #{inspect(error)}"
        )

        {:noreply,
         socket
         |> reload()
         |> put_flash(:error, "Not changed: " <> ScenarioChanges.error_message(error))}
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

  defp write_event("undo_version", %{"number" => number}, socket) do
    %{request: request, current_user: user} = socket.assigns

    undone(socket, number, Versions.undo(request, user, String.to_integer(number)))
  end

  defp write_event("undo_step", %{"number" => number, "step" => step}, socket) do
    %{request: request, current_user: user} = socket.assigns

    undone(
      socket,
      number,
      Versions.undo_step(request, user, String.to_integer(number), String.to_integer(step))
    )
  end

  defp write_event("restore_version", %{"number" => number}, socket) do
    %{request: request, current_user: user} = socket.assigns

    case Versions.restore(request, user, String.to_integer(number)) do
      {:ok, _result} ->
        {:noreply, socket |> assign(error: nil) |> reload() |> saved()}

      {:error, error} ->
        Logger.error(
          "Requests: failed to restore version #{number} of #{request.id}: #{inspect(error)}"
        )

        {:noreply, assign(socket, :error, "Not restored: " <> ErrorMessage.human(error))}
    end
  end

  defp undone(socket, number, result) do
    request = socket.assigns.request

    case result do
      {:ok, _result} ->
        {:noreply, socket |> assign(error: nil) |> reload() |> saved()}

      {:error, {:changed_since, keys}} ->
        Logger.warning(
          "Requests: version #{number} of #{request.id} not undone: #{inspect(keys)} changed since"
        )

        labels = Enum.map_join(keys, ", ", &Versions.label(&1, fields(request)))

        {:noreply,
         assign(
           socket,
           :error,
           "Not undone: #{labels} changed again after it. Undo the later change first."
         )}

      {:error, error} ->
        Logger.error(
          "Requests: failed to undo version #{number} of #{request.id}: #{inspect(error)}"
        )

        {:noreply, assign(socket, :error, "Not undone: " <> ErrorMessage.human(error))}
    end
  end

  # ---- The builder's work --------------------------------------------------

  defp builder_event("check_mark", %{"section" => key}, socket) when is_binary(key) do
    checks =
      Map.put(
        socket.assigns.request.section_checks || %{},
        key,
        stamp(socket, %{"state" => "checked"})
      )

    plan(socket, %{section_checks: checks}, "the check of #{key}")
  end

  # The review holds for the text the reader had in front of them.
  defp builder_event("plan_right", params, socket) do
    request = socket.assigns.request

    case Plan.reviewed_attrs(request, tasks_now(socket), params["seen"], stamp(socket, %{})) do
      {:ok, attrs} ->
        plan(socket, attrs, "the review of the plan")

      :changed ->
        Logger.warning("Requests: the plan of #{request.id} changed before its review")

        {:noreply,
         socket |> reload() |> put_flash(:error, "The plan was changed meanwhile. Read it again.")}
    end
  end

  defp builder_event("no_tasks", _params, socket),
    do:
      plan(
        socket,
        Plan.no_tasks_attrs(socket.assigns.request, stamp(socket, %{})),
        "that no tasks are needed"
      )

  # One step, or on Start the pipeline every step before it.
  defp builder_event("skip_step", %{"step" => id} = params, socket) do
    request = socket.assigns.request

    steps =
      if params["how"] == "to",
        do: Plan.open_steps(request, tasks_now(socket)),
        else: [id]

    plan(socket, Plan.skip_attrs(request, steps, stamp(socket, %{})), "the skipped steps")
  end

  defp builder_event("bring_back_step", %{"step" => id}, socket),
    do:
      plan(
        socket,
        Plan.bring_back_attrs(socket.assigns.request, id, stamp(socket, %{})),
        "the step taken back"
      )

  # A question on a section goes into the request's conversation, where the
  # requester answers it; the section stays Asked until it is checked.
  defp builder_event("check_ask", %{"section" => key, "question" => question}, socket) do
    %{request: request, tenant_id: tenant_id, current_user: user} = socket.assigns

    with text when text != "" <- String.trim(question),
         {:ok, _message} <-
           Threads.add_message(tenant_id, user, {:intake, request.id}, %{
             kind: :question,
             body: text
           }) do
      checks =
        Map.put(
          request.section_checks || %{},
          key,
          stamp(socket, %{"state" => "asked", "question" => text})
        )

      socket |> assign(:asking, nil) |> plan(%{section_checks: checks}, "the check of #{key}")
    else
      "" ->
        {:noreply, assign(socket, :error, "Write the question first.")}

      {:error, error} ->
        Logger.error("Requests: failed to ask on #{request.id}: #{inspect(error)}")
        {:noreply, put_flash(socket, :error, "Not asked: " <> ErrorMessage.human(error))}
    end
  end

  # The estimate as it was typed, its three lengths in one form
  # (`EstimateCard`): agent time and people's time are kept as minutes of
  # working time with the text beside them, how long until production as
  # the text. A field left empty has no value. Text that is no length is
  # refused under its field and nothing is saved; an estimate that says
  # nothing is refused too. The write is kept in the request's history
  # by the action (`Changes.RecordEvent`).
  defp builder_event("save_estimate", %{"estimate" => given}, socket) when is_map(given) do
    estimate = socket.assigns.request.estimate || %{}

    {estimate, errors} =
      Enum.reduce(Estimate.fields(), {estimate, %{}}, fn field, {acc, errors} ->
        text = given |> Map.get(field, "") |> to_string() |> String.trim()

        case {text, Builder.parse_estimate(text)} do
          {"", _} ->
            {Map.drop(acc, [field, "#{field}_text"]), errors}

          {_, {:ok, _minutes}} when field == "until" ->
            {Map.put(acc, "until", text), errors}

          {_, {:ok, minutes}} ->
            {acc |> Map.put(field, minutes) |> Map.put("#{field}_text", text), errors}

          {_, :error} ->
            # The refused text stays in the field, to be corrected.
            {acc,
             Map.put(errors, field, {"Write a length, like 4 hours, 1 week or 2 months", text})}
        end
      end)

    cond do
      errors != %{} ->
        {:noreply, assign(socket, :estimate_errors, errors)}

      not Estimate.given?(estimate) ->
        {:noreply,
         assign(socket, :estimate_errors, %{"_all" => {"Write at least one of the three.", ""}})}

      true ->
        socket
        |> assign(estimate_errors: %{}, estimate_editing: false)
        |> plan(%{estimate: estimate}, "the estimate")
    end
  end

  defp builder_event("open_estimate", _params, socket),
    do: {:noreply, assign(socket, estimate_editing: true, estimate_errors: %{})}

  defp builder_event("close_estimate", _params, socket),
    do: {:noreply, assign(socket, estimate_editing: false, estimate_errors: %{})}

  # The builder records a yes given elsewhere (on the phone, in a meeting).
  defp builder_event("record_yes", %{"system" => system_id} = params, socket) do
    %{request: request, current_user: user} = socket.assigns

    case Owners.with_yeses(request, user, %{system_id => blank(params["note"])}) do
      {:ok, yeses} ->
        plan(socket, %{yeses: yeses}, "the yes for #{system_id}")

      {:error, error} ->
        Logger.error(
          "Requests: failed to record the yes for #{system_id} of #{request.id}: #{inspect(error)}"
        )

        {:noreply, put_flash(socket, :error, "Not saved: " <> ErrorMessage.human(error))}
    end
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
    %{request: request, current_user: user} = socket.assigns

    if String.trim(reason) == "" do
      {:noreply, assign(socket, :error, "Say why it goes on without the yes.")}
    else
      # Logged by `Requests.approve_without_yes/3`.
      case Requests.approve_without_yes(request, user, reason) do
        {:ok, _} ->
          {:noreply, socket |> assign(waiving: false, error: nil) |> reload() |> saved()}

        {:error, error} ->
          {:noreply,
           socket |> reload() |> assign(:error, "Not approved: " <> ErrorMessage.human(error))}
      end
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

  # Mark version N as built: the dialog with what a build writes and the message.
  defp builder_event("open_build", _params, socket),
    do: {:noreply, assign(socket, build_open: true, error: nil)}

  defp builder_event("approve", _params, socket), do: move(socket, :approved, nil)
  defp builder_event("start_building", _params, socket), do: move(socket, :in_progress, nil)

  # The dialog of Mark version N as built: the request is built (as of
  # its version now), what it changed is written into its spec, and then
  # the message goes into the conversation.
  defp builder_event("handover", %{"message" => text}, socket) do
    %{request: request, tenant_id: tenant_id, current_user: user} = socket.assigns

    # The build first: a build that is refused sends no message.
    with text when text != "" <- String.trim(text),
         {:ok, built} <- Submissions.transition(request, user, :built, text) do
      socket = landed(socket, built)

      socket =
        case Threads.add_message(tenant_id, user, {:intake, request.id}, %{
               kind: :note,
               body: text
             }) do
          {:ok, _message} ->
            socket

          {:error, error} ->
            Logger.error(
              "Requests: #{request.id} was built, but its message was not sent: #{inspect(error)}"
            )

            put_flash(
              socket,
              :error,
              "Built, but the message was not sent: write it in the conversation."
            )
        end

      # Sent: the draft is the message now.
      case Submissions.plan(built, user, %{handover_draft: nil}) do
        {:ok, _} ->
          :ok

        {:error, error} ->
          Logger.error(
            "Requests: failed to empty the hand-over draft of #{request.id}: #{inspect(error)}"
          )
      end

      {:noreply, socket |> assign(build_open: false, error: nil) |> reload() |> saved()}
    else
      "" ->
        {:noreply,
         assign(
           socket,
           :error,
           "Write the message to #{person_name(request.requester, "the requester")} first."
         )}

      {:error, error} ->
        Logger.error("Requests: failed to build #{request.id}: #{inspect(error)}")
        {:noreply, assign(socket, :error, "Not built: " <> move_refusal(error))}
    end
  end

  defp builder_event(event, params, socket) do
    Logger.error("Requests: #{event} with #{inspect(params)} refused: unknown")
    {:noreply, refused(socket, "action", event)}
  end

  defp move(socket, to, note) do
    request = socket.assigns.request

    case Submissions.transition(request, socket.assigns.current_user, to, note) do
      {:ok, moved} ->
        {:noreply, socket |> assign(:error, nil) |> landed(moved) |> reload() |> saved()}

      {:error, error} ->
        Logger.error("Requests: failed to move #{request.id} to #{to}: #{inspect(error)}")
        {:noreply, assign(socket, :error, "Not moved: " <> move_refusal(error))}
    end
  end

  # Why the request was not moved. What refuses the status itself (a draft
  # it still holds, an owner's yes) is a whole sentence, shown without the
  # argument's name in front of it.
  defp move_refusal(%Ash.Error.Invalid{errors: [_ | _] = errors} = error) do
    if Enum.all?(errors, &match?(%{field: :to, message: message} when is_binary(message), &1)),
      do: Enum.map_join(errors, ", ", &ErrorMessage.field_message/1),
      else: ErrorMessage.human(error)
  end

  defp move_refusal(error), do: ErrorMessage.human(error)

  # The tasks as they are now: one may have been added in another window.
  defp tasks_now(socket) do
    %{request: request, current_user: user, tasks: shown} = socket.assigns

    case Tasks.list(request.tenant_id, user, %{intake_id: request.id}) do
      {:ok, tasks} ->
        tasks

      {:error, error} ->
        Logger.error("Requests: failed to list the tasks of #{request.id}: #{inspect(error)}")
        shown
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

  # After a move to built: what it wrote into the spec the request names
  # (`Intakes.Changes.LandInSpec`), said in the page's notice. A write that
  # fails fails the move, whose sentence the move's own error shows.
  defp landed(socket, moved) do
    spec = socket.assigns.spec_marks.spec

    case SpecMarks.landed(moved, spec && spec.name) do
      nil -> socket
      words -> put_flash(socket, :info, words)
    end
  end

  defp toggle(set, value) do
    if MapSet.member?(set, value), do: MapSet.delete(set, value), else: MapSet.put(set, value)
  end

  defp agree(socket, entries, opts \\ []) do
    %{request: request, current_user: user} = socket.assigns

    case TestAgreements.agree(request, user, Map.new(entries, &{&1.id, &1.seen}), opts) do
      {:ok, _agreed} ->
        {:noreply, socket |> assign(:error, nil) |> reload() |> saved()}

      {:error, error} ->
        Logger.warning("Requests: a word on the tests of #{request.id}: #{inspect(error)}")

        {:noreply, socket |> reload() |> put_flash(:error, "Not saved: " <> word_refusal(error))}
    end
  end

  defp word_refusal(%Ash.Error.Invalid{errors: [%{field: :seen, message: message} | _]}),
    do: message

  defp word_refusal(error), do: ErrorMessage.human(error)

  defp close_scenario(socket),
    do:
      assign(socket,
        scenario_modal: nil,
        scenario_form: nil,
        scenario_tests: [],
        scenario_error: nil
      )

  defp stamp(socket, map) do
    Map.merge(map, %{
      "by" => Submissions.user_name(socket.assigns.current_user),
      "at" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    })
  end

  defp build_event("move", %{"to" => to} = params, socket) do
    request = socket.assigns.request
    note = blank(params["note"])

    with to when not is_nil(to) <- Flow.parse(to),
         {:ok, moved} <- Submissions.transition(request, socket.assigns.current_user, to, note) do
      {:noreply, socket |> landed(moved) |> reload() |> saved()}
    else
      nil ->
        {:noreply, refused(socket, "status", to)}

      {:error, error} ->
        Logger.error("Requests: failed to move #{request.id} to #{to}: #{inspect(error)}")
        {:noreply, put_flash(socket, :error, "Not moved: " <> move_refusal(error))}
    end
  end

  defp build_event("delete_request", _params, socket) do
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

  # The request is read again first: one built or declined on another page
  # takes no draft. `open` (Next step's Create draft) opens the draft too.
  defp build_event("take_draft", %{"pipeline" => pipeline_id} = params, socket) do
    %{request: %{id: id}, tenant_id: tenant_id, current_user: user} = socket.assigns

    with {:ok, %{} = request} <- Submissions.get(tenant_id, user, id),
         {:ok, _draft} <- Drafts.take(request, pipeline_id, user) do
      socket = socket |> assign(:error, nil) |> load_drafts(request) |> saved()
      {:noreply, if(params["open"], do: open_draft(socket, id, pipeline_id), else: socket)}
    else
      {:ok, nil} ->
        {:noreply, reload(socket)}

      {:error, error} ->
        Logger.error(
          "Requests: failed to take a draft of #{inspect(pipeline_id)} for #{id}: #{inspect(error)}"
        )

        why = Drafts.refusal(error) || ErrorMessage.human(error)
        {:noreply, socket |> reload() |> assign(:error, "The pipeline was not copied: " <> why)}
    end
  end

  defp build_event("open_start_pipeline", _params, socket) do
    form = StartPipelineForm.form(socket.assigns.request, socket.assigns.registry)
    {:noreply, assign(socket, starting: form, error: nil)}
  end

  # The dialog was closed on the way.
  defp build_event("start_pipeline" <> _event, _params, %{assigns: %{starting: nil}} = socket),
    do: {:noreply, socket}

  defp build_event("start_pipeline_how", %{"how" => how}, socket) when how in ~w(new existing),
    do: {:noreply, socket |> update(:starting, &Map.put(&1, "how", how)) |> assign(:error, nil)}

  defp build_event("start_pipeline_change", %{"start" => params}, socket),
    do: {:noreply, start_typed(socket, params)}

  # As `take_draft`: the request is read again first, and the draft opened.
  defp build_event("start_pipeline", %{"start" => params}, socket) do
    socket = start_typed(socket, params)

    %{request: %{id: id}, tenant_id: tenant_id, current_user: user, starting: form} =
      socket.assigns

    with {:ok, what} <- StartPipelineForm.what(form, socket.assigns.pipelines),
         {:ok, %{} = request} <- Submissions.get(tenant_id, user, id),
         {:ok, pipeline_id} <- StartPipeline.run(request, user, form["row"], what) do
      {:noreply,
       socket
       |> assign(starting: nil, error: nil)
       |> reload()
       |> saved()
       |> open_draft(id, pipeline_id)}
    else
      {:ok, nil} ->
        {:noreply, reload(socket)}

      {:error, message} when is_binary(message) ->
        {:noreply, assign(socket, :error, message)}

      # The flow has its pipeline, so the dialog has nothing left to ask.
      {:error, {:no_draft, error} = refusal} ->
        Logger.error("Requests: no draft of the pipeline started for #{id}: #{inspect(error)}")

        {:noreply,
         socket
         |> assign(:starting, nil)
         |> reload()
         |> assign(:error, StartPipeline.refusal(refusal))}

      {:error, error} ->
        Logger.error("Requests: no pipeline started for #{id}: #{inspect(error)}")
        why = StartPipeline.refusal(error) || ErrorMessage.human(error)
        {:noreply, socket |> reload() |> assign(:error, "The pipeline was not started: " <> why)}
    end
  end

  # The draft goes in as this page showed it (`read`): one saved since, here
  # or elsewhere, is refused and shown again. The pipeline's tests then run on
  # what was saved, as after a save in the editor.
  defp build_event("put_draft_into_pipeline", %{"id" => draft_id} = params, socket) do
    %{request: request, drafts: drafts, current_user: user, tenant_id: tenant_id} = socket.assigns

    with %{draft: draft, alert_rules: rules} <- Enum.find(drafts, &(&1.draft.id == draft_id)),
         :ok <- FlowRequestDraft.as_shown(draft, rules, params["read"]),
         told = FlowRequestDraft.told(socket.assigns, draft),
         stamp = DraftRules.stamp(rules),
         {:ok, result} <- Drafts.put_into_pipeline(draft, user, told: told, rules: stamp) do
      PipelineTests.after_save(result.pipeline.id, tenant_id, actor: user)

      {:noreply,
       socket
       |> assign(:error, nil)
       |> put_flash(:info, DraftsSection.into_done(result, Releases.control?(tenant_id)))
       |> reload()
       |> leave_empty()}
    else
      nil ->
        Logger.warning("Requests: #{request.id} holds no draft #{inspect(draft_id)} to put in")
        {:noreply, socket |> reload() |> assign(:error, Drafts.refusal(:draft_gone))}

      {:error, error} ->
        Logger.error(
          "Requests: draft #{draft_id} of #{request.id} not put into its pipeline: #{inspect(error)}"
        )

        why = Drafts.refusal(error) || ErrorMessage.human(error)

        {:noreply,
         socket
         |> reload()
         |> assign(:into_told, FlowRequestDraft.told_now(error, shown_draft(drafts, draft_id)))
         |> assign(:error, "The draft was not put into the pipeline: " <> why)}
    end
  end

  defp build_event("discard_draft", %{"id" => draft_id}, socket) do
    %{request: request, drafts: drafts, current_user: user} = socket.assigns

    with true <- DraftsSection.open?(request),
         %{draft: draft} <- Enum.find(drafts, &(&1.draft.id == draft_id)),
         :ok <- Drafts.discard(draft, user) do
      {:noreply, socket |> assign(:error, nil) |> load_drafts(request) |> saved()}
    else
      false ->
        Logger.warning(
          "Requests: draft #{inspect(draft_id)} not discarded: #{request.id} is #{request.status}"
        )

        {:noreply,
         assign(
           socket,
           :error,
           "The draft was not discarded: the request is #{String.downcase(Flow.label(request.status))}."
         )}

      nil ->
        Logger.warning("Requests: #{request.id} holds no draft #{inspect(draft_id)} to discard")
        {:noreply, socket |> reload() |> assign(:error, "That draft is not there any more.")}

      {:error, error} ->
        Logger.error(
          "Requests: failed to discard draft #{draft_id} of #{request.id}: #{inspect(error)}"
        )

        {:noreply,
         assign(socket, :error, "The draft was not discarded: " <> ErrorMessage.human(error))}
    end
  end

  # Before the first submit the request is written directly; after it, the
  # change is written at once too, and kept in its history.
  defp save(%{assigns: %{request: %{version: version}}} = socket, attrs, what)
       when version > 0 do
    %{request: request, current_user: user} = socket.assigns

    case Versions.write(request, user, written_values(request, attrs)) do
      {:ok, _written} ->
        {:noreply, socket |> assign(:error, nil) |> reload() |> saved()}

      {:error, error} ->
        Logger.error("Requests: failed to save #{what} of #{request.id}: #{inspect(error)}")
        {:noreply, put_flash(socket, :error, "Not saved: " <> ErrorMessage.human(error))}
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
        {:noreply, socket |> assign(error: nil, submit_errors: %{}) |> reload() |> saved()}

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

  # The keys a write sets: each answer that differs from the request's,
  # and each part by its key.
  defp written_values(request, attrs) do
    parts = Map.new(Versions.parts(), fn {key, attribute} -> {attribute, key} end)

    Enum.reduce(attrs, %{}, fn
      {:answers, answers}, acc ->
        for {key, value} <- answers,
            not Versions.same?(Map.get(request.answers || %{}, key), value),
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

  defp tab_path(socket, tab, at \\ nil) do
    params = if at, do: %{"tab" => tab, "at" => at}, else: %{"tab" => tab}

    SystemsComponents.href(
      socket.assigns.tenant_query,
      "/requests/#{socket.assigns.request.id}",
      params
    )
  end

  # Where the request is on its way (`Intakes.Steps.flow/2`), and what it is
  # read from that the page shows too: for the page and for its top bar.
  defp page_flow(assigns) do
    %{request: request, current_user: user, can_build: can_build} = assigns
    systems = request_systems(assigns.view, assigns.registry, assigns.deciders)

    # What Check request asks about: the sections the request says something
    # in. The menu's count, the cards and Before you approve go by it.
    check_context =
      check_context(
        systems,
        assigns.counts,
        assigns.sources,
        assigns.spec_marks,
        assigns.scenario_view,
        Builder.requester_builds?(request, user, can_build, assigns.members)
      )

    same_person = Builder.same_person?(request, check_context)

    page = %{
      systems: systems,
      missing: missing(assigns.view),
      submittable:
        Flow.submittable?(request.status) and
          (can_build or requester?(request, user)),
      check_context: check_context,
      check_sections: Builder.asked_sections(request, check_context),
      same_person: same_person,
      estimate_asked: EstimateCard.asked(request, same_person)
    }

    flow =
      NextStep.flow(request, %{
        missing: page.missing,
        can_build: can_build,
        user: user,
        submittable: page.submittable,
        same_person:
          if(request.status == :draft,
            do: Builder.same_person?(%{request | status: :submitted}, check_context),
            else: same_person
          ),
        sections: page.check_sections,
        asks: assigns.asks,
        approvable: Owners.approvable(request),
        estimate: page.estimate_asked,
        can_accept_estimate: assigns.can_accept_estimate,
        drafts: assigns.drafts,
        start: assigns.draft_start,
        release_control: assigns.release_control,
        going: assigns.going,
        view: assigns.scenario_view,
        word: assigns.word,
        tasks: assigns.tasks,
        links: assigns.links,
        versions: assigns.versions,
        can_confirm: assigns.can_confirm
      })

    Map.put(page, :flow, flow)
  end

  defp reload(socket), do: load(socket, socket.assigns.request.id)

  defp load(socket, id) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    case Submissions.get(tenant_id, user, id) do
      {:ok, nil} ->
        not_found(socket, "That request is not there.")

      {:ok, request} ->
        show(socket, request)

      {:error, error} ->
        Logger.error("Requests: failed to read #{id}: #{inspect(error)}")
        not_found(socket, "The request could not be read: " <> ErrorMessage.human(error))
    end
  end

  # The request, and all the page shows of it, read again.
  defp show(socket, request) do
    %{current_user: user} = socket.assigns

    socket
    |> assign(:request, request)
    |> assign(:page_title, request.title)
    |> load_versions(request)
    |> assign(:links, Submissions.resolve_links(request))
    |> assign(scenario_view: nil, test_choices: nil)
    |> assign(:spec_marks, SpecMarks.read(request))
    |> assign(:can_confirm, Submissions.may_confirm?(request, user))
    |> assign(:can_accept_estimate, Submissions.may_accept_estimate?(request, user))
    |> assign(:word, TestWord.reader(request, user, socket.assigns.can_build))
    |> load_conversation(request)
    |> load_registry()
    |> load_work(request)
    |> load_drafts(request)
    |> load_options(request)
    |> load_members()
    |> assign_built()
    |> assign_features()
    |> assign(:flow_states, FlowStates.read(request.tenant_id, user, request.flows))
    |> assign_send_back()
  end

  # Whether the reader is asked if it works. Once somebody confirmed it or sent
  # it back there is nothing to send, here or from the Conversation.
  defp assign_send_back(socket) do
    if NextStep.asks_whether_it_works?(page_flow(socket.assigns).flow),
      do: assign(socket, :can_send_back, true),
      else: assign(socket, can_send_back: false, sending_back: nil, start_text: nil)
  end

  # Read once for the page.
  defp load_members(%{assigns: %{members: nil, tenant_id: tenant_id}} = socket),
    do: assign(socket, :members, Submissions.members(tenant_id, socket.assigns.current_user))

  defp load_members(socket), do: socket

  # The history and coming changes, and the marks they put on the answers.
  defp load_versions(socket, request) do
    %{current_user: user} = socket.assigns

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

    assign(socket,
      versions: versions,
      view: request,
      marks: change_marks(versions)
    )
  end

  # What was built and where it runs, for Result and history: read only
  # while that tab is open, since where each pipeline runs reads every
  # environment's set.
  defp assign_built(%{assigns: %{tab: "result", request: %{}}} = socket),
    do:
      assign(
        socket,
        :built,
        Built.built(
          socket.assigns.request,
          socket.assigns.links,
          ScenarioChanges.test_ids(socket.assigns.request)
        )
      )

  defp assign_built(socket), do: socket

  # The request's scenario changes over its spec: read once per load, for
  # the Features section and, while the request changes any scenario, for
  # the rail on every tab (the proof card, the build step).
  defp assign_features(
         %{assigns: %{request: %{} = request, scenario_view: nil, tab: tab}} = socket
       ) do
    if tab == "features" or List.wrap(request.scenario_changes) != [] do
      case ScenarioChanges.view(request, socket.assigns.current_user) do
        {:ok, view} ->
          assign(socket, :scenario_view, view)

        {:error, error} ->
          Logger.error(
            "Requests: failed to read the scenario changes of #{request.id}: #{inspect(error)}"
          )

          socket
      end
    else
      socket
    end
  end

  defp assign_features(socket), do: socket

  # The tests a scenario can be proven with, for its dialog's picker: the
  # builder's, read when the dialog first opens.
  defp assign_test_choices(%{assigns: %{test_choices: nil}} = socket) do
    if builder_here?(socket),
      do:
        assign(
          socket,
          :test_choices,
          Built.choices(socket.assigns.request, socket.assigns.links)
        ),
      else: socket
  end

  defp assign_test_choices(socket), do: socket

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
      if Builder.builder?(request, user, socket.assigns.can_build) and
           request.status in [:submitted, :approved, :in_progress],
         do:
           Tasks.suggest_estimate(tenant_id, user, Enum.map(request.systems, & &1["id"]))
           |> Enum.reject(&(&1.id == request.id)),
         else: []

    assign(socket,
      asks: asks,
      tasks: tasks,
      pipeline_work:
        PipelineChanges.for_request(tenant_id, Enum.map(tasks, & &1.id), user, builds(request)),
      time: Tasks.totals(tenant_id, tasks),
      estimate_from: estimate_from
    )
  end

  defp refresh_proof(socket),
    do: socket |> assign(:scenario_view, nil) |> assign_built() |> assign_features()

  defp start_typed(socket, params) do
    %{request: request, registry: registry} = socket.assigns
    update(socket, :starting, &StartPipelineForm.change(&1, params, request, registry))
  end

  # As the link of its row.
  defp open_draft(socket, request_id, pipeline_id) do
    key = FlowComponents.workbench_key(pipeline_id, nil, request_draft: request_id)
    Workbench.open_or_queue(socket, key)
  end

  defp shown_draft(drafts, id),
    do: Enum.find_value(drafts, &if(&1.draft.id == id, do: &1.draft))

  # The drafts the request holds. When they cannot be read
  # (`Drafts.for_request/2` logs it), the page keeps those it shows.
  defp load_drafts(socket, request) do
    case Drafts.for_request(request, socket.assigns.current_user) do
      {:ok, drafts} ->
        socket
        |> assign(:drafts, drafts)
        |> assign(:release_control, Releases.control?(request.tenant_id))
        |> assign(:going, GoingLive.read(request, socket.assigns.links))
        |> assign_draft_start(request)
        |> assign_draft_changes()

      {:error, error} ->
        Logger.error("Requests: failed to read the drafts of #{request.id}: #{inspect(error)}")
        assign(socket, :error, "The drafts could not be read: " <> ErrorMessage.human(error))
    end
  end

  # How much each draft changes, for its row, and what else a draft can be
  # taken of: read only while Draft is open, since the first reads a
  # revision per draft and compares it.
  defp assign_draft_changes(%{assigns: %{tab: "draft", request: %{}} = assigns} = socket),
    do:
      assign(socket,
        draft_changes: Map.new(assigns.drafts, &{&1.draft.id, Drafts.changes(&1.draft)}),
        draft_candidates: Drafts.candidates(assigns.request, assigns.links)
      )

  defp assign_draft_changes(socket), do: socket

  # Where the pipeline's draft stands for Next step (`Drafts.start/2`), on
  # every tab, from the approval until it is built.
  defp assign_draft_start(socket, %{status: status} = request)
       when status in [:approved, :in_progress],
       do: assign(socket, :draft_start, Drafts.start(request, socket.assigns.links))

  defp assign_draft_start(socket, _request), do: assign(socket, :draft_start, :none)

  # The request's moves to Built, oldest first, each with the version it
  # stamped (counted back from `build_number`, as the Changes tab counts).
  defp builds(request) do
    built =
      request.events
      |> Enum.filter(&(&1.kind == :status and &1.to_status == :built))
      |> Enum.sort_by(& &1.inserted_at, DateTime)

    total = length(built)

    built
    |> Enum.with_index(1)
    |> Enum.map(fn {event, i} ->
      {event.inserted_at, (request.build_number || 0) - (total - i)}
    end)
    |> Enum.filter(fn {_at, n} -> n > 0 end)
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

  # The tenant's systems the request does not have yet: what Add a system
  # offers.
  defp free_systems(systems, registry),
    do: Enum.reject(registry, fn s -> Enum.any?(systems, &(&1["id"] == s.id)) end)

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
  # version marks. What the assistant wrote is not marked as its own: the
  # text is the request's, whoever wrote it.
  attr :tab, :string, required: true
  attr :view, :map, required: true
  attr :request, :map, required: true
  attr :marks, :map, required: true
  attr :asks, :any, required: true
  attr :sources, :any, required: true
  attr :editable, :boolean, required: true
  attr :all_fields, :list, required: true
  attr :changed, :map, required: true
  attr :names, :map, required: true
  attr :rest, :global

  defp prose_cards(assigns) do
    assigns = assign(assigns, fields: prose_fields(assigns.view, assigns.tab))

    ~H"""
    <ChangedMarks.changed_part
      :for={field <- @fields}
      id={"request-prose-#{field["key"]}"}
      marks={@changed}
      parts={[{:answer, field["key"]}]}
      class="alternera-card alternera-prose-card px-5 py-4 mb-3.5"
    >
      <.prose_section
        id={"request-answer-#{field["key"]}"}
        heading={field["label"]}
        field={"answer:" <> field["key"]}
        value={Map.get(@view.answers, field["key"])}
        editable={@editable}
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
    </ChangedMarks.changed_part>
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

  attr :changed, :map, required: true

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
      <div class="alternera-card alternera-answers">
        <.card_head title={@heading} />
        <div
          :for={field <- @fields}
          class="alternera-answer-row"
          id={"request-field-#{field["key"]}"}
          data-missing={field in @missing}
        >
          <div class="alternera-answer-label">
            {field["label"]}
            <span :if={field in @missing} class="alternera-needed">· {if @submittable,
              do: "needed before you can submit",
              else: "not answered yet"}</span>
            <ChangedMarks.pill
              :if={@changed[{:answer, field["key"]}]}
              id={"request-changed-#{field["key"]}"}
              mark={@changed[{:answer, field["key"]}]}
            />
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

  # What Check request asks about (`Builder.asked_sections/2`), for the page
  # and for its entry in the sidebar.
  defp check_context(systems, counts, sources, spec_marks, scenario_view, requester_builds?) do
    %{
      systems: systems,
      counts: counts,
      sources: sources,
      spec_marks: spec_marks,
      scenario_view: scenario_view,
      requester_builds: requester_builds?
    }
  end
end
