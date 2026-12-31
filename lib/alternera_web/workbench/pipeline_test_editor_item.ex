defmodule AlterneraWeb.Workbench.PipelineTestEditorItem do
  @moduledoc """
  The pipeline test editor (spec 067) as a Workbench item
  (`AlterneraWeb.Workbench.Item`): one pipeline test's fields, edited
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
  test), for a member who may write tests.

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

  ## Changed elsewhere

  A test review closed over the test's pipeline
  (`{:pipeline_test_review_closed, pipeline_id}`, which every tab hears)
  may have written it, so the tab reads it again (`reread/4`), as the
  flow's editor does after a review or a tab switch. Only a test stored
  since it was read is read: with nothing unsaved the tab takes it; with
  unsaved changes the draft stays and `changed_elsewhere` is set, as it is
  after a Save refused for the same reason. The draft line then says so
  and offers **Read it again**, the stored test in place of the draft, or
  **Keep my changes**, the draft on top of the stored test, which the next
  Save writes over it (`take_stored/4`).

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
  The Last run panel says which it ran against. A test that belongs to a
  request's draft (`request_draft`) runs on that request's drafts instead,
  and a new one saved with it belongs to it.

  ## State

  The form is `PipelineTestEditor`, which the flow's details column draws too;
  this module holds what the Workbench adds and the state both hosts keep
  (`load/2`, `saved/2`, `dirty?/1`). The component tells the tab each
  change (`{:workbench_item, key, {:pte_put, changes}}`), so a pane switch
  draws the tab again as it was. Close, × and Escape on a draft with unsaved changes ask
  first (`request_close/1`): Discard and close, or Keep editing.
  """

  use AlterneraWeb, :live_component

  @behaviour AlterneraWeb.Workbench.Item

  require Logger

  alias Alternera.DataMasker
  alias Alternera.Intakes.Drafts
  alias Alternera.MaskingAccess
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.RequestDraft
  alias Alternera.Testing.PipelineTest
  alias Alternera.Testing.PipelineTestDraft
  alias Alternera.Testing.PipelineTests
  alias AlterneraWeb.TestWriteAccess
  alias AlterneraWeb.Workbench
  alias AlterneraWeb.Workbench.PipelineFlowItem
  alias AlterneraWeb.Workbench.PipelineTestEditor

  @log "Workbench.PipelineTestEditorItem"

  # What a test read again after a review keeps of the tab's state.
  @kept [:active_tab, :last_run, :owner_draft, :close_warning]

  # ---- Item ------------------------------------------------------------------

  @impl Workbench.Item
  def type, do: "pipeline-test"

  @impl Workbench.Item
  def pins_frame?, do: true

  @impl Workbench.Item
  def own_heading?, do: true

  @impl Workbench.Item
  def valid_id?("new?" <> query) do
    draft_id = draft_param(query)
    query |> owner_param() |> uuid?() and (is_nil(draft_id) or uuid?(draft_id))
  end

  def valid_id?("new:" <> uuid), do: uuid?(uuid)
  def valid_id?(id), do: uuid?(id)

  defp uuid?(id), do: is_binary(id) and match?({:ok, _uuid}, Ecto.UUID.cast(id))

  defp owner_param(query), do: URI.decode_query(query)["pipeline"]
  defp draft_param(query), do: URI.decode_query(query)["request_draft"]

  @impl Workbench.Item
  # A new test's draft is in the tab that has it, so its own key has none.
  def path("new:" <> _uuid), do: nil

  def path("new?" <> query),
    do: {"/pipelines/tests/new", pipeline: owner_param(query), request_draft: draft_param(query)}

  def path(id), do: {"/pipelines/tests/#{id}", []}

  @impl Workbench.Item
  def load("new?" <> query, %{current_user: user, tenant_id: tenant_id}) do
    access = access(user, tenant_id, nil)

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
        with {:ok, row} <- read_draft(draft_param(query), user, tenant_id),
             :ok <-
               if(row == nil or Drafts.open?(row),
                 do: :ok,
                 else: {:error, "the request is closed"}
               ),
             {:ok, owner} <- read_owner(owner_param(query), row, user, tenant_id) do
          draft = PipelineTestDraft.new(owner)
          state = state(nil, owner, "new:" <> Ecto.UUID.generate(), draft, access)
          {:ok, %{state | request_draft: row}}
        end
    end
  end

  # A new test's draft lives in this process only; a reload asks for a new
  # one of the same pipeline instead (`storage_key/1`).
  def load("new:" <> _uuid, _ctx), do: {:error, "a new test's draft is not kept"}

  def load(id, %{current_user: user, tenant_id: tenant_id}) do
    with {:ok, test} <- read_test(id, user, tenant_id),
         {:ok, row} <- read_draft(test.request_draft_id, user, tenant_id),
         {:ok, owner} <- read_owner(to_string(test.pipeline_id), row, user, tenant_id) do
      access = access(user, tenant_id, row)
      scope = MaskingAccess.scope(user, tenant_id)
      shown = if access.masked, do: shown_test(test, tenant_id, scope), else: test
      state = state(test, owner, nil, PipelineTestDraft.from_test(shown), access)
      {:ok, %{state | request_draft: row}}
    end
  end

  @doc """
  `test`, already read with its stubs, as the flow's details column shows
  it without editing: read-only, whatever the user may do, and masked by
  the tenant's lists for every viewer (this view has no eye); `scope` says
  only whether the viewer may see unmasked values elsewhere.
  """
  @spec view(PipelineTest.t(), map(), String.t(), term()) :: map()
  def view(%PipelineTest{} = test, owner, tenant_id, scope) do
    masked = scope != :unmasked
    shown = shown_test(test, tenant_id, if(masked, do: scope, else: tenant_id))

    test
    |> state(owner, nil, PipelineTestDraft.from_test(shown), %{can_write: false, masked: masked})
    |> Map.merge(%{session: "view", rev: DateTime.to_unix(test.updated_at, :microsecond)})
  end

  defp read_test(id, user, tenant_id) do
    case Ash.get(PipelineTest, id,
           action: :any,
           tenant: tenant_id,
           actor: user,
           load: [:stubs]
         ) do
      {:ok, test} -> {:ok, test}
      {:error, error} -> {:error, "test not readable in tenant #{tenant_id} (#{inspect(error)})"}
    end
  end

  # The request's draft a test belongs to: it runs on it, and its owner is
  # drawn as it.
  defp read_draft(nil, _user, _tenant_id), do: {:ok, nil}

  defp read_draft(id, user, tenant_id) do
    case Ash.get(RequestDraft, id, tenant: tenant_id, actor: user) do
      {:ok, draft} -> {:ok, draft}
      {:error, error} -> {:error, "request draft #{id} not readable (#{inspect(error)})"}
    end
  end

  defp read_owner(id, nil, user, tenant_id), do: read_owner(id, user, tenant_id)

  defp read_owner(id, row, user, tenant_id) do
    with {:ok, pipeline} <- read_owner(id, user, tenant_id),
         do: {:ok, RequestDraft.pipeline(row, pipeline)}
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

  # The tests of a closed request are shown, not changed.
  defp access(user, tenant_id, row) do
    %{
      can_write:
        TestWriteAccess.granted?(TestWriteAccess.check(user, tenant_id)) and
          (row == nil or Drafts.open?(row)),
      masked: MaskingAccess.scope(user, tenant_id) != :unmasked
    }
  end

  # The test with its recorded values as an export shows them under
  # `scope`: the input, the expectations, the seed and the answers.
  defp shown_test(test, tenant_id, scope) do
    # A masked value as its token, which the run's failures show too.
    shown = PipelineTests.shown_test(test, tenant_id, DataMasker.tokenized(scope, tenant_id))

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
      # The request's draft it belongs to (`Pipelines.RequestDraft`), or nil.
      request_draft: nil,
      new_id: new_id,
      draft: draft,
      loaded: draft,
      read_only: not access.can_write or access.masked,
      masked: access.masked,
      active_tab: "request",
      last_run: nil,
      running: false,
      owner_draft: nil,
      error: nil,
      close_warning: false,
      # Stored since it was read while the draft had unsaved changes
      # (`reread/4`, a Save refused): the draft line offers what to do.
      changed_elsewhere: false,
      rev: 0
    }
  end

  @impl Workbench.Item
  def key(%{test: %PipelineTest{id: id}}), do: "pipeline-test:#{id}"
  def key(%{new_id: new_id}), do: "pipeline-test:" <> new_id

  @impl Workbench.Item
  def storage_key(%{test: nil, owner: owner} = state),
    do: "pipeline-test:new?" <> new_query(owner.id, state.request_draft)

  def storage_key(state), do: key(state)

  @doc "The query of a new test's id: its pipeline, and the request's draft it is for."
  @spec new_query(term(), RequestDraft.t() | nil) :: String.t()
  def new_query(pipeline_id, nil),
    do: URI.encode_query(%{"pipeline" => to_string(pipeline_id)})

  def new_query(pipeline_id, draft) do
    URI.encode_query(%{
      "pipeline" => to_string(pipeline_id),
      "request_draft" => to_string(draft.id)
    })
  end

  # A new test asked for again for the same pipeline is the tab already open.
  @impl Workbench.Item
  def open_key("new?" <> query, tabs) do
    owner_id = owner_param(query)
    draft_id = draft_param(query)

    Enum.find_value(tabs, fn
      %{type: __MODULE__, key: key, state: %{test: nil, owner: %{id: id}} = state} ->
        if to_string(id) == owner_id and draft_id(state) == draft_id, do: key

      _other ->
        nil
    end)
  end

  def open_key(_id, _tabs), do: nil

  defp draft_id(%{request_draft: %{id: id}}), do: to_string(id)
  defp draft_id(_state), do: nil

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

  @doc "Whether the draft differs from what was read; never for a read-only test."
  @spec dirty?(map()) :: boolean()
  def dirty?(state), do: not state.read_only and state.draft != state.loaded

  # The component's messages to its tab, `{:workbench_item, key, message}`.
  @impl Workbench.Item
  def handle_info({:pte_put, changes}, %{state: state}, _ctx),
    do: {:ok, Map.merge(state, changes), []}

  def handle_info(:pte_stay, %{state: state}, _ctx),
    do: {:ok, %{state | close_warning: false}, []}

  # Saved: the stored test is the tab's now. A new test's tab takes the
  # test's key.
  def handle_info({:pte_saved, %PipelineTest{} = test}, %{state: state}, _ctx) do
    saved = saved(state, test)
    rekey = if state.test, do: [], else: [{:rekey, key(saved)}]
    {:ok, saved, rekey ++ [{:notify, :success, "Saved test #{test.name}"}]}
  end

  # A test review closed over the test's pipeline: a verdict may have
  # written the test.
  def handle_info(
        {:pipeline_test_review_closed, pipeline_id},
        %{state: %{test: %PipelineTest{} = test} = state, tenant_id: tenant_id},
        ctx
      ) do
    if to_string(test.pipeline_id) == pipeline_id,
      do: {:ok, reread(state, ctx.current_user, tenant_id, @kept), []},
      else: {:ok, state, []}
  end

  # The request's draft went into its pipeline: the test is one of the
  # pipeline's now, and so is a new one not saved yet.
  def handle_info(
        {:request_draft_deleted, _tenant_id, id, %{into_pipeline?: true}},
        %{state: %{request_draft: %{id: draft_id}} = state, tenant_id: tenant_id},
        ctx
      ) do
    if to_string(draft_id) == id,
      do: {:ok, of_pipeline(state, ctx.current_user, tenant_id, @kept), []},
      else: {:ok, state, []}
  end

  def handle_info(_message, _tab, _ctx), do: :unhandled

  @doc "`state` once the request's draft it runs on went into its pipeline: read again (`reread/4`) as the pipeline's."
  @spec of_pipeline(map(), term(), String.t(), [atom()]) :: map()
  def of_pipeline(state, user, tenant_id, keep),
    do: reread(%{state | request_draft: nil, rev: state.rev + 1}, user, tenant_id, keep)

  @doc """
  `state` after its test was perhaps changed elsewhere: unchanged while the
  stored test is what it was read as (one read, without the stubs); else
  the stored test read again, the keys in `keep` kept, when nothing is
  unsaved; else the draft kept and `changed_elsewhere` set. A new test, or
  one that cannot be read, is left as it is.
  """
  @spec reread(map(), term(), String.t(), [atom()]) :: map()
  def reread(%{test: %PipelineTest{} = test} = state, user, tenant_id, keep) do
    cond do
      not changed_since?(test, user, tenant_id) -> state
      # `rev` moves so that the drawn editor takes it from the state.
      dirty?(state) -> %{state | changed_elsewhere: true, rev: state.rev + 1}
      true -> read_fresh(state, user, tenant_id, keep)
    end
  end

  def reread(state, _user, _tenant_id, _keep), do: state

  defp read_fresh(state, user, tenant_id, keep) do
    case load(to_string(state.test.id), %{current_user: user, tenant_id: tenant_id}) do
      {:ok, loaded} ->
        loaded |> Map.merge(Map.take(state, keep)) |> Map.put(:rev, state.rev + 1)

      {:error, reason} ->
        Logger.warning("[#{@log}] test #{state.test.id} not read again: #{reason}")
        state
    end
  end

  @doc """
  Whether `test` was stored since it was read (its `updated_at` moved on).
  A test that cannot be read counts as unchanged; the read is logged.
  """
  @spec changed_since?(PipelineTest.t(), term(), String.t()) :: boolean()
  def changed_since?(%PipelineTest{id: id, updated_at: seen}, user, tenant_id) do
    case Ash.get(PipelineTest, id, action: :any, tenant: tenant_id, actor: user) do
      {:ok, %PipelineTest{updated_at: stored}} ->
        DateTime.compare(stored, seen) == :gt

      {:error, error} ->
        Logger.warning("[#{@log}] test #{id} not read for its updated_at: #{inspect(error)}")
        false
    end
  end

  @doc """
  The changes that settle a test changed elsewhere, for the editor to take
  (`changed_elsewhere`): `:theirs` reads the stored test in place of the
  draft; `:mine` keeps the draft on top of the stored test, unsaved, so
  its Save is guarded by the stored test's `updated_at` and writes over it.
  """
  @spec take_stored(map(), :theirs | :mine, term(), String.t()) ::
          {:ok, map()} | {:error, String.t()}
  def take_stored(%{test: %PipelineTest{id: id}} = state, which, user, tenant_id) do
    case load(to_string(id), %{current_user: user, tenant_id: tenant_id}) do
      {:ok, fresh} ->
        draft = if which == :mine, do: state.draft, else: fresh.draft

        {:ok,
         %{
           test: fresh.test,
           owner: fresh.owner,
           loaded: fresh.loaded,
           draft: draft,
           error: nil,
           changed_elsewhere: false
         }}

      {:error, reason} ->
        Logger.warning("[#{@log}] test #{id} not read again: #{reason}")
        {:error, "The test could not be read again."}
    end
  end

  @doc """
  The state after `test` was saved: the stored test, read back with its
  stubs, is what the next save is guarded by. The owner's editor, when a
  pipeline tab of it is drawn (its id is the pipeline's), lists its tests
  again; with none drawn nothing is sent to.
  """
  @spec saved(map(), PipelineTest.t()) :: map()
  def saved(state, %PipelineTest{} = test) do
    draft = PipelineTestDraft.from_test(test)

    Phoenix.LiveView.send_update(AlterneraWeb.PipelinesLive.Editor,
      id: to_string(test.pipeline_id),
      tests_changed: true
    )

    %{
      state
      | test: test,
        new_id: nil,
        draft: draft,
        loaded: draft,
        error: nil,
        changed_elsewhere: false,
        rev: state.rev + 1
    }
  end

  @doc """
  The pipeline test tabs among `tabs` whose owner's unsaved draft changes,
  as `{key, state}`: the draft (`%{name, pipeline}`) of a pipeline editor
  tab drawn in a pane (`drawn`) of the same tenant whose pipeline is the
  test's owner, or nil when there is none.
  """
  @spec sync_owner_drafts([map()], [String.t()]) :: [{String.t(), map()}]
  def sync_owner_drafts(tabs, drawn) do
    drafts =
      for %{type: PipelineFlowItem, key: key, tenant_id: tenant_id, state: state} = tab <- tabs,
          key in drawn,
          %{} = draft <- [PipelineFlowItem.draft(tab)],
          into: %{},
          do: {{tenant_id, to_string(state.pipeline.id)}, draft}

    for %{type: __MODULE__, key: key, tenant_id: tenant_id, state: %{request_draft: nil} = state} <-
          tabs,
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
  attr :pane, :any, required: true, doc: "the pane it is in (`Workbench.pane_id/2`)"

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
        class="alternera-btn alternera-btn-secondary"
      >
        Keep editing
      </button>
      <button
        type="button"
        id={@id_prefix <> "-close-discard"}
        phx-click="close_discard"
        phx-target={@target}
        class="alternera-btn alternera-btn-danger"
      >
        Discard and close
      </button>
    </div>
    """
  end

  # ---- Component -------------------------------------------------------------

  @impl Phoenix.LiveComponent
  def update(%{tab: tab} = assigns, socket) do
    key = tab.key

    {:ok,
     assign(socket,
       key: key,
       pane: assigns[:pane] || 0,
       state: tab.state,
       tenant_id: tab.tenant_id,
       current_user: assigns.current_user,
       dom_prefix: Workbench.dom_prefix(assigns[:pane] || 0),
       notify: fn message -> send(self(), {:workbench_item, key, message}) end
     )}
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div id={Workbench.item_dom_id(@key, @pane)} data-workbench-item={@key}>
      <.live_component
        module={PipelineTestEditor}
        id={"pipeline-test-editor:" <> @key}
        root_id={Workbench.item_dom_id(@key, @pane) <> "-editor"}
        key={@key}
        state={@state}
        tenant_id={@tenant_id}
        current_user={@current_user}
        dom_prefix={@dom_prefix}
        notify={@notify}
      />
    </div>
    """
  end

  # The footer's close question.
  @impl Phoenix.LiveComponent
  def handle_event("close_stay", _params, socket) do
    send(self(), {:workbench_item, socket.assigns.key, :pte_stay})
    {:noreply, socket}
  end

  def handle_event("close_discard", _params, socket) do
    send(self(), {:workbench_close, socket.assigns.key})
    {:noreply, socket}
  end
end
