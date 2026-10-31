defmodule AlterneraProxyWeb.PipelinesLive.FlowTestSidebar do
  @moduledoc """
  The test on the flow: the details column in Tests (`sidebar/1`), which
  holds what the node picked has of the test, drawn by the test editor the
  Workbench's tab draws (`PipelineTestEditor`, with a `section`), read-only
  until the footer's Edit (`FlowTestEditing`); and while it is being edited
  the bar under the flow's toolbar (`bar/1`: the test's name, Run, Take
  result as expectations, Discard, Save, Done, and the question about
  unsaved changes).

  The bar is outside the component: its buttons name the component's root
  as their target, and it reads the state the component reports.

  The component's messages go to the flow's host as
  `{:flow_test_editor, session, message}`, through
  `{:workbench_item, tab_key, …}` in a Workbench tab (`host_tag`).

  With unsaved changes the `UnsavedGuard` hook asks the browser before the
  page is left: a reload, a closed tab, an ordinary link, and a live
  navigation.
  """

  use AlterneraProxyWeb, :html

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
          class="alternera-pill alternera-pill-amber max-w-md truncate"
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
            target={"##{root_id(@id)}"}
            dom_prefix={@prefix}
            class=""
          />
        </div>
        <.alternera_button
          :if={not @editing.close_warning}
          id={"#{@id}-test-bar-done"}
          variant="secondary"
          size="sm"
          phx-click="flow_test_edit_close"
          phx-target={@target}
        >
          Done
        </.alternera_button>
      </div>
      <div
        :if={@editing.close_warning}
        id={"#{@id}-test-bar-warning"}
        role="alertdialog"
        class="flex flex-wrap items-center gap-2 border-t border-gray-200 border-l-4 border-l-amber-500 bg-white px-3 py-1.5 dark:border-gray-700 dark:bg-gray-900/60"
      >
        <span class="text-sm text-gray-700 dark:text-gray-200">This test has unsaved changes.</span>
        <button
          type="button"
          id={"#{@id}-test-bar-stay"}
          phx-click="flow_test_edit_stay"
          phx-target={@target}
          class="alternera-btn alternera-btn-secondary alternera-btn-xs"
        >
          Keep editing
        </button>
        <button
          type="button"
          id={"#{@id}-test-bar-discard"}
          phx-click="flow_test_edit_discard"
          phx-target={@target}
          class="alternera-btn alternera-btn-danger alternera-btn-xs"
        >
          Discard and close
        </button>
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
          if(FlowTestEditing.layout(assigns.flow) == :text,
            do: %{kind: :text},
            else: FlowTestEditing.section(assigns.flow)
          ),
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
