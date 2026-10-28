defmodule AlterneraProxyWeb.Workbench.PipelineTestEditorItem do
  @moduledoc """
  The pipeline test editor (spec 067) as a Workbench item
  (`AlterneraProxyWeb.Workbench.Item`): one pipeline test's fields, edited
  as a draft (`Testing.PipelineTestDraft`), run unsaved and saved.

  ## Keys

    * `"pipeline-test:<test id>"`: a saved test, read with its stubs as the
      user in the tab's tenant.
    * `"pipeline-test:new?pipeline=<pipeline id>"`: a test not saved yet,
      of that pipeline (`PipelineTestDraft.new/1`). Creating needs the
      right to write tests and recorded values shown unmasked, read when
      the tab opens. The tab opens as `"pipeline-test:new:<uuid>"`; a second
      request for the same pipeline selects it. Nothing of a new test's
      draft outlives the Workbench's process: a reload opens a fresh one
      for the same pipeline (`storage_key/1`).

  The Tests panel of the pipeline editor opens both (a test's pencil, New
  test), with the Workbench on and for a member who may write tests.

  ## The tab

  The item draws its own sticky heading (`own_heading?/0`): the name, the
  owner pipeline (a link that opens it in the Workbench), the Enabled
  switch, the labels as chips, and the draft line: "Unsaved changes" while
  the draft differs from what was read, **Run**, **Take result as
  expectations**, **Discard** and **Save**. Save is refused, with the
  reason, while the draft holds no expectation; a note beside it says to
  run and take the result first. Save is also refused when the test was
  saved by someone else since it was read (`PipelineTestDraft.save/5`
  guards on `updated_at`). Saving a new test re-keys the tab to
  `"pipeline-test:<id>"`.

  The tabs are Request, Answers, Store seed, Expectations and Ignore
  (`PipelineTestEditorView`); the Last run panel beside them shows the
  latest Run, what failed and an Ignore this header / path for a header or
  body failure. A test whose input holds a `[REDACTED]` header a step reads
  carries a warning.

  Read-only, for a member who may not write tests or who sees recorded
  values masked (`MaskingAccess.scope/2`): the test is shown with its
  recorded values as `PipelineTests.shown_test/3` shows them, its inputs
  disabled, and no Run, Take or Save.

  ## Running against a draft of the owner

  A Run uses the tenant's saved pipelines (`PipelineTests.tenant_pipelines/1`),
  the owner replaced by its unsaved draft when a pipeline editor tab of the
  owner is drawn in the Workbench and has one (`sync_owner_drafts/2`, which
  the Workbench calls where it settles the pipeline tabs' called drafts).
  The Last run panel says which it ran against.

  ## State

  The component keeps the draft and reports each change to the tab
  (`{:workbench_item, key, {:pte_put, changes}}`), so a pane switch draws
  the tab again as it was. A change the tab makes itself (a save) bumps
  `rev`, and the component takes the tab's state whole when `rev` moved.
  Close, ×, Escape and the backdrop on a draft with unsaved changes ask
  first (`request_close/1`): Discard and close, or Keep editing.
  """

  use AlterneraProxyWeb, :live_component

  @behaviour AlterneraProxyWeb.Workbench.Item

  require Logger

  alias AlterneraProxy.MaskingAccess
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.TestRun.Compare
  alias AlterneraProxy.Testing.PipelineTest
  alias AlterneraProxy.Testing.PipelineTestDraft
  alias AlterneraProxy.Testing.PipelineTests
  alias AlterneraProxyWeb.Components.AssertionBuilder.Tree
  alias AlterneraProxyWeb.NotificationHelpers
  alias AlterneraProxyWeb.PipelinesLive.TestsPanel
  alias AlterneraProxyWeb.TestWriteAccess
  alias AlterneraProxyWeb.Workbench
  alias AlterneraProxyWeb.Workbench.PipelineEditorItem
  alias AlterneraProxyWeb.Workbench.PipelineTestEditorForm, as: Form
  alias AlterneraProxyWeb.Workbench.PipelineTestEditorView, as: View

  @log "Workbench.PipelineTestEditorItem"

  @tabs ~w(request answers seed expectations ignore)

  # ---- Item ------------------------------------------------------------------

  @impl Workbench.Item
  def type, do: "pipeline-test"

  @impl Workbench.Item
  def pins_frame?, do: true

  @impl Workbench.Item
  def own_heading?, do: true

  @impl Workbench.Item
  def valid_id?("new?" <> query), do: query |> owner_param() |> uuid?()
  def valid_id?("new:" <> uuid), do: uuid?(uuid)
  def valid_id?(id), do: uuid?(id)

  defp uuid?(id), do: is_binary(id) and match?({:ok, _uuid}, Ecto.UUID.cast(id))

  defp owner_param(query), do: URI.decode_query(query)["pipeline"]

  @impl Workbench.Item
  def load("new?" <> query, %{current_user: user, tenant_id: tenant_id}) do
    access = access(user, tenant_id)

    cond do
      not access.can_write ->
        TestWriteAccess.log_refusal(
          "#{@log} new test",
          user,
          tenant_id,
          TestWriteAccess.check(user, tenant_id)
        )

        {:error, "the user may not write tests"}

      access.masked ->
        {:error, "the user sees recorded values masked, so may not write tests"}

      true ->
        with {:ok, owner} <- read_owner(owner_param(query), user, tenant_id) do
          draft = PipelineTestDraft.new(owner)
          {:ok, state(nil, owner, "new:" <> Ecto.UUID.generate(), draft, access)}
        end
    end
  end

  # A new test's draft lives in this process only; a reload asks for a new
  # one of the same pipeline instead (`storage_key/1`).
  def load("new:" <> _uuid, _ctx), do: {:error, "a new test's draft is not kept"}

  def load(id, %{current_user: user, tenant_id: tenant_id}) do
    access = access(user, tenant_id)

    with {:ok, test} <- read_test(id, user, tenant_id),
         {:ok, owner} <- read_owner(to_string(test.pipeline_id), user, tenant_id) do
      scope = MaskingAccess.scope(user, tenant_id)
      shown = if access.masked, do: shown_test(test, tenant_id, scope), else: test
      {:ok, state(test, owner, nil, PipelineTestDraft.from_test(shown), access)}
    end
  end

  defp read_test(id, user, tenant_id) do
    case Ash.get(PipelineTest, id, tenant: tenant_id, actor: user, load: [:stubs]) do
      {:ok, test} -> {:ok, test}
      {:error, error} -> {:error, "test not readable in tenant #{tenant_id} (#{inspect(error)})"}
    end
  end

  defp read_owner(id, user, tenant_id) when is_binary(id) do
    case Ash.get(Pipeline, id, tenant: tenant_id, actor: user) do
      {:ok, pipeline} ->
        {:ok, pipeline}

      {:error, error} ->
        {:error, "pipeline #{id} not readable in tenant #{tenant_id} (#{inspect(error)})"}
    end
  end

  defp read_owner(id, _user, _tenant_id), do: {:error, "no pipeline (#{inspect(id)})"}

  defp access(user, tenant_id) do
    %{
      can_write: TestWriteAccess.granted?(TestWriteAccess.check(user, tenant_id)),
      masked: MaskingAccess.scope(user, tenant_id) != :unmasked
    }
  end

  # The test with its recorded values as an export shows them under
  # `scope`: the input, the expectations, the seed and the answers.
  defp shown_test(test, tenant_id, scope) do
    shown = PipelineTests.shown_test(test, tenant_id, scope)

    stubs =
      Enum.zip_with(test.stubs, shown["stubs"], fn stub, shown_stub ->
        %{
          stub
          | response_headers: shown_stub["response_headers"],
            response_text_body: shown_stub["response_text_body"]
        }
      end)

    %{
      test
      | input: shown["input"],
        expectations: shown["expectations"],
        store_seed: shown["store_seed"],
        stubs: stubs
    }
  end

  # The tab's state: the stored test (nil for a new one), its owner
  # pipeline, a new test's id, the draft and what it was read as (`loaded`,
  # for Unsaved changes), the access read when the tab opened, the
  # selected tab, the last run, the owner's unsaved draft in a pipeline tab
  # beside it, the save's last refusal, the close question and `rev`.
  defp state(test, owner, new_id, draft, access) do
    %{
      test: test,
      owner: owner,
      new_id: new_id,
      draft: draft,
      loaded: draft,
      read_only: not access.can_write or access.masked,
      masked: access.masked,
      active_tab: "request",
      last_run: nil,
      owner_draft: nil,
      error: nil,
      close_warning: false,
      rev: 0
    }
  end

  @impl Workbench.Item
  def key(%{test: %PipelineTest{id: id}}), do: "pipeline-test:#{id}"
  def key(%{new_id: new_id}), do: "pipeline-test:" <> new_id

  @impl Workbench.Item
  def storage_key(%{test: nil, owner: owner}),
    do: "pipeline-test:new?" <> URI.encode_query(%{"pipeline" => to_string(owner.id)})

  def storage_key(state), do: key(state)

  # A new test asked for again for the same pipeline is the tab already open.
  @impl Workbench.Item
  def open_key("new?" <> query, tabs) do
    owner_id = owner_param(query)

    Enum.find_value(tabs, fn
      %{type: __MODULE__, key: key, state: %{test: nil, owner: %{id: id}}} ->
        if to_string(id) == owner_id, do: key

      _other ->
        nil
    end)
  end

  def open_key(_id, _tabs), do: nil

  @impl Workbench.Item
  def title(%{test: %PipelineTest{name: name}}), do: "Test · #{name}"
  def title(_new), do: "New pipeline test"

  @impl Workbench.Item
  def request_close(%{state: state}) do
    if dirty?(state), do: {:ask, %{state | close_warning: true}}, else: :close
  end

  @impl Workbench.Item
  def closing?(state), do: state.close_warning

  @impl Workbench.Item
  def deactivate(%{state: state}), do: %{state | close_warning: false}

  defp dirty?(state), do: not state.read_only and state.draft != state.loaded

  # The component's messages to its tab, `{:workbench_item, key, message}`.
  @impl Workbench.Item
  def handle_info({:pte_put, changes}, %{state: state}, _ctx),
    do: {:ok, Map.merge(state, changes), []}

  def handle_info(:pte_stay, %{state: state}, _ctx),
    do: {:ok, %{state | close_warning: false}, []}

  # Saved: the stored test is the tab's now, read back with its stubs, and
  # what the next save is guarded by. A new test's tab takes the test's key.
  def handle_info({:pte_saved, %PipelineTest{} = test}, %{state: state}, _ctx) do
    draft = PipelineTestDraft.from_test(test)

    saved = %{
      state
      | test: test,
        new_id: nil,
        draft: draft,
        loaded: draft,
        error: nil,
        rev: state.rev + 1
    }

    # The owner's editor, when a pipeline tab of it is drawn (its id is the
    # pipeline's), lists its tests again; with none drawn nothing is sent to.
    Phoenix.LiveView.send_update(AlterneraProxyWeb.PipelinesLive.Editor,
      id: to_string(test.pipeline_id),
      tests_changed: true
    )

    rekey = if state.test, do: [], else: [{:rekey, key(saved)}]
    {:ok, saved, rekey ++ [{:notify, :success, "Saved test #{test.name}"}]}
  end

  def handle_info(_message, _tab, _ctx), do: :unhandled

  @doc """
  The pipeline test tabs among `tabs` whose owner's unsaved draft changes,
  as `{key, state}`: the draft (`%{name, pipeline}`) of a pipeline editor
  tab drawn in a pane (`drawn`) of the same tenant whose pipeline is the
  test's owner, or nil when there is none.
  """
  @spec sync_owner_drafts([map()], [String.t()]) :: [{String.t(), map()}]
  def sync_owner_drafts(tabs, drawn) do
    drafts =
      for %{type: PipelineEditorItem, key: key, tenant_id: tenant_id, state: state} <- tabs,
          key in drawn,
          %{draft: %{} = draft, pipeline: %{id: id}} <- [state],
          is_binary(id),
          into: %{},
          do: {{tenant_id, id}, draft}

    for %{type: __MODULE__, key: key, tenant_id: tenant_id, state: state} <- tabs,
        draft = Map.get(drafts, {tenant_id, to_string(state.owner.id)}),
        draft != state.owner_draft,
        do: {key, %{state | owner_draft: draft}}
  end

  @doc """
  The footer: the close question while the tab asks (Discard and close,
  Keep editing). The draft's own buttons are in the heading. Ids are the
  pane's (`Workbench.pane_id/2`).
  """
  attr :state, :map, required: true
  attr :target, :string, required: true
  attr :pane, :integer, required: true

  @impl Workbench.Item
  def actions(assigns) do
    assigns =
      Map.put(assigns, :id_prefix, Workbench.pane_id("wb-pipeline-test-editor", assigns.pane))

    ~H"""
    <div
      :if={@state.close_warning}
      id={@id_prefix <> "-close-warning"}
      role="alertdialog"
      class="flex flex-wrap items-center gap-2"
    >
      <span class="text-sm text-gray-700 dark:text-gray-200">
        This test has unsaved changes.
      </span>
      <button
        type="button"
        id={@id_prefix <> "-close-stay"}
        phx-click="close_stay"
        phx-target={@target}
        class="ap-btn ap-btn-secondary"
      >
        Keep editing
      </button>
      <button
        type="button"
        id={@id_prefix <> "-close-discard"}
        phx-click="close_discard"
        phx-target={@target}
        class="ap-btn ap-btn-danger"
      >
        Discard and close
      </button>
    </div>
    """
  end

  # ---- Component -------------------------------------------------------------

  @impl Phoenix.LiveComponent
  def update(%{tab: tab} = assigns, socket) do
    state = tab.state

    socket =
      if socket.assigns[:key] == tab.key and socket.assigns[:rev] == state.rev do
        # The tab's state is what this component reported, but for what the
        # Workbench settles beside it.
        assign(socket, :owner_draft, state.owner_draft)
      else
        socket
        |> assign(Map.take(state, [:test, :owner, :new_id, :draft, :loaded, :read_only]))
        |> assign(Map.take(state, [:masked, :active_tab, :last_run, :owner_draft, :error, :rev]))
        |> assign_new(:running, fn -> false end)
        |> assign(:new_label, nil)
      end

    {:ok,
     socket
     |> assign(:key, tab.key)
     |> assign(:tenant_id, tab.tenant_id)
     |> assign(:current_user, assigns.current_user)
     |> assign(:dom_prefix, Workbench.dom_prefix(assigns[:pane] || 0))}
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    draft = assigns.draft
    owner_pipeline = if assigns.owner_draft, do: assigns.owner_draft.pipeline, else: assigns.owner

    assigns =
      assigns
      |> assign(:dirty, not assigns.read_only and draft != assigns.loaded)
      |> assign(:can_take, can_take?(assigns.last_run))
      |> assign(:steps, PipelineTestDraft.request_steps(owner_pipeline))
      |> assign(:redacted, redacted_headers(assigns.test))

    ~H"""
    <div id={Workbench.item_dom_id(@key)} data-workbench-item={@key}>
      <View.heading
        draft={@draft}
        owner={@owner}
        read_only={@read_only}
        dirty={@dirty}
        running={@running}
        can_take={@can_take}
        new_label={@new_label}
        error={@error}
        target={@myself}
        dom_prefix={@dom_prefix}
      />

      <.callout
        :if={@redacted != []}
        id={@dom_prefix <> "pte-redacted"}
        kind={:warning}
        size={:sm}
        class="mt-3"
      >
        <:title>Recorded as [REDACTED]</:title>
        <p>
          A step reads {Enum.join(@redacted, ", ")}, which the recording stored as [REDACTED]. The test runs on that placeholder, not on the value the client sent.
        </p>
      </.callout>

      <.callout
        :if={@read_only}
        id={@dom_prefix <> "pte-read-only"}
        kind={:info}
        size={:sm}
        class="mt-3"
      >
        {if @masked,
          do:
            "You see recorded values masked, so the test is shown read-only, its recorded values masked.",
          else: "You may not change tests, so the test is shown read-only."}
      </.callout>

      <div class="mt-3 grid gap-4 xl:grid-cols-[minmax(0,1fr)_26rem]">
        <div class="min-w-0">
          <.alternera_tabs
            id={@dom_prefix <> "pte-tabs"}
            active={@active_tab}
            on_change="set_tab"
            target={@myself}
            size="sm"
            nav_label="Pipeline test"
            class="mb-3"
          >
            <:tab id="request" label="Request" />
            <:tab id="answers" label={counted("Answers", length(@draft["stubs"] || []))} />
            <:tab id="seed" label={counted("Store seed", length(@draft["store_seed"] || []))} />
            <:tab
              id="expectations"
              label={
                counted("Expectations", PipelineTestDraft.assertion_count(@draft["expectations"]))
              }
            />
            <:tab
              id="ignore"
              label={
                counted(
                  "Ignore",
                  length(@draft["ignored_headers"] || []) + length(@draft["ignored_paths"] || [])
                )
              }
            />
          </.alternera_tabs>
          <%= case @active_tab do %>
            <% "answers" -> %>
              <View.answers_tab
                draft={@draft}
                steps={@steps}
                read_only={@read_only}
                target={@myself}
                dom_prefix={@dom_prefix}
              />
            <% "seed" -> %>
              <View.seed_tab
                draft={@draft}
                read_only={@read_only}
                target={@myself}
                dom_prefix={@dom_prefix}
              />
            <% "expectations" -> %>
              <View.expectations_tab
                draft={@draft}
                read_only={@read_only}
                target={@myself}
                dom_prefix={@dom_prefix}
              />
            <% "ignore" -> %>
              <View.ignore_tab
                draft={@draft}
                read_only={@read_only}
                target={@myself}
                dom_prefix={@dom_prefix}
              />
            <% _request -> %>
              <View.request_tab
                draft={@draft}
                read_only={@read_only}
                target={@myself}
                dom_prefix={@dom_prefix}
              />
          <% end %>
        </div>
        <View.last_run
          last_run={@last_run}
          running={@running}
          owner_draft={@owner_draft}
          draft={@draft}
          read_only={@read_only}
          masked={@masked}
          target={@myself}
          dom_prefix={@dom_prefix}
        />
      </div>
    </div>
    """
  end

  defp counted(label, 0), do: label
  defp counted(label, count), do: "#{label} #{count}"

  defp can_take?(%{result: %{observed: %{}}}), do: true
  defp can_take?(_last_run), do: false

  defp redacted_headers(%PipelineTest{redaction_flags: flags}),
    do: for(%{"name" => name} <- List.wrap(flags), do: name)

  defp redacted_headers(_new), do: []

  # ---- Events ----------------------------------------------------------------

  @impl Phoenix.LiveComponent
  def handle_event("set_tab", %{"tab" => tab}, socket) when tab in @tabs,
    do: {:noreply, put(socket, :active_tab, tab)}

  def handle_event("noop", _params, socket), do: {:noreply, socket}

  # The footer's close question.
  def handle_event("close_stay", _params, socket) do
    send(self(), {:workbench_item, socket.assigns.key, :pte_stay})
    {:noreply, socket}
  end

  def handle_event("close_discard", _params, socket) do
    send(self(), {:workbench_close, socket.assigns.key})
    {:noreply, socket}
  end

  # Read-only: nothing below changes the draft, runs or saves it.
  def handle_event(event, params, %{assigns: %{read_only: true}} = socket) do
    Logger.warning(
      "[#{@log}] Ignoring #{inspect(event)} (#{inspect(params, limit: 10)}) on the read-only " <>
        "test #{inspect(socket.assigns.key)}"
    )

    {:noreply, socket}
  end

  def handle_event("heading_change", %{"name" => name}, socket),
    do: {:noreply, edit(socket, &Map.put(&1, "name", name))}

  def handle_event("toggle_enabled", _params, socket),
    do: {:noreply, edit(socket, &Map.put(&1, "enabled", &1["enabled"] not in [true, "true"]))}

  def handle_event("label_new", _params, socket),
    do: {:noreply, assign(socket, :new_label, %{"key" => "", "value" => ""})}

  def handle_event("label_new_change", %{"label" => label}, socket),
    do: {:noreply, assign(socket, :new_label, label)}

  def handle_event("label_cancel", _params, socket),
    do: {:noreply, assign(socket, :new_label, nil)}

  def handle_event("label_add", %{"label" => %{"key" => key} = label}, socket) do
    case String.trim(key) do
      "" ->
        {:noreply, assign(socket, :new_label, label)}

      key ->
        value = String.trim(label["value"] || "")

        socket =
          edit(socket, fn draft ->
            labels = Enum.reject(draft["labels"] || [], &(hd(View.pair(&1)) == key))
            Map.put(draft, "labels", labels ++ [[key, value]])
          end)

        {:noreply, assign(socket, :new_label, nil)}
    end
  end

  def handle_event("label_remove", %{"index" => index}, socket),
    do: {:noreply, edit_list(socket, ["labels"], &Form.delete_at(&1, index))}

  def handle_event("request_change", %{"input" => input}, socket) do
    {:noreply,
     edit(socket, fn draft ->
       Map.put(draft, "input", %{
         "method" => input["method"] || "GET",
         "url" => input["url"] || "",
         "headers" => Form.pairs(input["headers"]),
         "body" => input["body"] || ""
       })
     end)}
  end

  def handle_event("answers_change", %{"stubs" => stubs}, socket) do
    {:noreply,
     edit(socket, fn draft ->
       Map.update(draft, "stubs", [], fn current ->
         Enum.map(current, fn stub ->
           case Map.get(stubs, stub["key"]) do
             nil -> stub
             posted -> Form.answered(stub, posted)
           end
         end)
       end)
     end)}
  end

  def handle_event("seed_change", %{"seed" => rows}, socket) do
    {:noreply,
     edit(socket, fn draft ->
       Map.put(draft, "store_seed", Enum.map(Form.indexed(rows), &Form.seed_row/1))
     end)}
  end

  def handle_event("ignore_change", params, socket) do
    {:noreply,
     edit(socket, fn draft ->
       draft
       |> Map.put("ignored_headers", Form.indexed(params["ignored_headers"]))
       |> Map.put("ignored_paths", Form.indexed(params["ignored_paths"]))
     end)}
  end

  def handle_event("add_row", %{"list" => list} = params, socket) do
    case Form.row_list(list, params) do
      {path, row} -> {:noreply, edit_list(socket, path, &(&1 ++ [row]))}
      nil -> {:noreply, unknown(socket, "add_row", params)}
    end
  end

  def handle_event("remove_row", %{"list" => list, "index" => index} = params, socket) do
    case Form.row_list(list, params) do
      {path, _row} -> {:noreply, edit_list(socket, path, &Form.delete_at(&1, index))}
      nil -> {:noreply, unknown(socket, "remove_row", params)}
    end
  end

  # A call answer for a Request step of the owner: the next call of that
  # step the test answers.
  def handle_event("add_call_answer", %{"step" => index}, socket) do
    steps = PipelineTestDraft.request_steps(owner_pipeline(socket))

    with {:ok, index} <- Tree.index(index),
         %{} = step <- Enum.at(steps, index) do
      {:noreply,
       edit(socket, fn draft ->
         stubs = draft["stubs"] || []

         ordinal =
           Enum.count(stubs, fn stub ->
             stub["kind"] == "call" and stub["pipeline_id"] == step["pipeline_id"] and
               stub["step_id"] == step["step_id"]
           end)

         Map.put(draft, "stubs", stubs ++ [PipelineTestDraft.call_stub(step, ordinal)])
       end)}
    else
      _none -> {:noreply, socket}
    end
  end

  def handle_event("remove_stub", %{"stub" => key}, socket) do
    {:noreply,
     edit(socket, fn draft ->
       Map.update(draft, "stubs", [], &Enum.reject(&1, fn stub -> stub["key"] == key end))
     end)}
  end

  def handle_event("ignore_header", %{"name" => name}, socket),
    do: {:noreply, edit_list(socket, ["ignored_headers"], &Form.add_new(&1, name))}

  def handle_event("ignore_path", %{"name" => path}, socket),
    do: {:noreply, edit_list(socket, ["ignored_paths"], &Form.add_new(&1, path))}

  def handle_event("run", _params, %{assigns: %{running: true}} = socket),
    do: {:noreply, socket}

  def handle_event("run", _params, socket), do: {:noreply, run(socket)}

  def handle_event("take", _params, socket) do
    case socket.assigns.last_run do
      %{result: %{observed: %{} = observed}} ->
        {:noreply,
         socket
         |> edit(&Map.put(&1, "expectations", Compare.snapshot(observed)))
         |> NotificationHelpers.notify_success("The last run's result is the expectations now")}

      _nothing ->
        Logger.warning("[#{@log}] take on #{socket.assigns.key}: no run result with observations")

        {:noreply,
         NotificationHelpers.notify_error(
           socket,
           "Run the test first: there is no result to take"
         )}
    end
  end

  def handle_event("discard", _params, socket) do
    {:noreply,
     socket
     |> assign(:draft, socket.assigns.loaded)
     |> assign(:error, nil)
     |> report(%{draft: socket.assigns.loaded, error: nil})}
  end

  def handle_event("save", _params, socket), do: {:noreply, save(socket)}

  # The assertion builder's events (`AssertionBuilder`), on the draft's
  # expectations (`AssertionBuilder.Tree`).
  def handle_event(event, params, socket) do
    case Form.expectations_event(
           event,
           params,
           socket.assigns.draft["expectations"] || Tree.new_group()
         ) do
      {:ok, tree} -> {:noreply, edit(socket, &Map.put(&1, "expectations", tree))}
      _unhandled -> {:noreply, unknown(socket, event, params)}
    end
  end

  defp unknown(socket, event, params) do
    Logger.warning(
      "[#{@log}] Ignoring #{inspect(event)} (#{inspect(params, limit: 10)}): the pipeline " <>
        "test editor does not offer it"
    )

    socket
  end

  # ---- The draft --------------------------------------------------------------

  # A change to the draft, kept here and reported to the tab.
  defp edit(socket, fun) do
    draft = fun.(socket.assigns.draft)

    socket
    |> assign(:draft, draft)
    |> report(%{draft: draft})
  end

  defp edit_list(socket, path, fun),
    do: edit(socket, &Form.update_list(&1, path, fun))

  # Fields of the component's state, kept here and reported to the tab.
  defp put(socket, key, value), do: socket |> assign(key, value) |> report(%{key => value})

  defp report(socket, changes) do
    send(self(), {:workbench_item, socket.assigns.key, {:pte_put, changes}})
    socket
  end

  defp owner_pipeline(%{assigns: %{owner_draft: %{pipeline: pipeline}}}), do: pipeline
  defp owner_pipeline(socket), do: socket.assigns.owner

  # ---- Run and save ------------------------------------------------------------

  # The draft, unsaved, through the tenant's saved pipelines, the owner as
  # its unsaved draft in a pipeline tab beside this one when there is one.
  defp run(socket) do
    %{draft: draft, owner: owner, test: original, tenant_id: tenant_id} = socket.assigns
    owner_draft = socket.assigns.owner_draft

    case PipelineTestDraft.to_test(draft, to_string(owner.id), original) do
      {:ok, test} ->
        against = if owner_draft, do: {:draft, owner_draft.name}, else: :saved

        socket
        |> assign(running: true, error: nil)
        |> start_async(:pte_run, fn ->
          pipelines = PipelineTests.tenant_pipelines(tenant_id)

          pipelines =
            if owner_draft,
              do: TestsPanel.draft_pipelines(pipelines, owner_draft.pipeline),
              else: pipelines

          {against, PipelineTests.run(test, tenant_id, pipelines: pipelines)}
        end)

      {:error, message} ->
        Logger.warning("[#{@log}] #{socket.assigns.key} could not run: #{message}")
        socket |> put(:error, message) |> NotificationHelpers.notify_error(message)
    end
  end

  @impl Phoenix.LiveComponent
  def handle_async(:pte_run, {:ok, {against, result}}, socket) do
    {:noreply,
     socket
     |> assign(:running, false)
     |> put(:last_run, %{result: result, against: against})}
  end

  def handle_async(:pte_run, {:exit, reason}, socket) do
    Logger.error("[#{@log}] The run of #{socket.assigns.key} exited: #{inspect(reason)}")

    {:noreply,
     socket
     |> assign(:running, false)
     |> NotificationHelpers.notify_error("The test could not run")}
  end

  defp save(socket) do
    %{draft: draft, owner: owner, test: original, current_user: user, tenant_id: tenant_id} =
      socket.assigns

    case TestWriteAccess.check(user, tenant_id) do
      :granted ->
        case PipelineTestDraft.save(draft, to_string(owner.id), original, user, tenant_id) do
          {:ok, test} ->
            send(self(), {:workbench_item, socket.assigns.key, {:pte_saved, test}})
            socket

          # Logged by `save/5`.
          {:error, message} ->
            socket |> put(:error, message) |> NotificationHelpers.notify_error(message)
        end

      access ->
        TestWriteAccess.log_refusal("#{@log} save", user, tenant_id, access)
        message = TestWriteAccess.refusal_message(access, "change tests")
        socket |> put(:error, message) |> NotificationHelpers.notify_error(message)
    end
  end
end
