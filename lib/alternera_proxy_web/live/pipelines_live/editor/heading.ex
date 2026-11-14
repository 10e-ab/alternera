defmodule AlterneraProxyWeb.PipelinesLive.Editor.Heading do
  @moduledoc """
  The top of the pipeline editor (`PipelinesLive.Editor`): the sticky
  heading row (`heading/1`) with the title, the Enabled switch, the Flow
  and History buttons, the draft's note and who else is in the draft, and
  the notices under it (`notices/1`): watching another member's draft,
  read-only access, a save error, a pipeline saved outside this editor
  and the variable warnings.

  Function components only: the editor's events go to the editor, whose
  `myself` they take as `myself`.
  """

  use Phoenix.Component

  import AlterneraProxyWeb.Components.Callout, only: [callout: 1]
  import AlterneraProxyWeb.Components.HelpLink, only: [help_link: 1]
  import AlterneraProxyWeb.Components.Icon, only: [icon: 1]

  alias AlterneraProxyWeb.Components.EnabledSwitch
  alias AlterneraProxyWeb.EditingFeedback
  alias AlterneraProxyWeb.PipelinesLive.EditingPresence
  alias AlterneraProxyWeb.PipelinesLive.Editor.Panels
  alias AlterneraProxyWeb.PipelinesLive.Editor.StepFields
  alias AlterneraProxyWeb.PipelinesLive.FlowComponents

  @doc """
  The heading row: the title, the Enabled switch, Flow and History for a
  saved pipeline, the draft's note (or the discard question in its place)
  and the row of who else is in the draft.
  """
  attr :read_only, :boolean, required: true
  attr :pipeline, :map, required: true, doc: "the pipeline as the editor holds it"
  attr :given_pipeline, :map, required: true, doc: "the pipeline as the editor was given it"
  attr :form, Phoenix.HTML.Form, required: true

  attr :preview_exchange_id, :string,
    required: true,
    doc: "the exchange the preview runs on; the Flow link opens the flow on it"

  attr :show_history, :boolean, required: true

  attr :editing, :map,
    required: true,
    doc: "this client's place in the editing session, nil outside one"

  attr :editing_clients, :list, required: true
  attr :editing_dirty, :boolean, required: true

  attr :editing_diverged, :map,
    required: true,
    doc: "who saved the pipeline outside this editor and when, nil while nobody did"

  attr :editing_discard_confirm, :boolean, required: true
  attr :myself, :any, required: true
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  attr :embedded, :boolean,
    default: false,
    doc: "drawn in the flow's Parallel layout, whose tabs hold the flow, History and Tests"

  slot :tools,
    doc: "drawn after the draft's note, before who else is here (the Tests toggle, spec 067)"

  def heading(assigns) do
    ~H"""
    <div id={@dom_prefix <> "pipeline-editor-heading"} class={heading_row_class()}>
      <%!-- An h2: under the page's h1, or beside the Workbench dialog's h2,
           it skips no level. --%>
      <h2 class="text-lg font-bold text-gray-900 dark:text-white">
        {cond do
          @read_only -> "Pipeline"
          @pipeline.id -> "Edit Pipeline"
          true -> "Create New Pipeline"
        end}
        <.help_link topic={:pipeline_editor} />
      </h2>
      <Panels.pipeline_enabled_switch
        form={@form}
        read_only={@read_only}
        dom_prefix={@dom_prefix}
      />
      <%!-- The saved pipeline as a diagram; a draft's unsaved edits are
         not in it. A Workbench tab after this one with the Workbench
         on (`Workbench.PipelineFlowItem`), the flow page without; its
         Preview shows the exchange this editor previews. --%>
      <.link
        :if={@pipeline.id && not @embedded}
        id={@dom_prefix <> "pipeline-editor-flow"}
        navigate={FlowComponents.flow_path(@pipeline.id, @preview_exchange_id)}
        data-workbench-open={FlowComponents.workbench_key(@pipeline.id, @preview_exchange_id)}
        class="alternera-btn alternera-btn-secondary alternera-btn-xs"
        title="The saved pipeline as a flow diagram"
      >
        <.icon name="hero-rectangle-group" class="w-3.5 h-3.5 mr-1" /> Flow
      </.link>
      <%!-- With the Workbench on, the history opens as a tab after this
         one (`Workbench.PipelineHistoryItem`; the hook takes the click
         before `phx-click`); without it, the panel below the editor. --%>
      <%= if @pipeline.id && not @embedded &&
               AlterneraProxy.Licensing.feature_enabled?(:version_history) do %>
        <button
          type="button"
          id={@dom_prefix <> "pipeline-editor-history"}
          phx-click="toggle_history"
          phx-target={@myself}
          data-workbench-open={"pipeline-history:#{@pipeline.id}"}
          class={[
            "alternera-btn alternera-btn-xs",
            if(@show_history, do: "alternera-btn-primary", else: "alternera-btn-secondary")
          ]}
        >
          <.icon name="hero-clock" class="w-3.5 h-3.5 mr-1" /> History
        </button>
      <% end %>
      <%!-- The draft's note, in the heading's line: empty (its
         placeholder) until the draft has changes, so another client's
         first change never moves anything; the discard question
         replaces the note in place. The note and its placeholder sit in
         one element: as two siblings of the columns, their swap (the
         first change, a save) made morphdom move the columns, and a
         moved element loses its scroll position. --%>
      <div id={@dom_prefix <> "editing-draft-line"} class="min-w-0 flex-1">
        <p
          :if={@editing_dirty and is_nil(@editing_diverged) and not @read_only}
          id={@dom_prefix <> "editing-draft-note"}
          class="flex items-center gap-2 min-w-0 text-xs leading-4 text-gray-500 dark:text-gray-400"
        >
          <%= if @editing_discard_confirm do %>
            <span
              id={@dom_prefix <> "editing-discard-question"}
              class="min-w-0 truncate text-gray-800 dark:text-gray-200"
            >
              Your unsaved changes will be lost for everyone in this draft.
            </span>
            <button
              type="button"
              id={@dom_prefix <> "editing-discard-confirm"}
              phx-click="editing_discard"
              phx-target={@myself}
              class="shrink-0 leading-4 font-medium underline text-red-600 hover:text-red-700 dark:text-red-400 dark:hover:text-red-300"
            >
              Yes, discard
            </button>
            <button
              type="button"
              id={@dom_prefix <> "editing-discard-cancel"}
              phx-click="editing_discard_cancel"
              phx-target={@myself}
              class="shrink-0 leading-4 underline text-gray-600 hover:text-gray-800 dark:text-gray-300 dark:hover:text-gray-100"
            >
              Cancel
            </button>
          <% else %>
            <%!-- A pipeline never saved has no stored version to keep a
                       draft against: Save creates it. --%>
            <span :if={is_nil(@given_pipeline.id)} class="min-w-0 truncate">
              Not saved yet: Save creates the pipeline.
            </span>
            <span :if={not is_nil(@given_pipeline.id)} class="min-w-0 truncate">
              Unsaved changes are kept as a draft until you save or discard them.
            </span>
            <button
              type="button"
              id={@dom_prefix <> "editing-discard"}
              phx-click="editing_discard_ask"
              phx-target={@myself}
              class="shrink-0 leading-4 underline text-gray-600 hover:text-red-600 dark:text-gray-300 dark:hover:text-red-400"
            >
              Discard draft
            </button>
          <% end %>
        </p>
        <p
          :if={
            not is_nil(@editing) and not (@editing_dirty and is_nil(@editing_diverged)) and
              not @read_only
          }
          id={@dom_prefix <> "editing-draft-note-space"}
          aria-hidden="true"
          class="invisible text-xs leading-4"
        >
          &nbsp;
        </p>
      </div>
      {render_slot(@tools)}
      <%!-- Who else is here, in the sticky heading so it stays in view
         while the editor scrolls: one row of a fixed height, cut off
         rather than wrapped, so a join or a leave never moves anything.
         The heading stops short of the modal's controls, which float
         over its right end (`alternera_modal`'s `float_header`). --%>
      <div
        :if={@editing}
        id={@dom_prefix <> "editing-presence-row"}
        class="flex h-6 min-w-0 shrink items-center gap-2 overflow-hidden"
      >
        <EditingPresence.header
          id_prefix={@dom_prefix <> "editing"}
          clients={@editing_clients}
          me={@editing.client_id}
        />
      </div>
    </div>
    """
  end

  @doc """
  The notices under the heading: watching, read-only access, the save
  error, the pipeline saved outside this editor (with Take theirs and
  Overwrite, each asked once more) and the variable warnings.
  """
  attr :read_only, :boolean, required: true

  attr :read_only_access, :boolean,
    required: true,
    doc: "the member may only read pipelines, as opposed to watching a draft"

  attr :read_only_note, :string,
    default: nil,
    doc: "why it is read-only, when not the member's role: the host's words"

  attr :editing_watching, :list,
    required: true,
    doc: "the names of who is editing while this client watches, nil while it edits"

  attr :editing_can_start, :boolean, required: true
  attr :editing_diverged, :map, required: true

  attr :editing_confirm, :atom,
    required: true,
    values: [nil, :take_theirs, :overwrite],
    doc: "the resolution asked about once more"

  attr :form_error, :string, required: true
  attr :variable_warnings, :list, required: true
  attr :current_user, :any, required: true
  attr :myself, :any, required: true
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  def notices(assigns) do
    ~H"""
    <.callout
      :if={@editing_watching}
      id={@dom_prefix <> "editing-watching"}
      kind={:info}
      class="mb-4"
    >
      <p :if={not @editing_can_start}>
        {Enum.join(@editing_watching, ", ")} is editing this pipeline. You are watching.
      </p>
      <p :if={@editing_can_start}>Nobody is editing this pipeline now. You are watching.</p>
      <button
        :if={@editing_can_start}
        type="button"
        id={@dom_prefix <> "editing-start-editing"}
        phx-click="editing_start_editing"
        phx-target={@myself}
        class="alternera-btn alternera-btn-primary alternera-btn-sm text-sm mt-2"
      >
        Start editing
      </button>
    </.callout>

    <p
      :if={@read_only_access}
      id={@dom_prefix <> "pipeline-editor-read-only-note"}
      class="text-sm text-gray-600 dark:text-gray-300 mb-4"
    >
      {@read_only_note || "Read-only: changing pipelines needs the tenant admin role."}
    </p>

    <%= if @form_error do %>
      <.callout id={@dom_prefix <> "pipeline-editor-save-error"} kind={:error} class="mb-4">
        {@form_error}
      </.callout>
    <% end %>

    <.callout
      :if={@editing_diverged}
      id={@dom_prefix <> "editing-diverged"}
      kind={:warning}
      class="mb-4"
    >
      <:title>Saved outside this editor</:title>
      <p>
        {EditingFeedback.diverged_saver(@editing_diverged, @current_user)} saved this pipeline
        <span :if={EditingFeedback.own_save?(@editing_diverged, @current_user)}>
          on another page
        </span>
        <span :if={EditingFeedback.saved_at(@editing_diverged[:at], @current_user)}>
          at {EditingFeedback.saved_at(@editing_diverged[:at], @current_user)}
        </span>
        after you started editing. Your changes are not saved yet.
      </p>
      <%!-- One line either way: the question replaces the buttons in
         place, so nothing under the callout moves. --%>
      <div
        :if={not @read_only and is_nil(@editing_confirm)}
        id={@dom_prefix <> "editing-resolve-actions"}
        class="mt-2 flex gap-2"
      >
        <button
          type="button"
          id={@dom_prefix <> "editing-take-theirs"}
          phx-click="editing_confirm_resolve"
          phx-value-choice="take_theirs"
          phx-target={@myself}
          class="px-3 py-1 text-sm font-medium rounded-md bg-gray-200 hover:bg-gray-300 text-gray-800 dark:bg-gray-700 dark:text-gray-200 dark:hover:bg-gray-600"
        >
          Take theirs
        </button>
        <button
          type="button"
          id={@dom_prefix <> "editing-overwrite"}
          phx-click="editing_confirm_resolve"
          phx-value-choice="overwrite"
          phx-target={@myself}
          class="alternera-btn alternera-btn-warning alternera-btn-sm text-sm"
        >
          Overwrite
        </button>
      </div>
      <div
        :if={not @read_only and not is_nil(@editing_confirm)}
        id={@dom_prefix <> "editing-resolve-confirm"}
        class="mt-2 flex items-center gap-2 min-w-0"
      >
        <span
          :if={@editing_confirm == :take_theirs}
          class="min-w-0 truncate text-sm text-gray-800 dark:text-gray-200"
        >
          Your unsaved changes in this draft will be lost.
        </span>
        <span
          :if={@editing_confirm == :overwrite}
          class="min-w-0 truncate text-sm text-gray-800 dark:text-gray-200"
        >
          Your version replaces the one saved {case EditingFeedback.saved_at(
                                                      @editing_diverged[:at],
                                                      @current_user
                                                    ) do
            nil -> "in the meantime"
            time -> "at #{time}"
          end}; theirs stays in History.
        </span>
        <button
          :if={@editing_confirm == :take_theirs}
          type="button"
          id={@dom_prefix <> "editing-take-theirs-confirm"}
          phx-click="editing_take_theirs"
          phx-target={@myself}
          class="shrink-0 px-3 py-1 text-sm font-medium rounded-md bg-gray-200 hover:bg-gray-300 text-gray-800 dark:bg-gray-700 dark:text-gray-200 dark:hover:bg-gray-600"
        >
          Yes, take theirs
        </button>
        <button
          :if={@editing_confirm == :overwrite}
          type="button"
          id={@dom_prefix <> "editing-overwrite-confirm"}
          phx-click="editing_overwrite"
          phx-target={@myself}
          class="alternera-btn alternera-btn-warning alternera-btn-sm text-sm shrink-0"
        >
          Yes, overwrite
        </button>
        <button
          type="button"
          id={@dom_prefix <> "editing-resolve-cancel"}
          phx-click="editing_confirm_resolve"
          phx-value-choice="cancel"
          phx-target={@myself}
          class="shrink-0 px-3 py-1 text-sm font-medium rounded-md text-gray-700 hover:bg-gray-100 dark:text-gray-300 dark:hover:bg-gray-800"
        >
          Cancel
        </button>
      </div>
    </.callout>

    <StepFields.variable_warnings warnings={@variable_warnings} dom_prefix={@dom_prefix} />
    """
  end

  # The editor heading: stays at the top of the modal body while it scrolls.
  # The body has 1rem of top padding (`alternera_modal/1`) and a sticky
  # element stops below a scroll container's padding, so at `top-0` the
  # content scrolled past showed through that band above the heading. The
  # heading therefore sticks 1rem higher (`-1rem`), starts there in the
  # flow (`-mt-4`) and carries the padding itself (`pt-4`, h-10 of content),
  # on the line of the modal's controls, which float over its right end
  # (`float_header`). Its bottom edge turns amber while the Enabled switch
  # is off. `--alternera-editor-top` moves it, and the column and section headers
  # stacked under it, below whatever sticks above the editor: the flow's
  # Parallel mode row (`.alternera-flow[data-layout="parallel"]` in app.css).
  defp heading_row_class,
    do:
      "sticky top-[calc(var(--alternera-editor-top,0px)-1rem)] -mt-4 pt-4 h-14 z-20 mb-2 pr-36 flex items-center gap-3 bg-white dark:bg-gray-800 " <>
        EnabledSwitch.heading_class()
end
