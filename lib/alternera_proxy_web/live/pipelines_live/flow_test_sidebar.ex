defmodule AlterneraProxyWeb.PipelinesLive.FlowTestSidebar do
  @moduledoc """
  The test on the flow: the details column in Tests (`sidebar/1`), which
  holds what the node picked has of the test, drawn by the test editor the
  Workbench's tab draws (`PipelineTestEditor`, with a `section`), read-only
  until the footer's Edit (`FlowTestEditing`); and while it is being edited
  the bar under the flow's toolbar (`bar/1`: the test's name, Unsaved
  changes, Run and Take result as expectations) and, in the footer the
  pipeline's Save and Discard use (`footer/1`, through
  `FlowComponents.edit_actions/1`), Save, Discard and Done, or the question
  about unsaved changes.

  Both are outside the component: their buttons name the component's root
  as their target, and they read the state the component reports.

  The component's messages go to the flow's host as
  `{:flow_test_editor, session, message}`, through
  `{:workbench_item, tab_key, …}` in a Workbench tab (`host_tag`).

  With unsaved changes the `UnsavedGuard` hook asks the browser before the
  page is left: a reload, a closed tab, an ordinary link, and a live
  navigation.
  """

  use AlterneraProxyWeb, :html

  alias AlterneraProxy.Testing.PipelineTestDraft
  alias AlterneraProxyWeb.PipelinesLive.FlowTestEditing
  alias AlterneraProxyWeb.PipelinesLive.FlowTests
  alias AlterneraProxyWeb.PipelinesLive.FlowTestsPanel
  alias AlterneraProxyWeb.Workbench.PipelineTestEditor
  alias AlterneraProxyWeb.Workbench.PipelineTestEditorItem, as: Item
  alias AlterneraProxyWeb.Workbench.PipelineTestEditorView, as: View

  attr :id, :string, required: true, doc: "the flow's DOM id"
  attr :flow, :map, required: true
  attr :target, :any, required: true
  attr :dom_prefix, :string, default: "", doc: "the Workbench pane's prefix"

  def bar(assigns) do
    editing = FlowTestEditing.editing(assigns.flow)

    assigns =
      assign(assigns,
        editing: editing,
        name: title(editing),
        dirty?: Item.dirty?(editing),
        can_take: match?(%{result: %{observed: %{}}}, editing.last_run),
        prefix: prefix(assigns)
      )

    ~H"""
    <div
      id={"#{@id}-test-bar"}
      class="border-b border-gray-200 bg-white dark:border-gray-700 dark:bg-gray-800"
    >
      <div class="flex flex-wrap items-center gap-2 px-3 py-1.5">
        <span
          id={"#{@id}-test-bar-name"}
          class="alternera-pill alternera-pill-amber max-w-full whitespace-normal break-words"
        >
          {if @editing.read_only, do: "Viewing test", else: "Editing test"}: {@name}
        </span>
        <div class="min-w-0 flex-1">
          <View.draft_line
            draft={@editing.draft}
            read_only={@editing.read_only}
            dirty={@dirty?}
            running={@editing.running}
            can_take={@can_take}
            error={@editing.error}
            changed_elsewhere={Map.get(@editing, :changed_elsewhere, false)}
            target={"##{root_id(@id)}"}
            dom_prefix={@prefix}
            class=""
            save_buttons={false}
          />
        </div>
      </div>
      <div
        :if={@dirty?}
        id={"#{@id}-test-bar-unsaved"}
        phx-hook="UnsavedGuard"
        data-message="This test has unsaved changes. Leave and lose them?"
        class="hidden"
      >
      </div>
    </div>
    """
  end

  @doc """
  The test's Save, Discard and Done, in the footer beside the Workbench's
  Close (or the page's bottom bar), where the pipeline's Save and Discard
  are; while closing on unsaved changes, the question in their place. For
  a `flex-row-reverse` bar: the first is drawn rightmost, and the note
  saying why Save cannot save yet, last, leftmost beside it. A test only
  looked at has Done alone.
  """
  attr :id, :string, required: true, doc: "the flow's DOM id"
  attr :flow, :map, required: true
  attr :target, :any, default: nil
  attr :dom_prefix, :string, default: "", doc: "the Workbench pane's prefix"

  def footer(assigns) do
    editing = FlowTestEditing.editing(assigns.flow)

    assigns =
      assign(assigns,
        editing: editing,
        dirty?: Item.dirty?(editing),
        # Nothing to save on a stored test left as it was read; a new one
        # saves as it is.
        savable?: Item.dirty?(editing) or is_nil(editing.test),
        expectations?: PipelineTestDraft.expectations?(editing.draft),
        prefix: prefix(assigns),
        root: "#" <> root_id(assigns.id)
      )

    ~H"""
    <%= if @editing.close_warning do %>
      <div
        id={"#{@id}-test-bar-warning"}
        role="alertdialog"
        class="flex min-w-0 max-w-full flex-wrap items-center justify-end gap-2"
      >
        <p class="flex items-center gap-2 text-sm text-gray-800 dark:text-gray-200">
          <.icon name="hero-exclamation-triangle" class="size-5 shrink-0 text-amber-500" />
          This test has unsaved changes.
        </p>
        <.alternera_button
          id={"#{@id}-test-bar-stay"}
          variant="secondary"
          phx-click="flow_test_edit_stay"
          phx-target={@target}
          class="shrink-0"
        >
          Keep editing
        </.alternera_button>
        <.alternera_button
          id={"#{@id}-test-bar-discard"}
          variant="danger-outline"
          phx-click="flow_test_edit_discard"
          phx-target={@target}
          class="shrink-0"
        >
          Discard and close
        </.alternera_button>
      </div>
    <% else %>
      <.alternera_button
        :if={not @editing.read_only}
        id={@prefix <> "pte-save"}
        phx-click="save"
        phx-target={@root}
        aria-describedby={if(not @expectations?, do: @prefix <> "pte-save-note")}
        disabled={not @savable?}
        class="w-full sm:w-auto"
      >
        Save
      </.alternera_button>
      <.alternera_button
        :if={not @editing.read_only}
        id={@prefix <> "pte-discard"}
        variant="danger-outline"
        phx-click="discard"
        phx-target={@root}
        disabled={not @dirty?}
        class="w-full sm:w-auto"
      >
        Discard
      </.alternera_button>
      <.alternera_button
        id={"#{@id}-test-bar-done"}
        variant="secondary"
        phx-click="flow_test_edit_close"
        phx-target={@target}
        class="w-full sm:w-auto"
      >
        Done
      </.alternera_button>
      <%!-- Last, so drawn leftmost: why Save cannot save yet, beside it. --%>
      <p
        :if={not @editing.read_only and not @expectations?}
        id={@prefix <> "pte-save-note"}
        class="text-xs text-gray-500 dark:text-gray-300 sm:text-right"
      >
        Save needs expectations: run the test, then take its result as expectations.
      </p>
    <% end %>
    """
  end

  attr :id, :string, required: true, doc: "the flow's DOM id"
  attr :flow, :map, required: true
  attr :target, :any, required: true
  attr :current_user, :any, required: true
  attr :host_tag, :string, default: nil, doc: "the Workbench tab's key (nil on the page)"
  attr :dom_prefix, :string, default: "", doc: "the Workbench pane's prefix"

  def sidebar(assigns) do
    shown = FlowTestEditing.shown(assigns.flow)

    assigns =
      assign(assigns,
        editing: %{shown | owner_draft: FlowTestEditing.owner_draft(assigns.flow)},
        view?: FlowTestEditing.editing(assigns.flow) == nil,
        latest_run: FlowTests.shown_run(assigns.flow),
        notify: notify(assigns.host_tag, shown.session),
        section:
          cond do
            FlowTestEditing.layout(assigns.flow) == :text -> %{kind: :text}
            # The Test tab beside a pick (`FlowTests.tabs?/1`).
            FlowTests.test_tab?(assigns.flow) -> %{kind: :test}
            true -> FlowTestEditing.section(assigns.flow)
          end,
        parallel:
          if(FlowTestEditing.layout(assigns.flow) == :parallel,
            do: FlowTestEditing.step_rows(assigns.flow)
          ),
        prefix: prefix(assigns)
      )

    ~H"""
    <.live_component
      module={PipelineTestEditor}
      id={"#{@id}-test-editor-#{@editing.session}"}
      root_id={root_id(@id)}
      key={Item.key(@editing)}
      state={@editing}
      tenant_id={@flow.tenant_id}
      current_user={@current_user}
      dom_prefix={@prefix}
      notify={@notify}
      section={@section}
      parallel={@parallel}
      flow_target={@target}
      fixable?={@view? and FlowTestsPanel.fixable?(@flow, @flow.tests || %{})}
      view?={@view?}
      latest_run={@latest_run}
      flow_exchange={flow_exchange(@flow)}
    >
      <:summary>
        <FlowTestsPanel.test_summary
          id={@id}
          flow={@flow}
          target={@target}
          current_user={@current_user}
        />
      </:summary>
    </.live_component>
    """
  end

  # The flow's id is in the editor's: a flow in the Workbench and the page's
  # under it are two LiveViews in one document, and may show the same test.
  # The exchange the flow previews, already read: assertions can be
  # suggested from it when the test holds nothing yet.
  defp flow_exchange(%{preview: %{exchange: %{} = exchange}}), do: exchange
  defp flow_exchange(_flow), do: nil

  defp prefix(assigns), do: "#{assigns.dom_prefix}#{assigns.id}-"

  defp root_id(id), do: "#{id}-test-editor"

  defp title(%{draft: %{"name" => name}}) when is_binary(name) and name != "", do: name
  defp title(_new), do: "New test"

  defp notify(nil, session) do
    fn message -> send(self(), {:flow_test_editor, session, message}) end
  end

  defp notify(host_tag, session) do
    fn message ->
      send(self(), {:workbench_item, host_tag, {:flow_test_editor, session, message}})
    end
  end
end
