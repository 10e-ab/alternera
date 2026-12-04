defmodule AlterneraWeb.PipelinesLive.PipelineSideSections do
  @moduledoc """
  The last sections of a pipeline's settings sidebar, in the flow's
  Pipeline panel (`FlowPipelinePanel`) and in the editor's Details column
  (`Editor.DetailsColumn`, the flow's Parallel and Text layouts): the
  **Triggers** that run the pipeline besides traffic and calls
  (`FlowTriggers`), its **API** section (`ApiSection`, a LiveComponent of
  its own that draws itself with `section_class/0` and `heading_class/0`)
  and its **Possible responses** (`ResponsesList`).

  Each is drawn as the sidebar's Parameters and Context are
  (`Editor.Panels`): a rule above, a heading with its buttons at the right,
  the rows below in full, never cut to a height.
  """

  use AlterneraWeb, :html

  alias AlterneraWeb.PipelinesLive.FlowTriggers
  alias AlterneraWeb.PipelinesLive.ResponsesList
  alias AlterneraWeb.PipelinesLive.TriggersTab
  alias AlterneraWeb.Workbench.TriggerItem

  @doc "A section's frame: the rule above it, as the Parameters panel has."
  @spec section_class() :: String.t()
  def section_class, do: "border-t border-gray-200 pt-4 dark:border-gray-700"

  @doc "A section's heading, as the Parameters panel's."
  @spec heading_class() :: String.t()
  def heading_class, do: "text-sm font-medium text-gray-700 dark:text-gray-300"

  @doc """
  The triggers that run this pipeline: each opens in the Workbench, and
  Schedule and Source open a new one of that kind with this pipeline
  picked.
  """
  attr :prefix, :string,
    required: true,
    doc:
      "put before each DOM id: the section is `<prefix>-triggers`, a row `<prefix>-trigger-<id>`"

  attr :triggers, :list, required: true
  attr :pipeline_id, :string, required: true
  attr :tenant_id, :string, required: true
  attr :can_write, :boolean, default: false

  def triggers_section(assigns) do
    ~H"""
    <section id={"#{@prefix}-triggers"} class={section_class()}>
      <div class="mb-1 flex items-center justify-between gap-2">
        <h3 class={heading_class()}>Triggers</h3>
        <div :if={@can_write} class="flex items-center gap-2">
          <button
            type="button"
            id={"#{@prefix}-triggers-add-schedule"}
            data-workbench-open={TriggerItem.key(@tenant_id, {:new, :schedule, @pipeline_id})}
            title="Run this pipeline on a cron expression, at an interval, or continuously"
            class="alternera-btn alternera-btn-primary alternera-btn-sm"
          >
            <.icon name="hero-plus" class="mr-1 h-3 w-3" /> Schedule
          </button>
          <button
            type="button"
            id={"#{@prefix}-triggers-add-source"}
            data-workbench-open={TriggerItem.key(@tenant_id, {:new, :source, @pipeline_id})}
            title="Run this pipeline once for each message a queue delivers"
            class="alternera-btn alternera-btn-primary alternera-btn-sm"
          >
            <.icon name="hero-plus" class="mr-1 h-3 w-3" /> Source
          </button>
        </div>
      </div>
      <p
        :if={@triggers == []}
        id={"#{@prefix}-triggers-none"}
        class="text-xs text-gray-500 dark:text-gray-300"
      >
        None: runs come only from traffic and calls.
      </p>
      <ul :if={@triggers != []} class="space-y-2 text-xs">
        <li :for={trigger <- @triggers}>
          <button
            type="button"
            id={"#{@prefix}-trigger-#{trigger.id}"}
            data-workbench-open={TriggerItem.key(@tenant_id, trigger.id)}
            title={"Open the trigger #{trigger.name}"}
            class="block w-full text-left"
          >
            <span class="flex items-center gap-2">
              <span class="min-w-0 flex-1 truncate text-blue-600 hover:underline dark:text-blue-400">
                {trigger.name}
              </span>
              <.alternera_badge color={if(trigger.enabled, do: "sky", else: "gray")} class="shrink-0">
                {if trigger.enabled, do: "On", else: "Off"}
              </.alternera_badge>
              <.alternera_badge
                :if={trigger.last_outcome}
                color={TriggersTab.outcome_colour(trigger.last_outcome)}
                class="shrink-0"
                data-outcome={trigger.last_outcome}
              >
                Last: {String.capitalize(trigger.last_outcome)}
              </.alternera_badge>
            </span>
            <span class="block truncate text-gray-500 dark:text-gray-300">
              {TriggersTab.mode_label(trigger.mode)} · {trigger.timing}
            </span>
            <span
              :if={next = FlowTriggers.next_run(trigger)}
              id={"#{@prefix}-trigger-next-#{trigger.id}"}
              class="block truncate text-gray-500 dark:text-gray-300"
            >
              next {next}
            </span>
          </button>
        </li>
      </ul>
    </section>
    """
  end

  @doc """
  What the client may get back for a request this pipeline takes
  (`ResponsesList`): this pipeline's answers first, then each outer
  pipeline's, then the proxy's. A step of this pipeline it names is
  brought into view on a click (`source_attrs`).
  """
  attr :id, :string, required: true, doc: "the list's DOM id; the section's is `<id>-section`"
  attr :summary, :map, required: true
  attr :source_attrs, :any, default: nil, doc: "fn source -> attribute list | nil"

  def responses_section(assigns) do
    ~H"""
    <section id={"#{@id}-section"} class={section_class()}>
      <div class="mb-1 flex items-baseline justify-between gap-2">
        <h3 class={heading_class()}>Possible responses</h3>
        <span class="text-xs text-gray-500 dark:text-gray-300">
          {ResponsesList.detail(@summary)}
        </span>
      </div>
      <ResponsesList.responses_groups
        id={@id}
        summary={@summary}
        source_attrs={@source_attrs}
        class="text-xs"
      />
    </section>
    """
  end
end
