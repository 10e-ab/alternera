defmodule AlterneraProxyWeb.Live.Shared.PipelineEditorHost do
  @moduledoc """
  What a host of the pipeline editor (`AlterneraProxyWeb.PipelinesLive.Editor`)
  does around it, for its two hosts, both through the flow's Parallel and
  Text layouts (`PipelinesLive.FlowParallel`): the flow page
  (`PipelinesLive.Flow`) and the Workbench's flow tab
  (`AlterneraProxyWeb.Workbench.PipelineFlowItem`).

  The editor is a live component. Its Save and Close sit outside it (in the
  modal's or the tab's footer), so it tells its LiveView process what they
  need: whether the draft has unsaved changes, whether it only watches,
  which editing session it joined, that it saved or discarded, the
  preview's choice. Both hosts hand those messages to `message/2` and do
  what it answers in their own way: the page patches and navigates, the
  tab closes, re-keys or retitles.

    * `new_pipeline/4` and `blank_pipeline/1`: the pipeline a new flow
      opens on (`FlowState.new_pipeline/4`), blank or seeded from a recorded
      exchange (`from_exchange`).
    * `title/2`: the editor's label, "Edit · <name>", "View · <name>" or
      "New pipeline".
    * `new_state/0`, `request_close/2` and `stay/1`: the close question.
      Close, ×, Escape and the backdrop on a draft with unsaved changes (for
      a member who may write, and who does not only watch) ask first; the
      answer closes or keeps editing.
    * `message/2`: one of the editor's messages, as the host's next step.
    * `save_bar/1` and `close_warning/1`: the footer (the last save's
      warnings, Save and Close, or the question).
  """

  use Phoenix.Component

  import AlterneraProxyWeb.CoreComponents, only: [icon: 1]
  import AlterneraProxyWeb.Components.Callout, only: [callout: 1]

  require Logger

  alias AlterneraProxy.Pipelines.ApiDefinitions.PipelineSeed
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.PipelineFromExchange
  alias AlterneraProxy.Pipelines.Releases
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxyWeb.PipelineWriteAccess

  @typedoc """
  The host's view of the editor shown: whether its draft has unsaved
  changes (`dirty`), whether it only watches someone else edit
  (`watching`), whether Close is asking first (`close_warning`), the last
  save's warnings with the pipeline they are about (`save_warnings`,
  `%{pipeline_id, warnings}` or nil) and a new pipeline's draft
  (`new_draft`, `"new:<uuid>"`, for the assistant's page context).
  """
  @type state :: %{
          dirty: boolean(),
          watching: boolean(),
          close_warning: boolean(),
          save_warnings: %{pipeline_id: String.t(), warnings: [String.t()]} | nil,
          new_draft: String.t() | nil
        }

  @typedoc """
  What `message/2` asks the host to do next:

    * `:none` — only the state changed;
    * `{:session, editor_id, pid, client_id}` — the editor `editor_id`
      joined this editing session; the host leaves it once that editor is
      no longer shown (`ModalEditorNav`);
    * `{:forward, key, message}` — a message of the editing session `key`
      for the editor shown (`send_update` with `editing_message:`);
    * `{:kept_open, pipeline}` — saved, the editor stays open on `pipeline`
      (its warnings are in the state);
    * `{:created_open, pipeline}` — a new pipeline was created and the
      editor stays open: it is now `pipeline`'s;
    * `{:saved, action, warnings}` — saved (`:created` or `:updated`) and
      the editor closes (Save and close);
    * `{:discarded, message}` — the draft was discarded: close, saying so;
    * `{:notify, level, message}` — say `message` (the editor refused an
      event and logged it);
    * `{:preview, choice}` — the preview selector's choice, `"opened"`,
      `"source"` or `"last"`, for the host to keep and hand back;
    * `{:version_restored, ok?}` — the version history restored a version,
      or failed to;
    * `:version_restore_refused` — the version history refused a restore
      (`version_restore_refused_message/1`).
  """
  @type effect ::
          :none
          | {:session, term(), pid(), String.t()}
          | {:forward, term(), term()}
          | {:kept_open, map()}
          | {:created_open, map()}
          | {:saved, atom(), [String.t()]}
          | {:discarded, String.t()}
          | {:notify, :error, String.t()}
          | {:preview, String.t()}
          | {:step, String.t()}
          | {:version_restored, boolean()}
          | :version_restore_refused

  @preview_choices ["opened", "source", "last"]

  # ---- The pipeline ------------------------------------------------------

  @doc """
  A saved pipeline as the editor opens on it, read as `user` in
  `tenant_id`.
  """
  @spec load_pipeline(String.t(), term(), String.t() | nil) :: {:ok, map()} | {:error, term()}
  def load_pipeline(id, user, tenant_id) do
    case Ash.get(Pipeline, id, actor: user, tenant: tenant_id) do
      {:ok, pipeline} -> {:ok, pipeline}
      {:error, error} -> {:error, error}
    end
  end

  @doc """
  A pipeline not saved yet, for `params`: a blank one, or one seeded from
  the recorded exchange `"from_exchange"` when the monitor or Search sent
  the operator here through "Create Pipeline", or from an API definition's
  operation `"from_operation"` (`ApiDefinitions.PipelineSeed`) when its
  drift report did. Nothing is created until the
  operator saves.

  Answers `{pipeline, nil}`, or `{blank_pipeline, message}` when the seed
  cannot be built (the message says why). The failure is logged through
  `log` (`log.(level, message)`), so it is the host's, under the host's
  module and its log level; by default from here.
  """
  @spec new_pipeline(map(), term(), String.t() | nil, (atom(), String.t() -> term())) ::
          {map(), String.t() | nil}
  def new_pipeline(params, user, tenant_id, log \\ &log/2)

  def new_pipeline(%{"from_exchange" => exchange_id}, user, tenant_id, log)
      when is_binary(exchange_id) and exchange_id != "" do
    case Ash.get(HttpExchange, exchange_id, actor: user, tenant: tenant_id) do
      {:ok, exchange} ->
        case PipelineFromExchange.seed(exchange, tenant_id) do
          {:ok, pipeline} ->
            {pipeline, nil}

          {:error, message} ->
            log.(:warning, "Cannot seed a pipeline from exchange #{exchange_id}: #{message}")

            {blank_pipeline(tenant_id), message}
        end

      {:error, error} ->
        log.(:error, "Failed to load exchange #{exchange_id}: #{inspect(error)}")

        {blank_pipeline(tenant_id), "Request not found."}
    end
  end

  def new_pipeline(%{"from_operation" => value}, user, tenant_id, log)
      when is_binary(value) and value != "" do
    case PipelineSeed.pipeline(value, tenant_id, user) do
      {:ok, pipeline} ->
        {pipeline, nil}

      {:error, message} ->
        log.(:warning, "Cannot seed a pipeline from operation #{inspect(value)}: #{message}")
        {blank_pipeline(tenant_id), message}
    end
  end

  def new_pipeline(_params, _user, tenant_id, _log), do: {blank_pipeline(tenant_id), nil}

  defp log(level, message), do: Logger.log(level, "[PipelineEditorHost] " <> message)

  @doc "A blank pipeline in `tenant_id`, as the editor opens on it."
  @spec blank_pipeline(String.t() | nil) :: Pipeline.t()
  def blank_pipeline(tenant_id) do
    %Pipeline{
      tenant_id: tenant_id,
      priority: 100,
      enabled: true,
      conditions: %{},
      # A blank canvas: Implementation's picker offers Continue, Upstream
      # or the pipeline's own steps.
      before: [],
      implementation: [],
      after: [],
      on_error: [],
      deadline_ms: 10_000,
      body_max_bytes: nil,
      over_limit: "refuse",
      failure_log_level: "debug",
      request_body_index: "auto",
      response_body_index: "auto"
    }
  end

  @doc """
  The editor's label: "Edit · <name>" for a saved pipeline (or "View ·
  <name>" for a member who may not write pipelines), "New pipeline" else.
  """
  @spec title(map() | nil, boolean()) :: String.t()
  def title(%{id: id, name: name}, can_write?) when is_binary(id) do
    verb = if can_write?, do: "Edit", else: "View"
    verb <> " · " <> (name || "pipeline")
  end

  def title(_new, _can_write?), do: "New pipeline"

  @doc "What a save says, by its action."
  @spec saved_message(atom()) :: String.t()
  def saved_message(:created), do: "Pipeline created successfully"
  def saved_message(:updated), do: "Pipeline updated successfully"
  def saved_message(_other), do: "Pipeline saved successfully"

  @doc "What a save says, and on a tenant with release control that it is not live."
  @spec saved_message(atom(), String.t() | nil) :: String.t()
  def saved_message(action, tenant_id) do
    case Releases.save_note(tenant_id) do
      "" -> saved_message(action)
      note -> saved_message(action) <> "." <> note
    end
  end

  @doc """
  One warning line for a save that closed the editor (its Save bar is gone
  with it), or nil when it had none.
  """
  @spec save_warnings_notice([String.t()]) :: String.t() | nil
  def save_warnings_notice([]), do: nil

  def save_warnings_notice(warnings),
    do: "#{save_warnings_title(warnings)}: #{Enum.join(warnings, "; ")}"

  # "Saved with 1 warning", "Saved with 3 warnings".
  defp save_warnings_title([_one]), do: "Saved with 1 warning"
  defp save_warnings_title(warnings), do: "Saved with #{length(warnings)} warnings"

  @doc """
  The last save's warnings for the editor open on `pipeline`, or nil: only
  the ones about that pipeline.
  """
  @spec save_warnings(state(), map() | nil) :: [String.t()] | nil
  def save_warnings(%{save_warnings: %{pipeline_id: id, warnings: warnings}}, %{id: id}),
    do: warnings

  def save_warnings(_state, _pipeline), do: nil

  @doc "What a refused version restore says, by why the editor is read-only."
  @spec version_restore_refused_message(PipelineWriteAccess.t()) :: String.t()
  def version_restore_refused_message(:unknown),
    do: PipelineWriteAccess.refusal_message(:unknown, "restore pipeline versions")

  def version_restore_refused_message(_access),
    do: PipelineWriteAccess.refusal_message(:denied, "restore pipeline versions")

  # ---- The close question ------------------------------------------------

  @doc "A host's state for an editor just shown."
  @spec new_state() :: state()
  def new_state,
    do: %{dirty: false, watching: false, close_warning: false, save_warnings: nil, new_draft: nil}

  @doc """
  Close, ×, Escape or the backdrop. A draft with unsaved changes is not
  closed at once: `{:ask, state}` shows the question (Keep editing, Discard
  and close, Close and keep the draft for a saved pipeline, Save and close;
  an in-page question, since a browser that suppresses dialogs answers
  `window.confirm` with false at once). A member who may not write, or one
  who watches, has nothing of theirs to lose: `:close`.
  """
  @spec request_close(state(), boolean()) :: {:ask, state()} | :close
  def request_close(%{dirty: true, watching: false} = state, true = _can_write?),
    do: {:ask, %{state | close_warning: true}}

  def request_close(_state, _can_write?), do: :close

  @doc "Keep editing: the question goes."
  @spec stay(state()) :: state()
  def stay(state), do: %{state | close_warning: false}

  # ---- The editor's messages -----------------------------------------------

  @doc """
  One message of the editor (or of the editing session it joined, or of
  the version history inside it, which send to the same process), as
  `{effect, state}`; `:unhandled` for any other message.
  """
  @spec message(term(), state()) :: {effect(), state()} | :unhandled

  # Whether the open editor's draft has unsaved changes, sent when it
  # changes: Close asks first while it has. Once clean (saved or
  # discarded, here or elsewhere) there is nothing left to ask about.
  def message({:pipeline_editor_dirty, dirty?}, state),
    do: {:none, %{state | dirty: dirty?, close_warning: dirty? and state.close_warning}}

  # The open editor only watches someone else edit: no Save.
  def message({:pipeline_editor_watching, watching?}, state),
    do: {:none, %{state | watching: watching?}}

  # The draft of the new pipeline open in the editor, for the assistant's
  # page context.
  def message({:pipeline_editor_new_draft, document_id}, state),
    do: {:none, %{state | new_draft: document_id}}

  def message({:pipeline_editor_session, editor_id, pid, client_id}, state),
    do: {{:session, editor_id, pid, client_id}, state}

  def message({:editing, key, message}, state), do: {{:forward, key, message}, state}

  # A save that keeps the editor open (feature 055, D1): the host holds the
  # stored pipeline the editor now holds, so the editor keeps its state.
  # The save's warnings show above the Save bar until the next save.
  def message({:pipeline_saved, {:kept_open, pipeline}, warnings}, state),
    do: {{:kept_open, pipeline}, put_save_warnings(state, pipeline, warnings)}

  # A new pipeline saved without closing: the editor opens again on the
  # stored pipeline, in the pipeline's own editing session.
  def message({:pipeline_saved, {:created_open, pipeline}, warnings}, state) do
    state = %{put_save_warnings(state, pipeline, warnings) | dirty: false, close_warning: false}
    {{:created_open, pipeline}, %{state | new_draft: nil}}
  end

  # Saved and closed.
  def message({:pipeline_saved, action, warnings}, _state),
    do: {{:saved, action, warnings}, new_state()}

  # The editor's last save no longer stands for what it holds (a failed
  # save, a discarded draft, *Take theirs*): its warnings go.
  def message(:pipeline_editor_save_warnings_cleared, state),
    do: {:none, %{state | save_warnings: nil}}

  # The open editor discarded its draft and closes: a new pipeline's (its
  # session is gone), or any, from the close warning's Discard and close.
  def message({:pipeline_draft_discarded, message}, _state),
    do: {{:discarded, message}, new_state()}

  # The editor refused an event (logged there) and hands over the message.
  def message({:pipeline_write_refused, message}, state),
    do: {{:notify, :error, message}, state}

  def message({:pipeline_editor_preview, choice}, state) when choice in @preview_choices,
    do: {{:preview, choice}, state}

  # The node the user went into, by its editing id, a step's stored id
  # (an embedded editor's, `FlowParallel`).
  def message({:pipeline_editor_step, step_id}, state) when is_binary(step_id),
    do: {{:step, step_id}, state}

  def message({:version_restored, _resource_id}, state), do: {{:version_restored, true}, state}

  def message({:version_restore_failed, _resource_id}, state),
    do: {{:version_restored, false}, state}

  # Refused in the version history panel (logged there): the editor was
  # opened read-only.
  def message({:version_restore_refused, _resource_id}, state),
    do: {:version_restore_refused, state}

  def message(_other, _state), do: :unhandled

  # The last save's warnings, tagged with the pipeline they are about: a
  # host shows them only while the editor is open on that pipeline. A save
  # without warnings removes them.
  defp put_save_warnings(state, _pipeline, []), do: %{state | save_warnings: nil}

  defp put_save_warnings(state, pipeline, warnings),
    do: %{state | save_warnings: %{pipeline_id: pipeline.id, warnings: warnings}}

  # ---- The footer ------------------------------------------------------------

  @doc """
  The last save's warnings (just above the buttons until the next save),
  Save and Close. Save submits the editor component's form
  (`pipeline-editor-form`, `form_id`) through the `form` attribute; the component
  handles the submit and stays open. Save is hidden for a member who may
  not write and while the editor watches. Close is left out when
  `close_event` is nil (the Workbench's frame has its own).

  The warnings come first in the source and full-width, so a
  flex-row-reverse actions row puts them on a line of their own above the
  buttons; capped and scrolling so a long list never covers the editor.
  """
  attr :id_prefix, :string, default: "pipeline-editor"
  attr :form_id, :string, default: "pipeline-editor-form", doc: "the editor's form's DOM id"
  attr :warnings_id, :string, default: "pipeline-save-warnings"
  attr :warning_id_prefix, :string, default: "pipeline-save-warning"
  attr :warnings, :list, default: nil
  attr :can_save, :boolean, required: true
  attr :dirty, :boolean, default: true, doc: "false turns Save off: nothing to save"
  attr :save_label, :string, default: "Save", doc: "Create for a new pipeline in the flow"
  attr :close_event, :string, default: nil
  attr :target, :any, default: nil

  def save_bar(assigns) do
    ~H"""
    <.callout
      :if={@warnings}
      id={@warnings_id}
      kind={:warning}
      size={:sm}
      class="basis-full max-h-40 overflow-y-auto"
    >
      <:title>{save_warnings_title(@warnings)}</:title>
      <ul class="mt-1 list-disc space-y-0.5 pl-4">
        <li
          :for={{warning, index} <- Enum.with_index(@warnings)}
          id={"#{@warning_id_prefix}-#{index}"}
          data-save-warning
        >
          {warning}
        </li>
      </ul>
    </.callout>
    <button
      :if={@can_save}
      disabled={not @dirty}
      id={"#{@id_prefix}-save"}
      type="submit"
      form={@form_id}
      class="alternera-btn alternera-btn-primary flex gap-2"
    >
      {@save_label}
    </button>
    <button
      :if={@close_event}
      type="button"
      id={"#{@id_prefix}-cancel"}
      phx-click={@close_event}
      phx-target={@target}
      class="alternera-btn alternera-btn-secondary"
    >
      Close
    </button>
    """
  end

  @doc """
  The close question, in place of the footer's buttons. The warning is the
  confirmation: Discard and close asks nothing more. It goes to the editor
  component (`discard_target`), which holds the session; Keep editing
  (`stay_event`) and Close and keep the draft (`keep_event`, a saved
  pipeline only) go to the host (`target`); Save and close submits the
  editor's form with `close=true`. `modal_stack` marks the closing answers
  for the page modal's stack (`data-modal-stack-close`).
  """
  attr :id_prefix, :string, default: "pipeline-editor"
  attr :form_id, :string, default: "pipeline-editor-form", doc: "the editor's form's DOM id"
  attr :saved, :boolean, required: true, doc: "whether the pipeline was ever saved"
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
        <%!-- A pipeline never saved: nothing to keep a draft of. --%>
        <span :if={not @saved}>
          This pipeline is not saved yet. Save it, or discard it.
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
          class="alternera-btn alternera-btn-secondary shrink-0"
        >
          Keep editing
        </button>
        <button
          type="button"
          id={"#{@id_prefix}-close-discard"}
          data-modal-stack-close={@modal_stack}
          phx-click="editing_discard_close"
          phx-target={@discard_target}
          class="alternera-btn alternera-btn-danger-outline shrink-0"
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
          class="alternera-btn alternera-btn-outline shrink-0"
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
          class="alternera-btn alternera-btn-primary shrink-0"
        >
          Save and close
        </button>
      </div>
    </div>
    """
  end
end
