defmodule AlterneraWeb.Workbench.TestEditorItem do
  @moduledoc """
  The test editor (`AlterneraWeb.TestsLive.Editor`) as a Workbench item
  (`AlterneraWeb.Workbench.Item`): what the Tests page's editor modal
  shows, in a tab.

  ## Keys

    * `"test:<test id>"`: a saved test, read as the user in the tab's
      tenant (`TestEditorHost.load_test/3`).
    * `"test:new"`, with the seed as a query (`"test:new?type=spy&from_exchange=<id>"`,
      `new_key/1`): a test not saved yet, blank or seeded from a recorded
      exchange (`TestEditorHost.new_test/3`). Creating needs the tenant
      admin or developer role, read when the tab opens. The tab opens as
      `"test:new:<uuid>"`: its draft is the editing session of the document
      `"new:<uuid>"`, which the editor joins each time it is drawn. A second
      request with the same seed selects that tab.
    * A reload restores `"test:new:<uuid>"` while its draft row is there (a
      new test's session keeps it while its tab is there (`Session.hold/1`)
      and until ten minutes after its last participant
      left, `Editing.Session`); after that the tab is dropped, and the
      Workbench logs why.

  The title is the editor's: "Edit · <name>", "New test".

  ## Hosting the editor

  The editor's messages to its LiveView process (the Workbench's) come here
  through `handle_info/3` and `TestEditorHost.message/2`. The editor names
  this tab in each (its `host_tag`, `{:workbench_item, key, message}`), and
  its editing session is this tab's (`editing_key/1`), so with several panes
  drawn the messages reach this tab and no other:

    * the editing session it joined is kept in the tab's state and left
      when the tab stops being drawn (`deactivate/1`: another tab selected,
      this one closed, the Workbench minimised or cleared); the draft stays
      and the editor joins again when the tab comes back;
    * the session's own messages are handed to the editor while it is
      drawn;
    * Save keeps the tab and retitles it; a new test saved and kept open
      becomes `"test:<id>"` in place; Save and close, Discard and close and
      Close and keep the draft close it.

  Close, the tab's × and Escape on a draft with unsaved
  changes ask first (`request_close/1`, `TestEditorHost.request_close/1`):
  the footer shows the editor's own question, and the tab stays open until
  an answer that closes. Switching to another tab asks nothing.

  Links in the editor to other pages' dialogs (the tenant's settings) move
  the page behind and minimise the Workbench, as every live link in it does.
  """

  use AlterneraWeb, :live_component

  @behaviour AlterneraWeb.Workbench.Item

  require Logger

  alias Alternera.Editing.Sessions
  alias AlterneraWeb.Live.Shared.EditorSession
  alias AlterneraWeb.Live.Shared.TestEditorHost
  alias AlterneraWeb.TestsLive.Editor
  alias AlterneraWeb.TestWriteAccess
  alias AlterneraWeb.Workbench

  # An id's suffix: `<test id>?run=<execution id>`, an execution's Show in
  # Test, the test opened on that run.
  @run "?run="

  @log "Workbench.TestEditorItem"

  # The seed a new test's key may carry.
  @seed_params ["type", "from_exchange"]

  # ---- Keys ------------------------------------------------------------------

  @doc """
  The key that opens a new test seeded as `params` say (`"type"`,
  `"from_exchange"`; anything else is left out), or `{:error, message}`
  for a probe while probes are off.
  """
  @spec new_key(map()) :: {:ok, String.t()} | {:error, String.t()}
  def new_key(params) do
    seed = seed(params)

    if probe_refused?(seed),
      do: {:error, "Probes are not enabled"},
      else: {:ok, "test:new" <> if(seed == %{}, do: "", else: "?" <> URI.encode_query(seed))}
  end

  defp seed(params) do
    params
    |> Map.take(@seed_params)
    |> Map.reject(fn {_name, value} -> value in [nil, ""] end)
    |> Map.new(fn {name, value} -> {name, to_string(value)} end)
  end

  defp probe_refused?(seed),
    do:
      TestEditorHost.parse_test_type(seed["type"]) == :probe and
        not Alternera.Features.probes_enabled?()

  # ---- Item ------------------------------------------------------------------

  @impl AlterneraWeb.Workbench.Item
  def type, do: "test"

  # An editor opens where the work grows: its frame is pinned from the
  # first tab (`Tabs`).
  @impl AlterneraWeb.Workbench.Item
  def pins_frame?, do: true

  # Its sticky heading names it: the frame shows no title of its own.
  @impl AlterneraWeb.Workbench.Item
  def own_heading?, do: true

  # The editing session the editor joins: the test's, or a new test's draft.
  @impl AlterneraWeb.Workbench.Item
  def editing_key(%{tenant_id: tenant_id, state: state}),
    do: Sessions.key(tenant_id, :test, document_id(state))

  @impl AlterneraWeb.Workbench.Item
  def new_draft_key(%{state: %{test: %{id: id}}}) when is_binary(id), do: nil
  def new_draft_key(tab), do: editing_key(tab)

  # The drawn editor stays in its session and has told its host all it will.
  @impl AlterneraWeb.Workbench.Item
  def carry_over(state, fresh),
    do: Map.merge(fresh, Map.take(state, [:session, :draft_left?, :host]))

  defp document_id(%{test: %{id: id}}) when is_binary(id), do: id
  defp document_id(%{new_document_id: document_id}), do: document_id

  @impl AlterneraWeb.Workbench.Item
  def valid_id?("new"), do: true
  def valid_id?("new?" <> _query), do: true
  def valid_id?("new:" <> uuid), do: uuid?(uuid)

  def valid_id?(id) do
    case String.split(id, @run) do
      [test_id] -> uuid?(test_id)
      [test_id, run] -> uuid?(test_id) and uuid?(run)
      _other -> false
    end
  end

  defp uuid?(id), do: match?({:ok, _uuid}, Ecto.UUID.cast(id))

  @impl AlterneraWeb.Workbench.Item
  def path("new:" <> _uuid), do: nil
  def path("new"), do: {"/tests/new", []}
  def path("new?" <> seed), do: {"/tests/new", seed |> URI.query_decoder() |> Enum.to_list()}

  def path(id) do
    case String.split(id, @run) do
      [test_id] -> {"/tests/#{test_id}/edit", []}
      [test_id, run] -> {"/tests/#{test_id}/edit", test_run: run}
    end
  end

  # The editor opens in the layout the page's address names
  # (`?test_layout=`, which the editor's `LayoutAddress` hook keeps there).
  @impl AlterneraWeb.Workbench.Item
  def load(id, ctx) do
    [test_id | run] = String.split(id, @run)

    case open(test_id, ctx) do
      {:ok, state} ->
        {:ok,
         state
         |> show_run(run)
         |> Map.put(:layout, page_layout(ctx))
         |> Map.put(:tab, page_param(ctx, "test_tab"))}

      error ->
        error
    end
  end

  defp show_run(state, [run]), do: Map.put(state, :show_execution, run)
  defp show_run(state, []), do: state

  defp page_layout(ctx), do: page_param(ctx, "test_layout")

  defp page_param(%{page_url: url}, param) when is_binary(url),
    do: (URI.parse(url).query || "") |> URI.decode_query() |> Map.get(param)

  defp page_param(_ctx, _param), do: nil

  defp open("new:" <> _uuid = document_id, ctx), do: restore_new(document_id, ctx)
  defp open("new", ctx), do: load_new(%{}, ctx)
  defp open("new?" <> query, ctx), do: load_new(seed(URI.decode_query(query)), ctx)

  defp open(id, %{current_user: user, tenant_id: tenant_id}) do
    case TestEditorHost.load_test(id, user, tenant_id) do
      {:ok, test} -> {:ok, state(test, nil, nil, nil)}
      {:error, error} -> {:error, "not readable in tenant #{tenant_id} (#{inspect(error)})"}
    end
  end

  # A test not saved yet: refused before it opens, so nobody fills in a
  # form the save then refuses.
  defp load_new(seed, %{current_user: user, tenant_id: tenant_id}) do
    with :ok <- may_create(user, tenant_id),
         false <- probe_refused?(seed) do
      {test, notice} = TestEditorHost.new_test(seed, user, tenant_id)
      {:ok, state(test, "new:" <> Ecto.UUID.generate(), seed, notice)}
    else
      true -> {:error, "probes are not enabled"}
      {:error, reason} -> {:error, reason}
    end
  end

  # A new test's tab after a reload: its draft, while it is there.
  defp restore_new(document_id, %{current_user: user, tenant_id: tenant_id}) do
    with :ok <- may_create(user, tenant_id),
         {:ok, %{document: document}} <-
           Sessions.draft(Sessions.key(tenant_id, :test, document_id)) do
      test = TestEditorHost.build_new_test(TestEditorHost.parse_test_type(document["type"]))
      {:ok, state(test, document_id, nil, nil)}
    else
      {:ok, nil} -> {:error, "its draft is gone"}
      {:error, reason} when is_binary(reason) -> {:error, reason}
      {:error, error} -> {:error, "its draft could not be read (#{inspect(error)})"}
    end
  end

  defp may_create(user, tenant_id) do
    case TestWriteAccess.check(user, tenant_id) do
      :granted ->
        :ok

      access ->
        TestWriteAccess.log_refusal("#{@log} new test", user, tenant_id, access)
        {:error, "the user may not create tests (#{access})"}
    end
  end

  # The tab's state: the test the editor opens on, a new test's draft
  # document and seed, what the seed could not give (`notice`), the host's
  # view of the editor (`TestEditorHost.state/0`) and the editing session
  # the drawn editor joined; `load/2` adds the layout the editor opens in.
  defp state(test, new_document_id, seed, notice) do
    %{
      test: test,
      new_document_id: new_document_id,
      seed: seed,
      notice: notice,
      host: TestEditorHost.new_state(),
      session: nil,
      # Its draft was joined when the tab stopped being drawn (`deactivate/1`).
      draft_left?: false
    }
  end

  @impl AlterneraWeb.Workbench.Item
  def key(%{test: %{id: id}}) when is_binary(id), do: "test:" <> id
  def key(%{new_document_id: document_id}), do: "test:" <> document_id

  # A new test asked for again with the same seed is the tab already open.
  @impl AlterneraWeb.Workbench.Item
  def open_key("new" <> _ = id, tabs) do
    seed =
      case id do
        "new?" <> query -> seed(URI.decode_query(query))
        _new -> %{}
      end

    Enum.find_value(tabs, fn
      %{type: __MODULE__, key: key, state: %{seed: ^seed, new_document_id: "new:" <> _}} -> key
      _other -> nil
    end)
  end

  def open_key(id, tabs) do
    with [test_id, _run] <- String.split(id, @run),
         key = "test:" <> test_id,
         %{key: ^key} <- Enum.find(tabs, &(&1.key == key)) do
      key
    else
      _other -> nil
    end
  end

  @impl AlterneraWeb.Workbench.Item
  def reopen(id, %{state: state}) do
    [_test_id | run] = String.split(id, @run)
    show_run(state, run)
  end

  @impl AlterneraWeb.Workbench.Item
  def title(%{test: test}), do: TestEditorHost.title(test)

  @impl AlterneraWeb.Workbench.Item
  def request_close(%{state: state}) do
    case TestEditorHost.request_close(state.host) do
      {:ask, host} -> {:ask, %{state | host: host}}
      :close -> :close
    end
  end

  # A saved test's draft waits for the next opening; a new test's goes ten
  # minutes after its last participant left (`Editing.Session`). An editor
  # that could join no session edits without one.
  @impl AlterneraWeb.Workbench.Item
  def keeps_draft?(%{state: %{test: %{id: id}} = state}) when is_binary(id),
    do: state.session != nil or state.draft_left?

  def keeps_draft?(_new_test), do: false

  @impl AlterneraWeb.Workbench.Item
  def closing?(state), do: state.host.close_warning

  # The tab is no longer drawn: the editor is gone, so its editing session
  # is left (the draft stays), and a question it was asking goes with it.
  @impl AlterneraWeb.Workbench.Item
  def deactivate(%{state: state}) do
    if state.session, do: EditorSession.leave(state.session)
    left? = state.session != nil or state.draft_left?
    %{state | session: nil, draft_left?: left?, host: TestEditorHost.stay(state.host)}
  end

  # Keep editing, from this tab's footer (`handle_event/3`): the question
  # goes. It comes through here, not as a state the component sends, so it
  # cannot overwrite what the editor's messages put in the tab meanwhile.
  @impl AlterneraWeb.Workbench.Item
  def handle_info({:test_editor_stay, key}, %{key: key, state: state}, _ctx),
    do: {:ok, %{state | host: TestEditorHost.stay(state.host)}, []}

  def handle_info({:test_editor_stay, _other_key}, _tab, _ctx), do: :unhandled

  # The version history names the test it restored: another editor's is
  # not this tab's.
  def handle_info({tag, resource_id}, %{state: state}, _ctx)
      when tag in [:version_restored, :version_restore_failed] and
             resource_id != state.test.id,
      do: :unhandled

  def handle_info(message, %{state: state} = tab, ctx) do
    case TestEditorHost.message(message, state.host) do
      :unhandled ->
        :unhandled

      {effect, host} ->
        {state, effects} = effect(effect, %{state | host: host}, tab, ctx)
        {:ok, state, effects}
    end
  end

  # One of `TestEditorHost`'s effects as the tab's next state and what the
  # Workbench does with the tab (`Item.effect/0`).
  defp effect(:none, state, _tab, _ctx), do: {state, []}

  # The editing session the drawn editor joined. A report from an editor
  # that is no longer drawn (it joined just before the tab was left) leaves
  # at once.
  defp effect({:session, editor_id, pid, participant_id}, state, _tab, ctx) do
    session = %{editor_id: editor_id, pid: pid, participant_id: participant_id}

    if ctx.shown? and editor_id == editor_id(state) do
      case state.session do
        %{pid: previous} = old when previous != pid -> EditorSession.leave(old)
        _same_or_none -> :ok
      end

      {%{state | session: session}, []}
    else
      EditorSession.leave(session)
      {state, []}
    end
  end

  # The drawn editor could join no session: what is typed now is in no
  # draft, whatever an earlier one held.
  defp effect(:no_session, state, _tab, _ctx),
    do: {%{state | session: nil, draft_left?: false}, []}

  # The editing session sends to this process; the drawn editor is the one
  # it is about (the editor drops a message of a session it is not in).
  defp effect({:forward, key, message}, state, _tab, ctx) do
    if ctx.shown?,
      do: send_update(Editor, id: editor_id(state), editing_message: message, editing_key: key)

    {state, []}
  end

  defp effect({:discarded, message}, state, _tab, _ctx),
    do: {state, [{:notify, :success, message}, :close]}

  defp effect({:kept_open, test}, state, _tab, _ctx),
    do: {%{state | test: test}, [{:notify, :success, TestEditorHost.saved_message(:updated)}]}

  # A new test created and kept open: the tab is the saved test's now, in
  # place, and its editor joins the test's own editing session. The new
  # test's session ended with the create.
  defp effect({:created_open, test}, state, _tab, _ctx) do
    if state.session && Process.alive?(state.session.pid), do: EditorSession.leave(state.session)

    state = %{
      state
      | test: test,
        new_document_id: nil,
        seed: nil,
        notice: nil,
        session: nil,
        draft_left?: false
    }

    message = TestEditorHost.saved_message(:created)

    {state, [{:rekey, key(state)}, {:push_event, "notification", notification(message, test)}]}
  end

  defp effect({:saved, action, test}, state, _tab, _ctx) do
    message = TestEditorHost.saved_message(action)
    {state, [{:push_event, "notification", notification(message, test)}, :close]}
  end

  defp effect({:put_test, test}, state, _tab, _ctx), do: {%{state | test: test}, []}

  # The editor closed itself: the viewer may no longer see what it shows.
  defp effect(:canceled, state, _tab, _ctx), do: {state, [:close]}

  defp effect({:version_restored, true}, state, _tab, _ctx),
    do: {state, [{:notify, :success, "Version restored successfully"}]}

  defp effect({:version_restored, false}, state, _tab, _ctx),
    do: {state, [{:notify, :error, "Failed to restore version"}]}

  # The save's toast, with a link that opens the test again.
  defp notification(message, test),
    do:
      message
      |> TestEditorHost.saved_notification(test, "/tests/#{test.id}/edit")
      |> Map.put(:link_item, "test:#{test.id}")

  # The editor component's id: the test's, or its draft's for a new one.
  defp editor_id(%{test: %{id: id}}) when is_binary(id), do: id
  defp editor_id(%{new_document_id: "new:" <> uuid}), do: "new-" <> uuid

  @doc """
  The footer for this tab: Save (unless the editor only reads or watches),
  Edit in its place on the test's canvas,
  or the close question while it asks. The frame's Close is beside Save.
  Its ids, and the form Save submits, are its pane's
  (`Workbench.pane_id/2`, `Workbench.dom_prefix/1`).
  """
  attr :state, :map, required: true
  attr :target, :string, required: true
  attr :pane, :any, required: true, doc: "the pane's index, or `:page`"

  @impl AlterneraWeb.Workbench.Item
  def actions(assigns) do
    # Called as a function with a plain map (`WorkbenchLive`), not as a
    # component: no change tracking to keep.
    dom_prefix = Workbench.dom_prefix(assigns.pane)

    assigns =
      Map.merge(assigns, %{
        id_prefix: Workbench.pane_id("wb-test-editor", assigns.pane),
        dom_prefix: dom_prefix,
        form_id: dom_prefix <> "test-editor-form"
      })

    ~H"""
    <TestEditorHost.close_warning
      :if={@state.host.close_warning}
      id_prefix={@id_prefix}
      form_id={@form_id}
      saved={is_binary(Map.get(@state.test, :id))}
      discard_target={"##{@dom_prefix}test-editor-component-#{editor_id(@state)}"}
      target={@target}
    />
    <TestEditorHost.save_buttons
      :if={not @state.host.close_warning}
      id_prefix={@id_prefix}
      form_id={@form_id}
      watching={@state.host.watching}
      viewing={@state.host.viewing}
      dirty={@state.host.dirty}
      new={not is_binary(Map.get(@state.test, :id))}
    />
    """
  end

  # ---- Component -------------------------------------------------------------

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    %{tab: tab, current_user: user} = assigns

    {:ok,
     socket
     |> assign(:key, tab.key)
     |> assign(:state, tab.state)
     |> assign(:current_user, user)
     |> assign(:tenant_id, tab.tenant_id)
     |> assign(:pane, assigns[:pane] || 0)
     |> assign(:dom_prefix, Workbench.dom_prefix(assigns[:pane] || 0))}
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    assigns = assign(assigns, :editor_id, editor_id(assigns.state))

    ~H"""
    <div id={Workbench.item_dom_id(@key, @pane)} data-workbench-item={@key}>
      <.callout
        :if={@state.notice}
        id={@dom_prefix <> "wb-test-editor-notice"}
        kind={:warning}
        class="mb-3"
      >
        {@state.notice}
      </.callout>
      <.live_component
        module={Editor}
        id={@editor_id}
        test={@state.test}
        tenant_id={@tenant_id}
        current_user={@current_user}
        new_document_id={@state.new_document_id}
        host_tag={@key}
        dom_prefix={@dom_prefix}
        editor_layout={@state[:layout]}
        editor_tab_given={@state[:tab]}
        show_execution={@state[:show_execution]}
      />
    </div>
    """
  end

  # Keep editing: the question goes (`handle_info/3`).
  @impl Phoenix.LiveComponent
  def handle_event("close_editor_stay", _params, socket) do
    send(self(), {:test_editor_stay, socket.assigns.key})
    {:noreply, socket}
  end

  # Close and keep the draft: the draft stays in the session (and on the
  # list's badge).
  def handle_event("close_editor_keep", _params, socket) do
    send(self(), {:workbench_close, socket.assigns.key})
    {:noreply, socket}
  end

  def handle_event(event, params, socket) do
    Logger.warning(
      "[#{@log}] Ignoring #{inspect(event)} (#{inspect(params)}): the Workbench's test " <>
        "editor tab does not offer it"
    )

    {:noreply, socket}
  end
end
