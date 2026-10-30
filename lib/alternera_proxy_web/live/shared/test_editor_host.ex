defmodule AlterneraProxyWeb.Live.Shared.TestEditorHost do
  @moduledoc """
  What a host of the test editor (`AlterneraProxyWeb.TestsLive.Editor`)
  does around it, for its two hosts: the Tests page's modal (`TestsLive`,
  with the Workbench off) and the Workbench's test tab
  (`AlterneraProxyWeb.Workbench.TestEditorItem`).

  The editor is a live component. Its Save and Close sit outside it (in the
  modal's or the tab's footer), so it tells its LiveView process what they
  need: whether the draft has unsaved changes, whether it only watches,
  which editing session it joined, that it saved or discarded. Both hosts
  hand those messages to `message/2` and do what it answers in their own
  way: the page patches and navigates, the tab closes, re-keys or retitles.

    * `load_test/3` and `new_test/3` read the test an editor opens on: a
      saved one, or a new one, blank or seeded from a recorded exchange
      (`?type=` and `?from_exchange=`).
    * `new_state/0`, `request_close/1` and `stay/1`: the close question.
      Close, ×, Escape and the backdrop on a draft with unsaved changes
      (and not only watched) ask first; the answer closes or keeps editing.
    * `message/2`: one of the editor's messages, as the host's next step.
    * `save_buttons/1` and `close_warning/1`: the footer (Save and Close,
      or the question).
  """

  use Phoenix.Component

  import AlterneraProxyWeb.CoreComponents, only: [icon: 1]

  require Ash.Query
  require Logger

  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.Testing.Test
  alias AlterneraProxy.Testing.TestFromExchange

  @typedoc """
  The host's view of the editor shown: whether its draft has unsaved
  changes (`dirty`), whether it only reads or watches (`watching`), and
  whether Close is asking first (`close_warning`).
  """
  @type state :: %{
          dirty: boolean(),
          watching: boolean(),
          viewing: boolean(),
          close_warning: boolean()
        }

  @typedoc """
  What `message/2` asks the host to do next:

    * `:none` — only the state changed;
    * `{:session, editor_id, pid, client_id}` — the editor `editor_id`
      joined this editing session; the host leaves it once that editor is
      no longer shown (`ModalEditorNav`);
    * `{:forward, key, message}` — a message of the editing session `key`
      for the editor shown (`send_update` with `editing_message:` and
      `editing_key:`);
    * `{:discarded, message}` — the draft was discarded: close, saying so;
    * `{:kept_open, test}` — saved, the editor stays open on `test`;
    * `{:created_open, test}` — a new test was created and the editor stays
      open: it is now `test`'s;
    * `{:saved, action, test}` — saved (`:created` or `:updated`) and the
      editor closes (Save and close);
    * `{:put_test, test}` — the editor's working copy, for the host to pass
      back on its next render;
    * `:canceled` — the editor closed itself (the viewer lost the right to
      see what it shows): close without asking;
    * `{:version_restored, ok?}` — the version history restored a version,
      or failed to.
  """
  @type effect ::
          :none
          | {:session, term(), pid(), String.t()}
          | {:forward, term(), term()}
          | {:discarded, String.t()}
          | {:kept_open, map()}
          | {:created_open, map()}
          | {:saved, atom(), map()}
          | {:put_test, map()}
          | :canceled
          | {:version_restored, boolean()}

  # ---- Reading the test --------------------------------------------------

  @doc """
  A saved test as the editor opens on it, read as `user` in `tenant_id`
  with what the editor reads beside its fields.
  """
  @spec load_test(String.t(), term(), String.t() | nil) :: {:ok, map()} | {:error, term()}
  def load_test(id, user, tenant_id) do
    Test
    |> Ash.Query.load([:match_count, :update_candidates, :last_execution_result])
    |> Ash.Query.filter(id == ^id)
    |> Ash.read_one(actor: user, tenant: tenant_id)
    |> case do
      {:ok, nil} -> {:error, :not_found}
      {:ok, test} -> {:ok, test}
      {:error, error} -> {:error, error}
    end
  end

  @doc """
  A test not saved yet, for `params` (`"type"`, `"from_exchange"`): a blank
  one, or one seeded from the recorded exchange `from_exchange` when the
  monitor or Search sent the operator here through "Create Mock/Spy/Probe".

  Seeding uses the same `TestFromExchange.params/4` as the JSON:API action
  and the MCP tool, so the editor opens on exactly the test those two would
  have written: the operator just gets to see and change it first. Nothing
  is created until they save.

  Answers `{test, nil}`, or `{blank_test, message}` when the exchange gives
  nothing to build from (the message says why; the failure is logged).
  """
  @spec new_test(map(), term(), String.t() | nil) :: {map(), String.t() | nil}
  def new_test(params, user, tenant_id) do
    test_type = parse_test_type(params["type"])

    case params["from_exchange"] do
      exchange_id when is_binary(exchange_id) and exchange_id != "" ->
        seed_from_exchange(exchange_id, test_type, user, tenant_id)

      _none ->
        {build_new_test(test_type), nil}
    end
  end

  defp seed_from_exchange(exchange_id, test_type, user, tenant_id) do
    case Ash.get(HttpExchange, exchange_id, actor: user, tenant: tenant_id) do
      # Feature 038: an aborted exchange is not what the endpoint serves.
      {:ok, %{termination: termination} = exchange} when not is_nil(termination) ->
        Logger.warning(
          "[TestEditorHost] No test from exchange #{exchange_id}: it did not complete"
        )

        {build_new_test(test_type),
         TestFromExchange.not_completed_message(exchange) <>
           ", so there is nothing to build a test from."}

      {:ok, %{status_code: nil}} ->
        Logger.warning(
          "[TestEditorHost] No test from exchange #{exchange_id}: it has no recorded response"
        )

        {build_new_test(test_type),
         "That request has no recorded response, so there is nothing to build a test from."}

      {:ok, exchange} when test_type == :mock ->
        if TestFromExchange.mockable_status?(exchange) do
          {TestFromExchange.params(exchange, test_type, tenant_id), nil}
        else
          Logger.warning(
            "[TestEditorHost] Refused mock from exchange #{exchange_id}: " <>
              TestFromExchange.not_mockable_status_message(exchange)
          )

          {build_new_test(test_type),
           TestFromExchange.not_mockable_status_message(exchange) <> "."}
        end

      {:ok, exchange} ->
        {TestFromExchange.params(exchange, test_type, tenant_id), nil}

      {:error, error} ->
        Logger.error("[TestEditorHost] Failed to load exchange #{exchange_id}: #{inspect(error)}")
        {build_new_test(test_type), "Request not found."}
    end
  end

  @doc "The test type a `?type=` names: a probe, a spy, else a mock."
  @spec parse_test_type(term()) :: :probe | :spy | :mock
  def parse_test_type("probe"), do: :probe
  def parse_test_type("spy"), do: :spy
  def parse_test_type(:probe), do: :probe
  def parse_test_type(:spy), do: :spy
  def parse_test_type(_), do: :mock

  @doc "The word for a test type."
  @spec type_label(atom()) :: String.t()
  def type_label(:probe), do: "Probe"
  def type_label(:spy), do: "Spy"
  def type_label(_mock), do: "Mock"

  @doc "A blank test of `test_type`, as the editor opens on it."
  @spec build_new_test(atom()) :: map()
  def build_new_test(test_type) do
    # `request_headers`, `query_params` and `labels` are load-bearing, not
    # decoration: the editor's save handler reads all three straight off this
    # map, and map dot access on a missing key raises — so leaving them out
    # took the LiveView down on every save of a new test, before it ever
    # reached the database.
    base_test = %{
      type: test_type,
      enabled: true,
      priority: 100,
      conditions: %{},
      assertions: %{},
      request_headers: %{},
      query_params: %{},
      labels: %{},
      response_headers: %{},
      response_text_body: "",
      status_code: 200,
      response_delay_ms: 0,
      answer_over_pipeline: false
    }

    if test_type == :probe do
      Map.merge(base_test, %{
        target_url: "",
        target_method: "GET",
        timeout_ms: 30_000,
        cron_schedule: nil,
        schedule_enabled: false
      })
    else
      base_test
    end
  end

  @doc ~s(The editor's title: "Edit · <name>" for a saved test, "New test" else.)
  @spec title(map()) :: String.t()
  def title(%{id: id} = test) when is_binary(id),
    do: "Edit · " <> (Map.get(test, :name) || "test")

  def title(_new), do: "New test"

  @doc "What a save says, by its action."
  @spec saved_message(atom()) :: String.t()
  def saved_message(:created), do: "Test created successfully"
  def saved_message(:updated), do: "Test updated successfully"
  def saved_message(_other), do: "Test saved successfully"

  @doc """
  The toast of a save (`push_event(socket, "notification", …)`): it carries
  a link to the test it just wrote, so a save that closes the editor does
  not leave the operator hunting for the test in the list. `edit_url` is
  where the link goes.
  """
  @spec saved_notification(String.t(), map(), String.t()) :: map()
  def saved_notification(message, saved_test, edit_url) do
    %{
      type: "success",
      message: message,
      link: edit_url,
      link_text: "Edit #{String.downcase(type_label(Map.get(saved_test, :type)))}",
      duration: 10_000
    }
  end

  # ---- The close question ------------------------------------------------

  @doc "A host's state for an editor just shown."
  @spec new_state() :: state()
  def new_state, do: %{dirty: false, watching: false, viewing: false, close_warning: false}

  @doc """
  Close, ×, Escape or the backdrop. A draft with unsaved changes is not
  closed at once: `{:ask, state}` shows the question (Keep editing, Discard
  and close, Close and keep the draft for a saved test, Save and close; an
  in-page question, since a browser that suppresses dialogs answers
  `window.confirm` with false at once). A member who only reads, or one who
  watches, has nothing of theirs to lose: `:close`.
  """
  @spec request_close(state()) :: {:ask, state()} | :close
  def request_close(%{dirty: true, watching: false} = state),
    do: {:ask, %{state | close_warning: true}}

  def request_close(_state), do: :close

  @doc "Keep editing: the question goes."
  @spec stay(state()) :: state()
  def stay(state), do: %{state | close_warning: false}

  # ---- The editor's messages -----------------------------------------------

  @doc """
  One message of the editor (or of the editing session it joined, which
  sends to the same process), as `{effect, state}`; `:unhandled` for any
  other message.
  """
  @spec message(term(), state()) :: {effect(), state()} | :unhandled
  def message({:test_editor_dirty, dirty?}, state),
    do: {:none, %{state | dirty: dirty?, close_warning: dirty? and state.close_warning}}

  def message({:test_editor_watching, watching?}, state),
    do: {:none, %{state | watching: watching?}}

  def message({:test_editor_viewing, viewing?}, state),
    do: {:none, %{state | viewing: viewing?}}

  def message({:test_editor_session, editor_id, pid, client_id}, state),
    do: {{:session, editor_id, pid, client_id}, state}

  def message({:editing, key, message}, state), do: {{:forward, key, message}, state}

  # The open editor discarded its draft and closes: a new test's (its
  # session is gone), or any, from the close warning's Discard and close.
  def message({:test_draft_discarded, message}, _state),
    do: {{:discarded, message}, new_state()}

  def message({:test_saved, {:kept_open, test}}, state), do: {{:kept_open, test}, state}

  # A new test saved without closing: the editor opens again on the stored
  # test, in the test's own editing session.
  def message({:test_saved, {:created_open, test}}, state),
    do: {{:created_open, test}, %{state | dirty: false, close_warning: false}}

  def message({:test_saved, action, test}, _state), do: {{:saved, action, test}, new_state()}

  def message({:update_editor_test, test}, state), do: {{:put_test, test}, state}
  def message({:update_test_conditions, test}, state), do: {{:put_test, test}, state}
  def message({:test_canceled}, _state), do: {:canceled, new_state()}
  def message({:version_restored, _id}, state), do: {{:version_restored, true}, state}
  def message({:version_restore_failed, _id}, state), do: {{:version_restored, false}, state}
  def message(_other, _state), do: :unhandled

  # ---- The footer ------------------------------------------------------------

  @doc """
  Save and Close. Save submits the editor component's form
  (`test-editor-form`, `form_id`) through the `form` attribute; the
  component handles the submit and stays open. Hidden while the editor only
  reads or watches. Close is left out when `close_event` is nil (the
  Workbench's frame has its own).
  """
  attr :id_prefix, :string, default: "test-editor"
  attr :form_id, :string, default: "test-editor-form", doc: "the editor's form's DOM id"
  attr :watching, :boolean, required: true

  attr :viewing, :boolean,
    default: false,
    doc: "the test is on its canvas (`Editor.FlowMode`): Edit, in Save's place"

  attr :edit_target, :string, default: nil, doc: "the editor component, for Edit"
  attr :close_event, :string, default: nil
  attr :target, :any, default: nil

  def save_buttons(assigns) do
    ~H"""
    <button
      :if={@viewing and not @watching}
      type="button"
      id={"#{@id_prefix}-edit"}
      phx-click="test_flow_edit"
      phx-target={@edit_target}
      class="ap-btn ap-btn-primary"
    >
      <.icon name="hero-pencil" class="w-4 h-4 sm:mr-1" />
      <span class="hidden sm:inline">Edit</span>
    </button>
    <button
      :if={not @watching and not @viewing}
      type="submit"
      id={"#{@id_prefix}-save"}
      form={@form_id}
      class="ap-btn ap-btn-primary"
    >
      <.icon name="hero-check" class="w-4 h-4 sm:mr-1" />
      <span class="hidden sm:inline">
        Save
      </span>
    </button>
    <button
      :if={@close_event}
      type="button"
      id={"#{@id_prefix}-cancel"}
      phx-click={@close_event}
      phx-target={@target}
      class="ap-btn ap-btn-secondary"
    >
      Close
    </button>
    """
  end

  @doc """
  The close question, in place of the footer's buttons. The warning is the
  confirmation: Discard and close asks nothing more. It goes to the editor
  component (`discard_target`), which holds the session; Keep editing
  (`stay_event`) and Close and keep the draft (`keep_event`, a saved test
  only) go to the host (`target`); Save and close submits the editor's form
  with `close=true`. `modal_stack` marks the closing answers for the page
  modal's stack (`data-modal-stack-close`).
  """
  attr :id_prefix, :string, default: "test-editor"
  attr :form_id, :string, default: "test-editor-form", doc: "the editor's form's DOM id"
  attr :saved, :boolean, required: true, doc: "whether the test was ever saved"
  attr :discard_target, :string, required: true
  attr :stay_event, :string, default: "close_editor_stay"
  attr :keep_event, :string, default: "close_editor_keep"
  attr :target, :any, default: nil
  attr :modal_stack, :boolean, default: false

  def close_warning(assigns) do
    ~H"""
    <div id={"#{@id_prefix}-close-warning"} class="flex min-w-0 max-w-full flex-col gap-2">
      <p class="flex items-start gap-2 text-sm text-gray-800 dark:text-gray-200">
        <.icon name="hero-exclamation-triangle" class="size-5 shrink-0 text-amber-500" />
        <%!-- A test never saved: nothing to keep a draft of. --%>
        <span :if={not @saved}>
          This test is not saved yet. Save it, or discard it.
        </span>
        <span :if={@saved}>
          This draft has unsaved changes. Close and keep the draft to come back to them, or discard them for everyone in this draft.
        </span>
      </p>
      <div class="flex flex-wrap items-center justify-end gap-2">
        <button
          type="button"
          id={"#{@id_prefix}-close-stay"}
          phx-click={@stay_event}
          phx-target={@target}
          class="ap-btn ap-btn-secondary shrink-0"
        >
          Keep editing
        </button>
        <button
          type="button"
          id={"#{@id_prefix}-close-discard"}
          data-modal-stack-close={@modal_stack}
          phx-click="editing_discard_close"
          phx-target={@discard_target}
          class="ap-btn ap-btn-danger-outline shrink-0"
        >
          Discard and close
        </button>
        <button
          :if={@saved}
          type="button"
          id={"#{@id_prefix}-close-keep"}
          data-modal-stack-close={@modal_stack}
          phx-click={@keep_event}
          phx-target={@target}
          class="ap-btn ap-btn-outline shrink-0"
        >
          Close and keep the draft
        </button>
        <button
          id={"#{@id_prefix}-close-save"}
          data-modal-stack-close={@modal_stack}
          type="submit"
          form={@form_id}
          name="close"
          value="true"
          class="ap-btn ap-btn-primary shrink-0"
        >
          Save and close
        </button>
      </div>
    </div>
    """
  end
end
