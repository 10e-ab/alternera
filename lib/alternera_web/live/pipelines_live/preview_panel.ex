defmodule AlterneraWeb.PipelinesLive.PreviewPanel do
  @moduledoc """
  The pipeline editor's preview of a pipeline against a recorded exchange:
  the pipeline's linked exchange (`source_exchange_id`) or its last match,
  as `selector/1` (the editor's "Preview against" control) names.

  `load_exchange/3` reads the exchange raw, once per editor session;
  Once the linked exchange is no longer stored, the editor runs the preview
  against the pipeline's copy of it (`linked_exchange_snapshot`, made an
  exchange-shaped map by `Pipelines.ExchangeSnapshot.as_exchange/2`) and
  hands its time to `selector/1` and `panel/1` as `copy_at`: the selector
  then reads "Connected exchange · copy from <time>" and the panel says so in
  place of its View Exchange link, which would lead nowhere.
  `run/4` runs `Alternera.Pipelines.Preview` on the pipeline as the
  editor holds it (saved or not) against it and, once it has run on the
  real values, prepares the result for display with the shared masking code
  (`Preview.mask/2`): the URL's query, the headers and the bodies of both
  sides, before and after, redacted as the tenant's recording stores them
  and masked by the tenant's lists for every viewer, one who may see
  unmasked values too: the preview has no eye of its own, and such a viewer
  reveals a value where the exchange is shown (View Exchange,
  `Components.MaskedValue.peek_button/1`). A masked value a step replaced
  still reads as changed.
  Nothing is sent or written, which is why a member who may only read the
  pipeline can run it too. The exception is a step that reaches outside the
  proxy (the Request step), run from its card in the editor: under its
  row in the step lists (`PipelineExecutionComponents.step_outcomes/1`'s
  `step_state` and `step_controls`) the panel shows, read-only, what the
  step's dry run uses (`PipelineExecutionComponents.output_state_badge/1`:
  dry, output of a run, recorded call, stale, too large to keep) and the
  output saved for it: its status, when and how it was made, a link to the
  call's exchange, why it is stale (the call the step resolves now against
  the one that made it), a note when its writes were too large to keep, and
  a collapsed copy of the call as saved (masked by `Preview.mask/2`).
  `saved_output/1` renders the line, for the card too.

  Between the request side and the response, the upstream call
  (`result.upstream`, `Pipelines.PreviewUpstream`) shows as a node of its
  own, read-only (`upstream_node/1`): the request the steps forward and, as
  one sentence, what the response side runs on (the recorded response, the
  response of a call made from the editor, either stale, or no call because a step answered), with its
  status and time, why it is stale (`upstream_stale_reason/1`) and, for the
  response of a call, a collapsed copy of the call. The editor's Pipeline
  column shows the same block with its buttons. A step that shows in more than one list (a head list and a
  body list) shows it in the first one only.

  `panel/1` renders the header (exchange, View Exchange link, which opens
  the exchange as a Workbench tab when there is one, Refresh button, which
  reads the exchange again) and, once run, the result: the match with each condition, the
  request and response before and after with a per-header diff, the
  directives Configuration steps would set, how a phase's steps ended when
  they did not go on (a Respond step's answer, an error no try caught),
  each node's outcome (the tree, with the branch a choice took and the
  error a try caught, `PipelineExecutionComponents.step_outcomes/1`) and each
  body as the staleness review's line diff (`DiffComponents.colorized_diff/1`
  over `ResponseDiffer.diff_bodies/3`), the full bodies behind a toggle,
  formatted and coloured by `AlterneraDetailsView.body_display/1`. A body
  no body step runs on (`result.passed`) has nothing to diff and is shown
  whole behind a Show body toggle. The diffs and the body views are
  `Components.BeforeAfterComponents`, shared with the Pipeline Executions
  modal's Changes view. A body step's row carries the editor
  card's streams / holds the body cue (`streaming`,
  `PipelineExecutionComponents.streaming_cue/1`); the preview itself always
  holds the body, which the streams cue's title says.

  Each part is a collapsible section (each body a section of its own inside
  its side's), and a collapsed section sums up in its heading what happened
  inside: what changed and how many steps ended in each outcome.
  """
  use Phoenix.Component
  import AlterneraWeb.Components.ActionsMenu, only: [actions_menu: 1]
  import AlterneraWeb.Components.Duration, only: [duration_text: 1]

  require Logger

  import AlterneraWeb.Components.Icon, only: [icon: 1]
  import AlterneraWeb.Components.Callout, only: [callout: 1]
  alias AlterneraWeb.Components.Callout
  alias AlterneraWeb.CoreComponents
  alias AlterneraWeb.PipelinesLive.FlowComponents

  alias Alternera.Pipelines.BodySample
  alias Alternera.Pipelines.ExchangeSnapshot
  alias Alternera.Pipelines.Preview
  alias Alternera.Settings.Defaults
  alias AlterneraWeb.Components.AlterneraDetailsView
  alias AlterneraWeb.Components.BeforeAfterComponents
  alias AlterneraWeb.Components.EditorFind
  alias AlterneraWeb.Components.PipelineExecutionComponents
  alias AlterneraWeb.PipelinesLive.LastMatch
  alias Phoenix.LiveView.JS

  @type state :: nil | {:ok, map()} | :gone | :error

  @typedoc "The exchange a preview runs against, as `load_exchange/3` answers."
  @type exchange_state :: {:ok, struct()} | :gone | :error

  @doc """
  Reads exchange `exchange_id` raw, as `user` in `tenant_id`. Answers
  `{:ok, exchange}`, `:gone` when the exchange is no longer stored, or
  `:error` when it could not be read. The editor reads it once per session
  and hands it to every `run/4`; the values it holds are masked at run
  time, never stored masked.
  """
  @spec load_exchange(String.t(), term(), String.t()) :: exchange_state()
  def load_exchange(exchange_id, user, tenant_id),
    do: Preview.load_exchange(exchange_id, user, tenant_id)

  @doc """
  Previews `pipeline` (the map `Preview.run/3` takes) against the exchange
  `load_exchange/3` answered, masked for `user` in `tenant_id`. Answers
  `{:ok, result}` with the masked result plus the `:host_pattern` it ran
  with, `:error` when the preview failed, and passes `:gone` and `:error`
  from the load through. `opts` go to `Preview.run/3` (the editor's
  `:sample`), but `:marks`, the recorded steps' header marks
  (`PreviewInputs`' `marks`), which go to `Preview.mask/3`.
  """
  @spec run(map(), exchange_state(), term(), String.t(), keyword()) :: state()
  def run(pipeline, exchange_state, user, tenant_id, opts \\ [])

  def run(pipeline, {:ok, exchange}, user, tenant_id, opts),
    do: preview(pipeline, exchange, user, tenant_id, opts)

  def run(_pipeline, state, _user, _tenant_id, _opts) when state in [:gone, :error], do: state

  # A preview that raises must not take the editor, and its unsaved work,
  # down with it.
  defp preview(pipeline, exchange, _user, tenant_id, opts) do
    {marks, opts} = Keyword.pop(opts, :marks, %{})

    result =
      pipeline
      |> Preview.run(exchange, opts)
      # Masked for every viewer (the moduledoc says why).
      |> Preview.mask(tenant_id, marks)

    {:ok, Map.put(result, :host_pattern, Map.get(pipeline, :host_pattern))}
  rescue
    error ->
      Logger.error(
        "Pipeline preview failed for exchange #{exchange.id}: " <>
          Exception.format(:error, error, __STACKTRACE__)
      )

      :error
  end

  # «A», «A» and «B», «A», «B» and «C»: the names the note lists.
  defp draft_names(names) do
    quoted = Enum.map(names, &("«" <> &1 <> "»"))

    case Enum.split(quoted, -1) do
      {[], [one]} -> one
      {rest, [last]} -> Enum.join(rest, ", ") <> " and " <> last
    end
  end

  @doc """
  "Preview against": one segment per exchange the preview can run against,
  `%{kind: :opened | :selected | :source | :last, exchange_id: id, at: DateTime.t() | nil}`
  (a linked-exchange option with `disabled: true` and no id when nothing is
  linked: greyed, not clickable, labelled "Connected exchange · none"),
  the exchange the editor was opened from and the linked exchange with their
  time in the viewer's timezone, the last match with how long ago it ran.
  Only the active option shows that; each has the full time as its tooltip. A click sends `set_preview_source` with
  `source` ("opened", "selected", "source" or "last") to `target`. With a
  last-match option, a ↻ after the group (`pipeline-preview-last-refresh`)
  sends `refresh_last_match` to `target`, which reads the last match again
  (every caller, the editor and the flow, handles it).
  """
  attr :options, :list, required: true
  attr :selected, :atom, default: nil

  attr :copy_at, :any,
    default: nil,
    doc: "when the preview runs against the copy of the linked exchange, its time"

  attr :current_user, :any, required: true
  attr :target, :any, required: true
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  def selector(assigns) do
    ~H"""
    <div
      :if={@options != []}
      id={@dom_prefix <> "pipeline-preview-selector"}
      class="flex flex-wrap items-center gap-2 text-xs"
    >
      <span class="font-medium text-gray-700 dark:text-gray-300">Preview against:</span>
      <div
        role="group"
        aria-label="Preview against"
        class="alternera-segmented"
      >
        <button
          :for={option <- @options}
          type="button"
          id={"#{@dom_prefix}pipeline-preview-option-#{option.kind}"}
          phx-click={if(!disabled?(option), do: "set_preview_source")}
          phx-value-source={option.kind}
          phx-target={@target}
          disabled={disabled?(option)}
          aria-pressed={to_string(option.kind == @selected and not disabled?(option))}
          data-exchange-id={option.exchange_id}
          title={option_title(option, @current_user)}
          class="alternera-segment"
        >
          {shown_label(option, option.kind == @selected, @copy_at, @current_user)}
        </button>
      </div>
      <button
        :if={Enum.any?(@options, &(&1.kind == :last))}
        type="button"
        id={@dom_prefix <> "pipeline-preview-last-refresh"}
        phx-click="refresh_last_match"
        phx-target={@target}
        title="Look up the last match again"
        aria-label="Look up the last match again"
        class="alternera-icon-btn -ml-1"
      >
        <.icon name="hero-arrow-path" class="w-3.5 h-3.5" />
      </button>
    </div>
    """
  end

  @doc """
  `selector/1` as a menu, for the flow's status line: the button names the
  exchange in use, the menu the others, with the same ids and events. The
  last entry looks the last match up again.
  """
  attr :options, :list, required: true
  attr :selected, :atom, default: nil
  attr :copy_at, :any, default: nil, doc: "as `selector/1`'s"
  attr :current_user, :any, required: true
  attr :target, :any, required: true
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  def menu(assigns) do
    assigns =
      assign(assigns,
        chosen: Enum.find(assigns.options, &(&1.kind == assigns.selected and not disabled?(&1)))
      )

    ~H"""
    <.actions_menu
      :if={@options != []}
      id={@dom_prefix <> "pipeline-preview-selector"}
      palette_scope="Preview against"
      class="relative min-w-0"
      width="left-0 right-auto w-80 max-w-[90vw]"
      trigger_class="alternera-btn alternera-btn-outline alternera-btn-xs max-w-full"
      trigger_title="The exchange the preview runs against"
    >
      <:trigger>
        <span class="min-w-0 truncate">
          Preview: {if @chosen,
            do: option_label(@chosen, @copy_at, @current_user),
            else: "no exchange"}
        </span>
        <.icon name="hero-chevron-down" class="ml-1 h-3.5 w-3.5 shrink-0" />
      </:trigger>
      <:group>
        <button
          :for={option <- @options}
          type="button"
          id={"#{@dom_prefix}pipeline-preview-option-#{option.kind}"}
          phx-click={if(!disabled?(option), do: "set_preview_source")}
          phx-value-source={option.kind}
          phx-target={@target}
          disabled={disabled?(option)}
          aria-pressed={to_string(option == @chosen)}
          data-exchange-id={option.exchange_id}
          title={option_title(option, @current_user)}
          class="alternera-menu-item disabled:cursor-not-allowed disabled:opacity-60"
        >
          <span class="min-w-0 flex-1">{option_label(option, @copy_at, @current_user)}</span>
          <.icon :if={option == @chosen} name="hero-check" class="ml-2 h-4 w-4 shrink-0" />
        </button>
      </:group>
      <:group :if={Enum.any?(@options, &(&1.kind == :last))}>
        <button
          type="button"
          id={@dom_prefix <> "pipeline-preview-last-refresh"}
          phx-click="refresh_last_match"
          phx-target={@target}
          class="alternera-menu-item"
        >
          <.icon name="hero-arrow-path" class="mr-2 h-4 w-4 shrink-0" /> Look up the last match again
        </button>
      </:group>
    </.actions_menu>
    """
  end

  defp disabled?(option), do: Map.get(option, :disabled, false)

  defp option_title(%{disabled: true, kind: :source}, _user),
    do: "No exchange connected: connect one in the Connected Exchange box, or from Executions"

  defp option_title(%{at: %DateTime{} = at}, user), do: LastMatch.absolute_time(at, user)
  defp option_title(_option, _user), do: nil

  # Only the active option carries its time; the others have it as a tooltip.
  defp shown_label(option, true, copy_at, user), do: option_label(option, copy_at, user)

  defp shown_label(option, false, copy_at, user) do
    label = option_label(option, copy_at, user)
    if disabled?(option), do: label, else: label |> String.split(" · ") |> hd()
  end

  defp option_label(%{kind: :opened, selection?: true} = option, copy_at, user),
    do: option_label(%{option | kind: :selected}, copy_at, user)

  defp option_label(%{kind: :source, disabled: true}, _copy_at, _user),
    do: "Connected exchange · none"

  defp option_label(%{kind: :selected, at: nil}, _copy_at, _user), do: "Selected execution"

  defp option_label(%{kind: :selected, at: at}, _copy_at, user),
    do: "Selected execution · #{LastMatch.absolute_time(at, user)}"

  defp option_label(%{kind: :opened, at: nil}, _copy_at, _user), do: "Linked exchange"

  defp option_label(%{kind: :opened, at: at}, _copy_at, user),
    do: "Linked exchange · #{LastMatch.absolute_time(at, user)}"

  defp option_label(%{kind: :source}, %DateTime{} = copy_at, user),
    do: "Connected exchange · copy from #{LastMatch.absolute_time(copy_at, user)}"

  defp option_label(%{kind: :source, at: nil}, _copy_at, _user), do: "Connected exchange"

  defp option_label(%{kind: :source, at: at}, _copy_at, user),
    do: "Connected exchange · #{LastMatch.absolute_time(at, user)}"

  # A private pipeline's last: the last call into it (no request matches it).
  defp option_label(%{kind: :last, call?: true, at: at}, _copy_at, _user),
    do: "Last call · #{LastMatch.relative_time(at)}"

  defp option_label(%{kind: :last, at: at}, _copy_at, _user),
    do: "Last match · #{LastMatch.relative_time(at)}"

  @doc "The preview panel."
  attr :exchange_id, :string, required: true
  attr :preview, :any, required: true, doc: "`t:state/0`"

  attr :copy_at, :any,
    default: nil,
    doc: "when the preview runs against the copy of the linked exchange, its time"

  attr :current_user, :any, default: nil

  attr :descriptions, :map,
    default: %{},
    doc: "step id => the step's description, shown under the step in the step lists"

  attr :client_names, :map,
    default: %{},
    doc: "client id => display name, for a Request step's \"would call … as …\""

  attr :streaming, :map,
    default: %{},
    doc:
      "step id => whether the body step streams on live traffic (`true`) or holds its body (`{:holds, reason}`), for the cue on its row"

  attr :target, :any, required: true

  attr :recorded_at, :any,
    default: nil,
    doc: "when the previewed exchange was recorded, for the upstream node's recorded response"

  attr :recorded_by, :atom,
    default: nil,
    doc:
      "who made the previewed exchange's recorded response when it is not the upstream's (`recorded_by/1`), for the upstream node's line"

  attr :updating, :boolean,
    default: false,
    doc: "a preview runs in the background: the indicator shows and the last result dims"

  attr :failed, :boolean,
    default: false,
    doc: "the last background preview failed: the result shown is the one before it"

  attr :sampling, :map,
    default: nil,
    doc:
      "the editor session's sampling settings (`%{enabled, max_items, max_kb}`), for a response over the sampling size; nil hides the control"

  attr :full_body, :boolean,
    default: false,
    doc: "the result shown ran on the full body although sampling is on"

  attr :inputs, :map,
    default: nil,
    doc:
      "the variables other pipelines gave this one on the exchange, as `inputs/1` lists them (`%{rows, ran?}`); nil or no rows hides the block. Its `recorded`, what the exchange ended with on the recording, goes to the Outputs block (`outputs/1`)"

  attr :called_drafts, :list,
    default: [],
    doc:
      "the names of the called pipelines whose unsaved drafts the preview runs (the editors open beside it in the Workbench)"

  attr :request_drafts, :list,
    default: [],
    doc: "the names of the pipelines the request also drafts, when this is a request's draft"

  attr :wrapper_drafts, :list,
    default: [],
    doc:
      "the names of the pipelines around this one whose unsaved drafts the way out runs (the editors open beside it in the Workbench)"

  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  attr :can_save_test, :boolean,
    default: false,
    doc:
      "offer Save as pipeline test on the exchange (spec 067): a saved pipeline, a stored exchange and a viewer who may create tests"

  def panel(assigns) do
    assigns =
      assign(assigns, :viewer, %{
        current_user: assigns.current_user,
        # The recorded response's exchange, for the upstream node's link:
        # none when the preview runs on the copy of a deleted exchange.
        exchange_id: if(is_nil(assigns.copy_at), do: assigns.exchange_id),
        recorded_at: assigns.recorded_at,
        # Who made the recorded response (`recorded_by/1`), for the upstream
        # node's line.
        recorded_by: assigns.recorded_by,
        # The editor that renders the panel: the sampled body's "Run on
        # the full body" goes to it.
        target: assigns.target,
        # The sampling control, drawn in Response body.
        sampling: assigns.sampling
      })

    ~H"""
    <%!-- data-place-private: a recorded exchange and what the pipeline makes
         of it (assets/js/assistant_place.js). --%>
    <section
      id={@dom_prefix <> "pipeline-preview"}
      data-place-private
      class="min-w-0 overflow-x-auto p-4 rounded-md border border-gray-200 dark:border-gray-700 bg-gray-50 dark:bg-gray-900/40"
    >
      <div class="flex flex-wrap items-center justify-between gap-2">
        <div class="min-w-0">
          <h3 class="text-sm font-medium text-gray-700 dark:text-gray-300">
            Preview against the recorded exchange
          </h3>
          <p
            :if={match?({:ok, _}, @preview)}
            id={@dom_prefix <> "pipeline-preview-exchange"}
            class="mt-1 text-xs font-mono text-gray-600 dark:text-gray-300 break-all"
          >
            {elem(@preview, 1).request.before.method} {elem(@preview, 1).request.before.url}
          </p>
        </div>
        <div class="flex items-center gap-2">
          <span
            :if={@updating}
            id={@dom_prefix <> "pipeline-preview-updating"}
            role="status"
            class="inline-flex items-center text-xs text-gray-500 dark:text-gray-300"
          >
            <.icon name="hero-arrow-path" class="w-3.5 h-3.5 mr-1 animate-spin" /> Updating…
          </span>
          <.link
            :if={is_nil(@copy_at)}
            id={@dom_prefix <> "pipeline-preview-view-exchange"}
            navigate={"/search?exchange_id=#{@exchange_id}"}
            data-workbench-open={"exchange:#{@exchange_id}"}
            class="alternera-btn alternera-btn-outline alternera-btn-xs"
          >
            <.icon name="hero-arrow-top-right-on-square" class="w-3.5 h-3.5 mr-1" /> View Exchange
          </.link>
          <%!-- The test belongs to the pipeline being edited (FR-013). --%>
          <button
            :if={@can_save_test}
            type="button"
            id={@dom_prefix <> "pipeline-preview-save-test"}
            phx-click="save_pipeline_test"
            phx-target={@target}
            title="Save this exchange as a test of this pipeline"
            class="alternera-btn alternera-btn-outline alternera-btn-xs"
          >
            <.icon name="hero-check-badge" class="w-3.5 h-3.5 mr-1" /> Save as pipeline test
          </button>
          <button
            type="button"
            id={@dom_prefix <> "pipeline-preview-run"}
            phx-click="run_preview"
            phx-target={@target}
            title="Read the exchange again and re-run the preview"
            class="alternera-btn alternera-btn-secondary alternera-btn-xs py-1"
          >
            <.icon name="hero-arrow-path" class="w-3.5 h-3.5 mr-1 phx-click-loading:animate-spin" />
            Refresh
          </button>
        </div>
      </div>

      <p class="mt-2 text-xs text-gray-500 dark:text-gray-300">
        Runs this pipeline as it stands in the editor, saved or not, against the exchange as it was before any pipeline changed it, and again after every change. Nothing is sent or stored, except when you run a step that reaches outside or call the upstream: that call is sent, and its output is kept for later previews.
      </p>

      <p
        :if={@called_drafts != []}
        id={@dom_prefix <> "pipeline-preview-called-drafts"}
        role="note"
        class="mt-2 flex items-start gap-1.5 text-xs text-gray-700 dark:text-gray-200"
      >
        <.icon name="hero-pencil-square" class="mt-px h-4 w-4 shrink-0" />
        <span>
          Calls the unsaved draft of {draft_names(@called_drafts)}, open beside this one in the Workbench. Everywhere else, and once that editor closes, the saved version runs.
        </span>
      </p>

      <p
        :if={@request_drafts != []}
        id={@dom_prefix <> "pipeline-preview-request-drafts"}
        role="note"
        class="mt-2 flex items-start gap-1.5 text-xs text-gray-700 dark:text-gray-200"
      >
        <.icon name="hero-pencil-square" class="mt-px h-4 w-4 shrink-0" />
        <span>
          Uses the request's drafts of {draft_names(@request_drafts)} where they run, as last saved.
        </span>
      </p>

      <p
        :if={@wrapper_drafts != []}
        id={@dom_prefix <> "pipeline-preview-wrapper-drafts"}
        role="note"
        class="mt-2 flex items-start gap-1.5 text-xs text-gray-700 dark:text-gray-200"
      >
        <.icon name="hero-pencil-square" class="mt-px h-4 w-4 shrink-0" />
        <span>
          Runs the unsaved draft of {draft_names(@wrapper_drafts)} around this one, open beside it in the Workbench. Everywhere else, and once that editor closes, the saved version runs.
        </span>
      </p>

      <p
        :if={@copy_at}
        id={@dom_prefix <> "pipeline-preview-copy"}
        class="mt-2 text-xs text-gray-600 dark:text-gray-300"
      >
        The linked exchange is no longer stored; this runs against the copy the pipeline kept of it on {LastMatch.absolute_time(
          @copy_at,
          @current_user
        )}.
      </p>

      <p
        :if={@preview == :gone}
        id={@dom_prefix <> "pipeline-preview-gone"}
        class="mt-3 text-sm text-gray-600 dark:text-gray-300"
      >
        This exchange is no longer stored.
      </p>

      <p
        :if={@preview == :error}
        id={@dom_prefix <> "pipeline-preview-error"}
        role="alert"
        class="mt-3 text-sm text-red-600 dark:text-red-400"
      >
        Could not read the exchange.
      </p>

      <p
        :if={@full_body}
        id={@dom_prefix <> "pipeline-preview-full-body"}
        role="status"
        class="mt-2 text-xs text-gray-600 dark:text-gray-300"
      >
        Ran on the full body. Your next change previews on a sample again.
      </p>

      <p
        :if={@failed}
        id={@dom_prefix <> "pipeline-preview-update-failed"}
        role="alert"
        class="mt-3 text-sm text-red-600 dark:text-red-400"
      >
        The preview could not be updated; the one shown is from before your last change.
      </p>

      <.inputs
        :if={
          @inputs &&
            (@inputs.rows != [] or Map.get(@inputs, :parameters) != nil or
               Map.get(@inputs, :context) != nil or Map.get(@inputs, :way_in, []) != [])
        }
        inputs={@inputs}
        target={@target}
        exchange_id={@viewer.exchange_id}
        dom_prefix={@dom_prefix}
      />

      <div class={[@updating && "opacity-60 transition-opacity"]}>
        <.result
          :if={match?({:ok, _}, @preview)}
          result={elem(@preview, 1)}
          descriptions={@descriptions}
          client_names={@client_names}
          streaming={@streaming}
          viewer={@viewer}
          recorded={@inputs && Map.get(@inputs, :recorded)}
          dom_prefix={@dom_prefix}
        />
      </div>
    </section>
    """
  end

  @doc """
  The variables other pipelines gave this one on the previewed exchange
  (`Pipelines.PreviewInputs`), which the preview runs with since it runs
  this pipeline alone: those it began with (At the start) and those the
  pipelines inside its Continue added or changed (From the inner
  pipelines, put in before After), with the values they wrote to its
  inner parameters, each as `outer.<name>` (row id
  `…-outer-<name>`). A value recorded
  whole and shown unmasked can be typed over, for this editor session only: a string as
  text, anything else as JSON; text that is not JSON is marked and the
  recorded value runs. A masked value runs as recorded and cannot be typed
  over; one the recording redacted or cut short is listed and not used.
  `preview_inputs_change` and `preview_inputs_reset` go to `target`.

  For a pipeline another calls (spec 059 FR-009), `parameters` is the
  Parameters group (`#pipeline-preview-parameters`): a field per parameter
  (`inputs[call][<name>]`), started from what a recorded call passed or
  the default, and "Run as a call" (`inputs[as_call]`), which has the
  preview bind them as a call does. An empty field passes nothing.

  `context` is the Context group (`#pipeline-preview-context`, spec 063):
  the context the pipelines around this one would have written, a name
  and a value per row (`inputs[context][<index>][name|value]`,
  `pipeline-preview-context-<index>-name|value`), passed to the run as
  `inputs.context`; **Add** (`preview_context_add`) and a row's remove
  (`preview_context_remove`) go to `target`. An empty value passes
  nothing.
  """
  attr :inputs, :map,
    required: true,
    doc:
      "`%{rows, ran?, parameters, context}`; `parameters` nil or `%{as_call?, locked?, rows}` (`locked?`: a private pipeline, always run as a call), `context` nil or `%{rows, edited?}`"

  attr :target, :any, required: true
  attr :exchange_id, :string, default: nil, doc: "the previewed exchange, for the wrappers' Edit"
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  def inputs(assigns) do
    parameters = Map.get(assigns.inputs, :parameters)
    parameter_rows = if parameters, do: parameters.rows, else: []
    context = Map.get(assigns.inputs, :context)
    context_rows = if context, do: context.rows, else: []

    assigns =
      assigns
      |> assign(:groups, Enum.group_by(assigns.inputs.rows, & &1.group))
      |> assign(:parameters, parameters)
      |> assign(:context, context)
      |> assign(
        :count,
        length(assigns.inputs.rows) + length(parameter_rows) + length(context_rows)
      )
      |> assign(
        :pipelines,
        assigns.inputs.rows
        |> Enum.map(&Map.get(&1, :by))
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq()
      )
      |> assign(
        :edited?,
        Enum.any?(assigns.inputs.rows ++ parameter_rows, & &1.edited?) or
          (context != nil and Map.get(context, :edited?, false))
      )
      |> assign(:way_in, Map.get(assigns.inputs, :way_in, []))
      |> assign(:scope, Map.get(assigns.inputs, :scope))

    ~H"""
    <details
      id={@dom_prefix <> "pipeline-preview-inputs"}
      open
      phx-mounted={JS.ignore_attributes(["open"])}
      class="mt-3 rounded-md border border-gray-200 dark:border-gray-700 bg-white dark:bg-gray-900/60 p-3"
    >
      <summary class="cursor-pointer select-none text-sm font-medium text-gray-700 dark:text-gray-300">
        Inputs from other pipelines
        <span class="ml-1 text-xs font-normal text-gray-500 dark:text-gray-400">
          ({inputs_count(@count, @pipelines)})
        </span>
      </summary>
      <p :if={@inputs.rows != []} class="mt-2 text-xs text-gray-600 dark:text-gray-300">
        What the pipelines around this one hand it on this exchange{if(
          @inputs.ran?,
          do: "",
          else: " (it did not run on it: placed by its priority)"
        )}. The preview runs this pipeline alone, with these; changes are for this preview only.
      </p>
      <.form
        for={%{}}
        as={:inputs}
        id={@dom_prefix <> "pipeline-preview-inputs-form"}
        phx-change="preview_inputs_change"
        phx-target={@target}
        class="mt-2"
      >
        <.section
          :if={@inputs.rows != [] or @parameters != nil or @context != nil}
          id={@dom_prefix <> "pipeline-preview-inputs-values"}
          title="Values"
          remember="inputs_values"
        >
          <:summary>
            <span class="text-xs text-gray-500 dark:text-gray-300">{@count}</span>
          </:summary>
          <div
            :for={{group, title, note} <- input_groups()}
            :if={Map.has_key?(@groups, group)}
            id={"#{@dom_prefix}pipeline-preview-inputs-#{group}"}
          >
            <h3 class="text-xs font-semibold uppercase tracking-wide text-gray-600 dark:text-gray-300">
              {title}
            </h3>
            <p class="text-xs text-gray-500 dark:text-gray-400">{note}</p>
            <div class="mt-1 space-y-1">
              <div
                :for={row <- Map.fetch!(@groups, group)}
                id={"#{@dom_prefix}pipeline-preview-input-#{group}-#{input_dom_name(row.name)}"}
                data-input-state={row.state}
                data-edited={to_string(row.edited?)}
                class="grid grid-cols-[minmax(0,10rem)_1fr] gap-2 items-start"
              >
                <label
                  for={"#{@dom_prefix}pipeline-preview-input-#{group}-#{input_dom_name(row.name)}-value"}
                  class="pt-1 font-mono text-xs text-gray-700 dark:text-gray-300 break-all"
                >
                  {row.name}
                  <span
                    :if={Map.get(row, :by)}
                    data-by={row.by}
                    class="block font-sans text-[10px] text-gray-500 dark:text-gray-400"
                  >
                    set by {row.by}
                  </span>
                </label>
                <div class="min-w-0">
                  <input
                    :if={row.editable?}
                    type="text"
                    id={"#{@dom_prefix}pipeline-preview-input-#{group}-#{input_dom_name(row.name)}-value"}
                    name={"inputs[#{group}][#{row.name}]"}
                    value={row.text}
                    phx-debounce="500"
                    aria-invalid={to_string(row.invalid?)}
                    class={[
                      "alternera-input-xs w-full font-mono",
                      row.invalid? && "alternera-input-error",
                      row.edited? && "ring-1 ring-blue-400"
                    ]}
                  />
                  <p
                    :if={not row.editable?}
                    id={"#{@dom_prefix}pipeline-preview-input-#{group}-#{input_dom_name(row.name)}-value"}
                    class="px-2 py-1 font-mono text-xs text-gray-600 dark:text-gray-300 break-all"
                  >
                    {row.text}
                  </p>
                  <p
                    :if={note = input_note(row)}
                    class={[
                      "text-xs",
                      if(row.invalid?,
                        do: "text-red-600 dark:text-red-400",
                        else: "text-gray-500 dark:text-gray-400"
                      )
                    ]}
                  >
                    {note}
                  </p>
                </div>
              </div>
            </div>
          </div>
          <.parameters :if={@parameters} parameters={@parameters} dom_prefix={@dom_prefix} />
          <.context_values
            :if={@context}
            context={@context}
            target={@target}
            dom_prefix={@dom_prefix}
          />
          <button
            :if={@edited?}
            type="button"
            id={@dom_prefix <> "pipeline-preview-inputs-reset"}
            phx-click="preview_inputs_reset"
            phx-target={@target}
            class="alternera-btn alternera-btn-secondary alternera-btn-xs py-1"
          >
            Reset to the recorded values
          </button>
        </.section>
      </.form>
      <.section
        :if={@way_in != []}
        id={@dom_prefix <> "pipeline-preview-way-in-section"}
        title="On the way in"
        remember="way_in"
      >
        <:summary>
          <PipelineExecutionComponents.outcome_counts
            id={@dom_prefix <> "pipeline-preview-way-in-section-counts"}
            steps={Enum.flat_map(@way_in, & &1.steps)}
          />
        </:summary>
        <div id={@dom_prefix <> "pipeline-preview-way-in"} class="space-y-2">
          <p class="text-xs text-gray-500 dark:text-gray-400">
            The pipelines outside this one ran their request side before it, from the outermost inward. As recorded on this exchange, with the versions that ran then.
          </p>
          <div class="space-y-1">
            <div :for={pipeline <- @way_in} class="relative">
              <details
                id={"#{@dom_prefix}pipeline-preview-way-in-#{pipeline.id}"}
                phx-mounted={JS.ignore_attributes(["open"])}
                class="rounded border border-gray-200 dark:border-gray-700 px-2 py-1"
              >
                <summary class="cursor-pointer select-none pr-14 text-xs text-gray-700 dark:text-gray-300">
                  <span class="font-semibold">{pipeline.name || pipeline.id}</span>
                  <PipelineExecutionComponents.outcome_counts
                    id={"#{@dom_prefix}pipeline-preview-way-in-#{pipeline.id}-counts"}
                    steps={pipeline.steps}
                  />
                  <span class="ml-1 font-mono text-gray-500 dark:text-gray-400">
                    {step_names(pipeline.steps)}
                  </span>
                </summary>
                <div class="mt-2 space-y-1">
                  <p :if={pipeline.steps == []} class="text-xs text-gray-500 dark:text-gray-400">
                    No request step ran.
                  </p>
                  <PipelineExecutionComponents.step_outcomes
                    :if={pipeline.steps != []}
                    id={"#{@dom_prefix}pipeline-preview-way-in-#{pipeline.id}-steps"}
                    steps={pipeline.steps}
                    vars_scope={@scope}
                    controls_for={[]}
                  />
                </div>
              </details>
              <%!-- The wrapper's flow, previewing this exchange: a Workbench
                   tab after this one. Beside
                   the summary, not in it: a control in a summary is not
                   reachable as itself by a screen reader. --%>
              <.link
                navigate={FlowComponents.flow_path(to_string(pipeline.id), @exchange_id)}
                data-workbench-open={
                  FlowComponents.workbench_key(to_string(pipeline.id), @exchange_id)
                }
                id={"#{@dom_prefix}pipeline-preview-way-in-#{pipeline.id}-open"}
                title="Open the pipeline's flow"
                aria-label={"Edit #{pipeline.name || pipeline.id} in its flow"}
                class="absolute right-2 top-1 inline-flex items-center gap-1 text-xs font-medium text-blue-600 hover:text-blue-700 dark:text-blue-400 dark:hover:text-blue-300"
              >
                <.icon name="hero-pencil" class="h-3.5 w-3.5" /> Edit
              </.link>
            </div>
          </div>
        </div>
      </.section>
    </details>
    """
  end

  # The Parameters group of `inputs/1`, inside its form.
  attr :parameters, :map, required: true
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  defp parameters(assigns) do
    ~H"""
    <div id={@dom_prefix <> "pipeline-preview-parameters"}>
      <div class="flex flex-wrap items-center justify-between gap-2">
        <h3 class="text-xs font-semibold uppercase tracking-wide text-gray-600 dark:text-gray-300">
          Parameters
        </h3>
        <label
          for={@dom_prefix <> "pipeline-preview-as-call"}
          class="inline-flex items-center gap-1.5 text-xs text-gray-700 dark:text-gray-300"
        >
          <input type="hidden" name="inputs[as_call]" value="false" />
          <input
            type="checkbox"
            class="alternera-check"
            id={@dom_prefix <> "pipeline-preview-as-call"}
            name="inputs[as_call]"
            value="true"
            checked={@parameters.as_call?}
            disabled={Map.get(@parameters, :locked?, false)}
            title={
              if(Map.get(@parameters, :locked?, false),
                do: "A private pipeline runs only as a call"
              )
            }
            class="alternera-check"
          /> Run as a call
        </label>
      </div>
      <p class="text-xs text-gray-500 dark:text-gray-400">
        What a pipeline calling this one passes. Run as a call, the preview binds them as a call does: an empty field passes nothing, so its default applies.
      </p>
      <div class={["mt-1 space-y-1", not @parameters.as_call? && "opacity-60"]}>
        <div
          :for={row <- @parameters.rows}
          id={"#{@dom_prefix}pipeline-preview-param-#{row.name}"}
          data-parameter={row.name}
          data-source={row.source}
          data-edited={to_string(row.edited?)}
          class="grid grid-cols-[minmax(0,10rem)_1fr] gap-2 items-start"
        >
          <label
            for={"#{@dom_prefix}pipeline-preview-param-#{row.name}-value"}
            class="pt-1 text-xs text-gray-700 dark:text-gray-300 break-all"
          >
            <span class="font-mono">{row.name}</span>
            <span
              :if={row.required?}
              class="ml-1 text-[10px] font-medium uppercase text-red-600 dark:text-red-400"
            >
              required
            </span>
            <span class="block text-[10px] text-gray-500 dark:text-gray-400">{row.type}</span>
          </label>
          <div class="min-w-0">
            <div class="flex items-center gap-2">
              <p
                :if={Map.get(row, :masked?, false)}
                id={"#{@dom_prefix}pipeline-preview-param-#{row.name}-value"}
                class="min-w-0 flex-1 px-2 py-1 font-mono text-xs text-gray-600 dark:text-gray-300 break-all"
              >
                {row.text}
              </p>
              <input
                :if={not Map.get(row, :masked?, false)}
                type="text"
                id={"#{@dom_prefix}pipeline-preview-param-#{row.name}-value"}
                name={"inputs[call][#{row.name}]"}
                value={row.text}
                phx-debounce="500"
                class={[
                  "alternera-input-xs w-full font-mono",
                  row.edited? && "ring-1 ring-blue-400"
                ]}
              />
              <span
                :if={label = parameter_source(row)}
                class="shrink-0 rounded px-1.5 py-0.5 text-[10px] font-medium bg-gray-100 text-gray-600 dark:bg-gray-700 dark:text-gray-300"
              >
                {label}
              </span>
            </div>
            <p
              :if={Map.get(row, :masked?, false)}
              class="text-xs text-gray-500 dark:text-gray-400"
            >
              Masked: runs with the recorded value.
            </p>
            <p :if={row.description not in [nil, ""]} class="text-xs text-gray-500 dark:text-gray-400">
              {row.description}
            </p>
          </div>
        </div>
      </div>
    </div>
    """
  end

  # The Context group of `inputs/1`, inside its form.
  attr :context, :map, required: true
  attr :target, :any, required: true
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  defp context_values(assigns) do
    ~H"""
    <div id={@dom_prefix <> "pipeline-preview-context"}>
      <div class="flex flex-wrap items-center justify-between gap-2">
        <h3 class="text-xs font-semibold uppercase tracking-wide text-gray-600 dark:text-gray-300">
          Context
        </h3>
        <button
          type="button"
          id={@dom_prefix <> "pipeline-preview-context-add"}
          phx-click="preview_context_add"
          phx-target={@target}
          class="alternera-btn alternera-btn-secondary alternera-btn-xs"
        >
          <.icon name="hero-plus" class="w-3 h-3 mr-1" /> Add
        </button>
      </div>
      <p class="text-xs text-gray-500 dark:text-gray-400">
        What the pipelines around this one would have written to the context, read as <code class="font-mono">context.&lt;name&gt;</code>. An empty value passes nothing.
      </p>
      <div class="mt-1 space-y-1">
        <div
          :for={{row, index} <- Enum.with_index(@context.rows)}
          id={"#{@dom_prefix}pipeline-preview-context-#{index}"}
          data-context={row.name}
          class="flex items-center gap-2"
        >
          <input
            type="text"
            id={"#{@dom_prefix}pipeline-preview-context-#{index}-name"}
            name={"inputs[context][#{index}][name]"}
            value={row.name}
            placeholder="name"
            aria-label="Context name"
            autocomplete="off"
            spellcheck="false"
            phx-debounce="500"
            class="alternera-input-xs w-40 min-w-0 font-mono"
          />
          <input
            type="text"
            id={"#{@dom_prefix}pipeline-preview-context-#{index}-value"}
            name={"inputs[context][#{index}][value]"}
            value={row.value}
            placeholder="value"
            aria-label={"Value of context #{row.name}"}
            autocomplete="off"
            phx-debounce="500"
            class="alternera-input-xs flex-1 min-w-0 font-mono"
          />
          <button
            type="button"
            id={"#{@dom_prefix}pipeline-preview-context-#{index}-remove"}
            phx-click="preview_context_remove"
            phx-value-index={index}
            phx-target={@target}
            aria-label={"Remove context #{row.name}"}
            class="shrink-0 text-red-600 hover:text-red-700 dark:text-red-400 dark:hover:text-red-300"
          >
            <.icon name="hero-trash" class="h-3 w-3" />
          </button>
        </div>
      </div>
    </div>
    """
  end

  # The Inputs box's count: its values, and how many pipelines set them.
  defp inputs_count(count, []), do: "#{count}"

  defp inputs_count(count, pipelines) do
    n = length(pipelines)
    "#{count} from #{n} #{if n == 1, do: "pipeline", else: "pipelines"}"
  end

  # Where a field's value came from, while it is not typed over.
  defp parameter_source(%{edited?: true}), do: nil
  defp parameter_source(%{source: :recorded}), do: "recorded"
  defp parameter_source(%{source: :default}), do: "default"
  defp parameter_source(%{source: :cut}), do: "recorded value cut short: not used"
  defp parameter_source(%{source: :redacted}), do: "recorded value redacted: not used"
  defp parameter_source(_row), do: nil

  defp input_groups,
    do: [
      {:start, "At the start", "Set by the pipelines outside this one before it began."},
      {:inner, "From the inner pipelines",
       "Added or changed by the pipelines inside its Continue; put in before After runs."}
    ]

  # A row's name in its DOM id: an inner parameter's `outer.<name>`
  # with a dash for the dot, so the id needs no escaping in a selector.
  defp input_dom_name(name), do: String.replace(name, ".", "-")

  defp input_note(%{invalid?: true}), do: "Not JSON: the recorded value runs."
  defp input_note(%{state: :redacted}), do: "Redacted in the recording: not used."
  defp input_note(%{state: :cut}), do: "Cut short in the recording: not used."
  defp input_note(%{masked?: true}), do: "Masked: runs with the recorded value."
  defp input_note(_row), do: nil

  attr :result, :map, required: true
  attr :descriptions, :map, default: %{}
  attr :client_names, :map, default: %{}
  attr :streaming, :map, default: %{}
  attr :viewer, :map, required: true
  attr :recorded, :list, default: nil
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  defp result(assigns) do
    assigns = assign(assigns, :controls, controls_by_list(assigns.result))

    ~H"""
    <div id={@dom_prefix <> "pipeline-preview-result"} class="mt-3 space-y-4">
      <.match match={@result.match} host_pattern={@result.host_pattern} dom_prefix={@dom_prefix} />

      <.stop
        id={@dom_prefix <> "pipeline-preview-request-stop"}
        phase="request"
        stop={Map.get(@result, :request_stop)}
        outcomes={@result.request_outcomes ++ body_outcomes(@result.bodies.request)}
        way_out={way_out_count(@result)}
        handlers={Map.get(@result, :outer_on_error, [])}
      />
      <.stop
        :if={@result.response}
        id={@dom_prefix <> "pipeline-preview-response-stop"}
        phase="response"
        stop={Map.get(@result.response, :stop) || body_stop(@result.bodies.response)}
        outcomes={@result.response.outcomes ++ body_outcomes(@result.bodies.response)}
      />

      <.section
        id={@dom_prefix <> "pipeline-preview-request-section"}
        title="Request"
        remember="request"
      >
        <:summary>
          <.change_note
            id={@dom_prefix <> "pipeline-preview-request-section-changes"}
            notes={request_changes(@result.request, @result.bodies.request)}
          />
          <PipelineExecutionComponents.outcome_counts
            id={@dom_prefix <> "pipeline-preview-request-section-counts"}
            steps={body_outcomes(@result.bodies.request)}
          />
        </:summary>
        <div id={@dom_prefix <> "pipeline-preview-request"} class="space-y-2">
          <BeforeAfterComponents.line_diff
            id={@dom_prefix <> "pipeline-preview-request-method"}
            label="Method"
            old={@result.request.before.method}
            new={@result.request.after.method}
            changed={changed(@result.request, :method)}
          />
          <BeforeAfterComponents.line_diff
            id={@dom_prefix <> "pipeline-preview-request-url"}
            label="URL"
            old={@result.request.before.url}
            new={@result.request.after.url}
            changed={changed(@result.request, :url)}
          />
          <BeforeAfterComponents.header_diff
            id={@dom_prefix <> "pipeline-preview-request-headers"}
            old={@result.request.before.headers}
            new={@result.request.after.headers}
            changed={changed(@result.request, :headers) || []}
            region_label="Request headers"
          />
        </div>
        <.body_section
          id={@dom_prefix <> "pipeline-preview-body-request"}
          side={:request}
          label="Request body"
          body={@result.bodies.request || passed(@result, :request)}
          descriptions={@descriptions}
          client_names={@client_names}
          streaming={@streaming}
          viewer={@viewer}
          controls_for={@controls.request_body}
          tenant_id={@result.tenant_id}
          dom_prefix={@dom_prefix}
        />
        <.cut_body_hint
          id={@dom_prefix <> "pipeline-preview-body-request-cut"}
          side={:request}
          cut={cut_body(@result, :request)}
          upstream={@result.upstream}
          tenant_id={@result.tenant_id}
        />
      </.section>

      <.section
        :if={map_size(@result.directives) > 0}
        id={@dom_prefix <> "pipeline-preview-directives-section"}
        title="Directives"
        remember="directives"
      >
        <div id={@dom_prefix <> "pipeline-preview-directives"} class="space-y-1">
          <ul class="text-xs font-mono text-gray-700 dark:text-gray-300 space-y-0.5">
            <li
              :for={{key, value} <- Enum.sort_by(@result.directives, &to_string(elem(&1, 0)))}
              data-directive={key}
              class="break-all"
            >
              {key} {format_value(value)}
            </li>
          </ul>
        </div>
      </.section>

      <.section
        :if={@result.request_outcomes != []}
        id={@dom_prefix <> "pipeline-preview-request-steps-section"}
        title="Request steps"
        remember="request_steps"
      >
        <:summary>
          <PipelineExecutionComponents.outcome_counts
            id={@dom_prefix <> "pipeline-preview-request-steps-section-counts"}
            steps={@result.request_outcomes}
          />
        </:summary>
        <PipelineExecutionComponents.step_outcomes
          id={@dom_prefix <> "pipeline-preview-request-steps"}
          steps={@result.request_outcomes}
          settings_tenant_id={@result.tenant_id}
          descriptions={@descriptions}
          client_names={@client_names}
          controls_for={@controls.request}
        >
          <:step_state :let={step}>
            <PipelineExecutionComponents.output_state_badge
              id={"#{@dom_prefix}pipeline-preview-state-#{step.step_id}"}
              saved={step.saved_output}
            />
          </:step_state>
          <:step_controls :let={step}>
            <.step_output
              step_id={step.step_id}
              saved={step.saved_output}
              viewer={@viewer}
              dom_prefix={@dom_prefix}
            />
          </:step_controls>
        </PipelineExecutionComponents.step_outcomes>
      </.section>

      <.section
        :if={Map.get(@result, :outer_on_error, []) != []}
        id={@dom_prefix <> "pipeline-preview-outer-on-error-section"}
        title="On error of the pipelines outside"
        remember="outer_on_error"
      >
        <:summary>
          <PipelineExecutionComponents.outcome_counts
            id={@dom_prefix <> "pipeline-preview-outer-on-error-section-counts"}
            steps={Enum.flat_map(@result.outer_on_error, & &1.outcomes)}
          />
        </:summary>
        <p class="text-xs text-gray-500 dark:text-gray-300">
          What this pipeline's own On error left unanswered on the request went on to the On error
          of the pipelines outside it, inner to outer, as on live traffic.
        </p>
        <div
          :for={{handler, index} <- Enum.with_index(@result.outer_on_error)}
          id={"#{@dom_prefix}pipeline-preview-outer-on-error-#{index}"}
          data-pipeline-id={handler.pipeline_id}
          class="mt-2"
        >
          <p class="text-xs font-medium text-gray-700 dark:text-gray-200">
            {handler.name || handler.pipeline_id} · On error
          </p>
          <PipelineExecutionComponents.step_outcomes
            id={"#{@dom_prefix}pipeline-preview-outer-on-error-#{index}-steps"}
            steps={handler.outcomes}
            settings_tenant_id={@result.tenant_id}
            client_names={@client_names}
          />
        </div>
      </.section>

      <.upstream
        :if={Map.get(@result, :upstream)}
        upstream={@result.upstream}
        kind={upstream_kind(Map.get(@result, :pivot))}
        current_user={@viewer.current_user}
        recorded={
          %{
            status: @result.response && @result.response.before.status,
            at: @viewer.recorded_at,
            by: @viewer.recorded_by,
            exchange_id: @viewer.exchange_id
          }
        }
        dom_prefix={@dom_prefix}
      />

      <.section
        id={@dom_prefix <> "pipeline-preview-response-section"}
        title="Response"
        remember="response"
      >
        <:summary>
          <.change_note
            id={@dom_prefix <> "pipeline-preview-response-section-changes"}
            notes={response_changes(@result.response, @result.bodies.response)}
          />
          <PipelineExecutionComponents.outcome_counts
            id={@dom_prefix <> "pipeline-preview-response-section-counts"}
            steps={response_outcomes(@result.response) ++ body_outcomes(@result.bodies.response)}
          />
        </:summary>
        <div id={@dom_prefix <> "pipeline-preview-response"} class="space-y-2">
          <%= if @result.response do %>
            <BeforeAfterComponents.line_diff
              id={@dom_prefix <> "pipeline-preview-response-status"}
              label="Status"
              old={@result.response.before.status}
              new={@result.response.after.status}
              changed={changed(@result.response, :status)}
            />
            <BeforeAfterComponents.header_diff
              id={@dom_prefix <> "pipeline-preview-response-headers"}
              old={@result.response.before.headers}
              new={@result.response.after.headers}
              changed={changed(@result.response, :headers) || []}
              region_label="Response headers"
            />
            <PipelineExecutionComponents.step_outcomes
              :if={@result.response.outcomes != []}
              id={@dom_prefix <> "pipeline-preview-response-steps"}
              steps={@result.response.outcomes}
              settings_tenant_id={@result.tenant_id}
              descriptions={@descriptions}
              client_names={@client_names}
              controls_for={@controls.response}
            >
              <:step_state :let={step}>
                <PipelineExecutionComponents.output_state_badge
                  id={"#{@dom_prefix}pipeline-preview-state-#{step.step_id}"}
                  saved={step.saved_output}
                />
              </:step_state>
              <:step_controls :let={step}>
                <.step_output
                  step_id={step.step_id}
                  saved={step.saved_output}
                  viewer={@viewer}
                  dom_prefix={@dom_prefix}
                />
              </:step_controls>
            </PipelineExecutionComponents.step_outcomes>
          <% else %>
            <p class="text-xs text-gray-500 dark:text-gray-300">
              The exchange has no recorded response.
            </p>
          <% end %>
        </div>
        <.body_section
          id={@dom_prefix <> "pipeline-preview-body-response"}
          side={:response}
          label="Response body"
          body={@result.bodies.response || passed(@result, :response)}
          descriptions={@descriptions}
          client_names={@client_names}
          streaming={@streaming}
          viewer={@viewer}
          controls_for={@controls.response_body}
          sampling={@viewer.sampling}
          tenant_id={@result.tenant_id}
          dom_prefix={@dom_prefix}
        />
        <.cut_body_hint
          id={@dom_prefix <> "pipeline-preview-body-response-cut"}
          side={:response}
          cut={cut_body(@result, :response)}
          upstream={@result.upstream}
          tenant_id={@result.tenant_id}
        />
      </.section>

      <.to_others
        variables={Map.get(@result, :variables)}
        recorded={@recorded}
        way_out={Map.get(@result, :way_out)}
        client_names={@client_names}
        tenant_id={@result.tenant_id}
        exchange_id={@viewer.exchange_id}
        dom_prefix={@dom_prefix}
      />
    </div>
    """
  end

  # The other end of the Inputs block (`inputs/1`), drawn as it is: what
  # this pipeline hands to the pipelines around it and what they make of
  # it. Values are the variables and inner parameters the exchange ends
  # with (`outputs/1`); On the way out (`Preview`'s `way_out`) is one row
  # per pipeline outside this one, from the innermost outward, folded to
  # its name, its step counts and its steps' names, with its steps inside;
  # What the client gets sets the response this pipeline sent beside the
  # one that leaves the outermost. Their steps are not this editor's, so
  # they carry no step controls; a pipeline's name links to its editor.
  # Row ids `pipeline-preview-way-out-<pipeline id>`.
  attr :variables, :map, default: nil
  attr :recorded, :list, default: nil
  attr :way_out, :map, default: nil
  attr :client_names, :map, default: %{}
  attr :tenant_id, :string, default: nil
  attr :exchange_id, :string, default: nil, doc: "the previewed exchange, for the wrappers' Edit"
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  defp to_others(assigns) do
    variables = assigns.variables || %{vars: %{}, outer: %{}}

    values? =
      map_size(variables.vars) + map_size(variables.outer) > 0 or
        (assigns.recorded || []) != []

    pipelines = if assigns.way_out, do: assigns.way_out.pipelines, else: []

    assigns =
      assign(assigns,
        shown?: values? or assigns.way_out != nil,
        pipelines: pipelines,
        steps: Enum.flat_map(pipelines, &(&1.outcomes ++ &1.body_outcomes))
      )

    ~H"""
    <details
      :if={@shown?}
      id={@dom_prefix <> "pipeline-preview-to-others"}
      open
      phx-mounted={JS.ignore_attributes(["open"])}
      class="rounded-md border border-gray-200 dark:border-gray-700 bg-white dark:bg-gray-900/60 p-3"
    >
      <summary class="cursor-pointer select-none text-sm font-medium text-gray-700 dark:text-gray-300">
        Outputs to other pipelines
        <span
          :if={@pipelines != []}
          class="ml-1 text-xs font-normal text-gray-500 dark:text-gray-400"
        >
          ({length(@pipelines)} {if length(@pipelines) == 1, do: "pipeline", else: "pipelines"} on the way out)
        </span>
      </summary>
      <div class="mt-2 space-y-3">
        <p class="text-xs text-gray-600 dark:text-gray-300">
          What this pipeline hands to the pipelines around it, and what they make of it on the way out.
        </p>
        <.outputs variables={@variables} recorded={@recorded} dom_prefix={@dom_prefix} />
        <.section
          :if={@way_out}
          id={@dom_prefix <> "pipeline-preview-way-out-section"}
          title="On the way out"
          remember="way_out"
        >
          <:summary>
            <.change_note
              id={@dom_prefix <> "pipeline-preview-way-out-section-changes"}
              notes={way_out_changes(@way_out)}
            />
            <PipelineExecutionComponents.outcome_counts
              id={@dom_prefix <> "pipeline-preview-way-out-section-counts"}
              steps={@steps}
            />
          </:summary>
          <div id={@dom_prefix <> "pipeline-preview-way-out"} class="space-y-3">
            <p class="text-xs text-gray-500 dark:text-gray-400">
              The pipelines outside this one run their response side on what it sends back, from the innermost outward, as they are saved{if(
                Enum.any?(@pipelines, & &1[:draft?]),
                do: ", or as the unsaved draft open beside this one where a row says so"
              )}. Their steps that reach outside run dry.
            </p>
            <.stop
              id={@dom_prefix <> "pipeline-preview-way-out-stop"}
              phase="way out"
              stop={@way_out.stop}
              outcomes={@steps}
            />
            <div class="space-y-1">
              <div :for={pipeline <- @pipelines} class="relative">
                <details
                  id={"#{@dom_prefix}pipeline-preview-way-out-#{pipeline.id}"}
                  phx-mounted={JS.ignore_attributes(["open"])}
                  class="rounded border border-gray-200 dark:border-gray-700 px-2 py-1"
                >
                  <summary class="cursor-pointer select-none pr-14 text-xs text-gray-700 dark:text-gray-300">
                    <span class="font-semibold">{pipeline.name || pipeline.id}</span>
                    <span
                      :if={pipeline[:draft?]}
                      id={"#{@dom_prefix}pipeline-preview-way-out-#{pipeline.id}-draft"}
                      class="alternera-pill alternera-pill-gray ml-1"
                    >
                      unsaved draft
                    </span>
                    <PipelineExecutionComponents.outcome_counts
                      id={"#{@dom_prefix}pipeline-preview-way-out-#{pipeline.id}-counts"}
                      steps={pipeline.outcomes ++ pipeline.body_outcomes}
                    />
                    <span class="ml-1 font-mono text-gray-500 dark:text-gray-400">
                      {way_out_step_names(pipeline)}
                    </span>
                  </summary>
                  <div class="mt-2 space-y-1">
                    <p
                      :if={pipeline.outcomes == [] and pipeline.body_outcomes == []}
                      class="text-xs text-gray-500 dark:text-gray-400"
                    >
                      No response step ran.
                    </p>
                    <PipelineExecutionComponents.step_outcomes
                      :if={pipeline.outcomes ++ pipeline.body_outcomes != []}
                      id={"#{@dom_prefix}pipeline-preview-way-out-#{pipeline.id}-steps"}
                      steps={pipeline.outcomes ++ pipeline.body_outcomes}
                      client_names={@client_names}
                      settings_tenant_id={@tenant_id}
                      controls_for={[]}
                    />
                  </div>
                </details>
                <%!-- The wrapper's flow, previewing this exchange: a Workbench
                     tab after this one. Beside
                     the summary, not in it: a control in a summary is not
                     reachable as itself by a screen reader. --%>
                <.link
                  navigate={FlowComponents.flow_path(to_string(pipeline.id), @exchange_id)}
                  data-workbench-open={
                    FlowComponents.workbench_key(to_string(pipeline.id), @exchange_id)
                  }
                  id={"#{@dom_prefix}pipeline-preview-way-out-#{pipeline.id}-open"}
                  title="Open the pipeline's flow"
                  aria-label={"Edit #{pipeline.name || pipeline.id} in its flow"}
                  class="absolute right-2 top-1 inline-flex items-center gap-1 text-xs font-medium text-blue-600 hover:text-blue-700 dark:text-blue-400 dark:hover:text-blue-300"
                >
                  <.icon name="hero-pencil" class="h-3.5 w-3.5" /> Edit
                </.link>
              </div>
            </div>
            <div id={@dom_prefix <> "pipeline-preview-way-out-response"} class="space-y-2">
              <h4 class="text-xs font-semibold uppercase tracking-wide text-gray-600 dark:text-gray-300">
                What the client gets
              </h4>
              <BeforeAfterComponents.line_diff
                id={@dom_prefix <> "pipeline-preview-way-out-status"}
                label="Status"
                old={@way_out.response.before.status}
                new={@way_out.response.after.status}
                changed={@way_out.response.changed.status}
              />
              <BeforeAfterComponents.header_diff
                id={@dom_prefix <> "pipeline-preview-way-out-headers"}
                old={@way_out.response.before.headers}
                new={@way_out.response.after.headers}
                changed={@way_out.response.changed.headers}
                region_label="Response headers on the way out"
              />
              <BeforeAfterComponents.body_change
                :if={is_binary(@way_out.body.before) and is_binary(@way_out.body.after)}
                id={@dom_prefix <> "pipeline-preview-way-out-body"}
                side={:response}
                label="Response body"
                body={@way_out.body}
              />
            </div>
          </div>
        </.section>
      </div>
    </details>
    """
  end

  # A folded row's step names, in the order they ran: a live outcome (atom
  # keys) or a recorded entry (string keys).
  defp way_out_step_names(pipeline), do: step_names(pipeline.outcomes ++ pipeline.body_outcomes)

  defp step_names(steps) do
    steps
    |> Enum.map(fn step ->
      Map.get(step, :id) || Map.get(step, "id") || Map.get(step, :plugin) ||
        Map.get(step, "plugin")
    end)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.join(", ")
  end

  defp way_out_changes(way_out),
    do:
      change_notes([
        {way_out.response.changed.status, "status changed"},
        # Added and removed headers count too: what the wrappers' After
        # writes is mostly new.
        {true,
         way_out.response.before.headers
         |> BeforeAfterComponents.header_rows(
           way_out.response.after.headers,
           way_out.response.changed.headers
         )
         |> Enum.reject(&(&1.status == :same))
         |> Enum.map(& &1.name)
         |> headers_changed()},
        {way_out.body.changed?, "body changed"}
      ])

  # What the exchange ends with (`Preview`'s `variables`), a collapsible
  # sub-section of Response: the values written to the inner parameters,
  # for the wrapper around this pipeline, and the variables, for the
  # pipelines after it. A row this pipeline's steps set or changed is
  # marked; the others came in with the inputs. `recorded` (the editor's
  # rows of `PreviewInputs`' `final`, masked) is what the exchange ended
  # with on the recording, every pipeline run as it stood then: set beside
  # the preview's, a value that differs is marked. Row ids
  # `pipeline-preview-output-outer-<name>` and
  # `pipeline-preview-output-var-<name>`.
  attr :variables, :map, default: nil
  attr :recorded, :list, default: nil
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  defp outputs(assigns) do
    variables = assigns.variables || %{vars: %{}, outer: %{}, written: %{vars: [], outer: []}}
    recorded = assigns.recorded || []

    groups =
      [
        {:outer, "Inner parameters", "outer.", variables.outer, variables.written.outer},
        {:var, "Variables", "", variables.vars, variables.written.vars}
      ]
      |> Enum.map(fn {kind, title, prefix, values, written} ->
        {kind, title, output_rows(kind, prefix, values, written, recorded)}
      end)
      |> Enum.reject(fn {_kind, _title, rows} -> rows == [] end)

    rows = Enum.flat_map(groups, &elem(&1, 2))

    assigns =
      assign(assigns,
        groups: groups,
        recorded?: recorded != [],
        count: length(rows),
        differ: Enum.count(rows, & &1.differs?)
      )

    ~H"""
    <.section
      :if={@groups != []}
      id={@dom_prefix <> "pipeline-preview-outputs"}
      title="Values"
      remember="outputs"
    >
      <:summary>
        <span class="text-xs text-gray-500 dark:text-gray-300">
          {@count}{if @differ > 0, do: " · #{@differ} differ from the recording", else: ""}
        </span>
      </:summary>
      <div class="space-y-2">
        <p class="text-xs text-gray-500 dark:text-gray-400">
          What the exchange ends with: after this pipeline and the ones outside it on the way out.<span :if={
            @recorded?
          }> Recorded is what it ended with when it went through, after every pipeline, as they stood then.</span>
        </p>
        <div
          :for={{kind, title, rows} <- @groups}
          id={"#{@dom_prefix}pipeline-preview-outputs-#{kind}"}
        >
          <h4 class="text-xs font-semibold uppercase tracking-wide text-gray-600 dark:text-gray-300">
            {title}
          </h4>
          <div class={[
            "mt-1 grid gap-x-2 gap-y-0.5 items-start text-xs font-mono text-gray-700 dark:text-gray-300",
            if(@recorded?,
              do: "grid-cols-[minmax(0,10rem)_1fr_1fr]",
              else: "grid-cols-[minmax(0,12rem)_1fr]"
            )
          ]}>
            <span
              :if={@recorded?}
              class="font-sans text-[10px] uppercase text-gray-500 dark:text-gray-400"
            >
              Name
            </span>
            <span
              :if={@recorded?}
              class="font-sans text-[10px] uppercase text-gray-500 dark:text-gray-400"
            >
              This preview
            </span>
            <span
              :if={@recorded?}
              class="font-sans text-[10px] uppercase text-gray-500 dark:text-gray-400"
            >
              Recorded
            </span>
            <div
              :for={row <- rows}
              id={"#{@dom_prefix}pipeline-preview-output-#{kind}-#{row.name}"}
              data-written={to_string(row.written?)}
              data-differs={to_string(row.differs?)}
              class="contents"
            >
              <span class={["break-all", row.structured? && "col-span-full"]}>
                {row.label}
                <span
                  :if={row.written?}
                  class="alternera-pill alternera-pill-blue ml-1 px-1 font-sans text-[10px]"
                >
                  set here
                </span>
                <span
                  :if={row.differs?}
                  class="alternera-pill alternera-pill-amber ml-1 px-1 font-sans text-[10px]"
                >
                  differs
                </span>
              </span>
              <div class={[
                if(row.structured?,
                  do: "col-span-full grid gap-2 mb-2 font-sans",
                  else: "contents"
                ),
                row.structured? && @recorded? && "grid-cols-2"
              ]}>
                <.output_value
                  id={"#{@dom_prefix}pipeline-preview-output-#{kind}-#{row.name}-preview"}
                  column="preview"
                  caption={if(@recorded?, do: "This preview", else: "Value")}
                  text={row.preview}
                  content_type={row.preview_type}
                  missing="not set"
                />
                <.output_value
                  :if={@recorded?}
                  id={"#{@dom_prefix}pipeline-preview-output-#{kind}-#{row.name}-recorded"}
                  column="recorded"
                  caption="Recorded"
                  text={row.recorded}
                  content_type={row.recorded_type}
                  missing={recorded_note(row.recorded_state)}
                />
              </div>
            </div>
          </div>
        </div>
      </div>
    </.section>
    """
  end

  attr :id, :string, required: true
  attr :column, :string, required: true
  attr :caption, :string, required: true
  attr :text, :string, default: nil
  attr :content_type, :string, default: nil
  attr :missing, :string, required: true

  # A value as plain text, or in the body viewer when it is JSON or XML.
  defp output_value(%{content_type: nil} = assigns) do
    ~H"""
    <span
      data-column={@column}
      class={[
        "break-all whitespace-pre-wrap",
        is_nil(@text) && "font-sans italic text-gray-400 dark:text-gray-500"
      ]}
    >{@text || @missing}</span>
    """
  end

  defp output_value(assigns) do
    ~H"""
    <div data-column={@column} class="min-w-0">
      <BeforeAfterComponents.body_pane
        id={@id}
        side={:response}
        caption={@caption}
        body={@text}
        content_type={@content_type}
      />
    </div>
    """
  end

  # One row per name the preview or the recording ends with, the
  # preview's first in name order. A recorded value the record cut short
  # or redacted has no text (`recorded_state` says why) and never differs.
  defp output_rows(kind, prefix, values, written, recorded) do
    recorded? = recorded != []
    recorded = for row <- recorded, row.kind == kind, into: %{}, do: {row.name, row}

    names =
      (Enum.map(Map.keys(values), &to_string/1) ++ Map.keys(recorded))
      |> Enum.uniq()
      |> Enum.sort_by(&{is_nil(&1), &1})

    for name <- names,
        do: output_row(name, prefix, values, written, Map.get(recorded, name), recorded?)
  end

  defp output_row(name, prefix, values, written, record, recorded?) do
    preview = preview_value(values, name)
    recorded_text = recorded_text(record)
    preview_type = structured_type(preview)
    recorded_type = structured_type(recorded_text)

    %{
      name: name || "all",
      label: if(name, do: prefix <> name, else: String.trim_trailing(prefix, ".")),
      preview: preview,
      recorded: recorded_text,
      recorded_state: record && record.state,
      preview_type: preview_type,
      recorded_type: recorded_type,
      structured?: not is_nil(preview_type || recorded_type),
      written?: name in written,
      # Against a recording at all, a value only one side has differs
      # too; one the record cut or redacted cannot be compared.
      differs?:
        recorded? and (is_nil(record) or record.state == :ok) and
          not same_value?(recorded_text, preview)
    }
  end

  defp preview_value(values, name) do
    case Map.fetch(values, name) do
      {:ok, value} -> format_value(value)
      :error -> nil
    end
  end

  defp recorded_text(%{state: :ok, text: text}), do: text
  defp recorded_text(_record), do: nil

  defp structured_type(nil), do: nil
  defp structured_type(text), do: BeforeAfterComponents.structured_content_type(text)

  # Two shown values hold the same value: the same text, or the same JSON
  # (a script's object keeps its keys in the order written, the record
  # stores them sorted).
  defp same_value?(same, same), do: true
  # Each side decoded once, and only when the texts differ.
  defp same_value?(a, b) when is_binary(a) and is_binary(b) do
    case {json(a), json(b)} do
      {:error, _b} -> false
      {value, value} -> true
      _differ -> false
    end
  end

  defp same_value?(_a, _b), do: false

  defp json(text) do
    case Jason.decode(text) do
      {:ok, value} -> value
      {:error, _reason} -> :error
    end
  end

  defp recorded_note(:cut), do: "cut short in the recording"
  defp recorded_note(:redacted), do: "redacted in the recording"
  defp recorded_note(_none), do: "not set"

  # How a phase's steps ended when they did not go on: the step that
  # answered (Respond), with the answer's status, content type and size,
  # or the error no try caught. The answer itself is the Response section's
  # after view and the Response body, masked there (`Preview.mask/2`); this
  # only sums it up. A stop in a body phase is the body's (`body_stop/1`).
  attr :id, :string, required: true
  attr :phase, :string, required: true
  attr :stop, :any, default: nil
  attr :outcomes, :list, default: []
  attr :way_out, :integer, default: 0, doc: "how many pipelines the answer goes back out through"

  attr :handlers, :list,
    default: [],
    doc: "the outer pipelines' On error that ran on the request (`Preview`'s `outer_on_error`)"

  defp stop(assigns) do
    responder =
      Enum.find(Enum.reverse(assigns.outcomes || []), &(Map.get(&1, :outcome) == :responded))

    assigns =
      assigns
      |> assign(
        :responder,
        answered_by(assigns.stop, assigns.handlers) ||
          (responder && "step #{Map.get(responder, :id)}")
      )
      |> assign(:answered_in, answered_in(assigns.phase, responder))

    ~H"""
    <.callout
      :if={@stop && @stop.status == :respond}
      id={@id}
      data-stop="respond"
      kind={:info}
      size={:sm}
    >
      <:title>
        {answered_title(@answered_in, @phase)}{if @responder, do: " by #{@responder}", else: ""}: {answer_status(
          @stop.answer
        )}
      </:title>
      {answer_details(@stop.answer)} {answered_note(@answered_in)}{way_out_note(@way_out)}
    </.callout>
    <.callout
      :if={@stop && @stop.status == :error}
      id={@id}
      data-stop="error"
      role="alert"
      kind={:error}
      size={:sm}
    >
      <:title>Failed on the {@phase}: {error_line(@stop.error)}</:title>
      No try caught it, and On error did not answer: the exchange would fail.
    </.callout>
    """
  end

  # An outer pipeline whose On error answered, by name (`Preview`'s
  # `outer_on_error`); this pipeline's own answers through one of its
  # steps, which the outcomes name.
  defp answered_by(%{handled_by: id}, handlers) when is_binary(id) do
    case Enum.find(handlers, &(&1.pipeline_id == id)) do
      %{name: name} when is_binary(name) -> "the On error of #{name}"
      _own -> nil
    end
  end

  defp answered_by(_stop, _handlers), do: nil

  # Where on the request side the answer came from, by the answering step's
  # path: Before (`on_receive` in the shape before the sections) answers
  # early, the Implementation's own steps make the response, anything else
  # (On error, a catch) ends the request where it is.
  defp answered_in("request", %{path: "before/" <> _}), do: :early
  defp answered_in("request", %{path: "on_receive/" <> _}), do: :early
  defp answered_in("request", %{path: "implementation/" <> _}), do: :implementation
  defp answered_in("request", _responder), do: :request
  defp answered_in(_phase, _responder), do: :response

  defp answered_title(:early, _phase), do: "Answered early"
  defp answered_title(:implementation, _phase), do: "Answered"
  defp answered_title(_answered_in, phase), do: "Answered on the #{phase}"

  defp answered_note(:early),
    do: "The request goes no further: the Implementation and the upstream call do not run."

  defp answered_note(:implementation), do: "This pipeline's own steps make the response."
  defp answered_note(:request), do: "The request goes no further."
  defp answered_note(:response), do: "The answer replaces the upstream's response."

  # The pipelines outside this one still run their response side on an
  # answer this one gave (`Preview`'s `way_out`).
  defp way_out_note(0), do: ""

  defp way_out_note(count),
    do:
      " It goes back out through #{count} #{if count == 1, do: "pipeline", else: "pipelines"}: see On the way out."

  defp way_out_count(%{way_out: %{pipelines: pipelines}}), do: length(pipelines)
  defp way_out_count(_result), do: 0

  defp answer_status(%{status: status}), do: "status #{status}"
  defp answer_status(_answer), do: "an answer"

  defp answer_details(%{} = answer) do
    type = Map.get(answer, :content_type)
    size = byte_size(Map.get(answer, :body) || "")
    headers = length(Map.get(answer, :headers) || [])

    [
      if(type, do: type),
      "#{size} #{if size == 1, do: "byte", else: "bytes"}",
      if(headers > 0, do: "#{headers} #{if headers == 1, do: "header", else: "headers"}")
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
    |> Kernel.<>(".")
  end

  defp answer_details(_answer), do: ""

  defp error_line(%{} = error) do
    type = Map.get(error, :type) || "failed"
    step = Map.get(error, :step_id)
    "#{type}: #{Map.get(error, :message)}" <> if(step, do: " (step #{step})", else: "")
  end

  defp error_line(_error), do: "an error"

  attr :match, :map, required: true
  attr :host_pattern, :string, default: nil
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  defp match(assigns) do
    ~H"""
    <.section id={@dom_prefix <> "pipeline-preview-match-section"} title="Match" remember="match">
      <:aside>
        <span
          id={@dom_prefix <> "pipeline-preview-match-badge"}
          class={[
            "px-1.5 py-0.5 rounded text-xs font-medium",
            if(@match.matched?,
              do: "alternera-pill-green",
              else: "alternera-pill-gray"
            )
          ]}
        >
          {if @match.matched?, do: "matched", else: "not matched"}
        </span>
        <.duration_text
          :if={is_integer(@match[:us])}
          id={@dom_prefix <> "pipeline-preview-match-time"}
          us={@match.us}
          label="Time to match the request: the host, then every condition"
          class="text-xs tabular-nums text-gray-500 dark:text-gray-400"
        />
      </:aside>
      <div id={@dom_prefix <> "pipeline-preview-match"} data-matched={to_string(@match.matched?)}>
        <ul class="text-xs text-gray-700 dark:text-gray-300 space-y-0.5">
          <li
            id={@dom_prefix <> "pipeline-preview-host"}
            data-holds={to_string(@match.host?)}
            class="flex gap-1"
          >
            <.holds holds?={@match.host?} />
            <span>host pattern <code class="font-mono">{@host_pattern}</code></span>
          </li>
          <li
            :for={{entry, index} <- Enum.with_index(@match.conditions)}
            id={"#{@dom_prefix}pipeline-preview-condition-#{index}"}
            data-holds={to_string(entry.holds?)}
            class="flex gap-1"
          >
            <.holds holds?={entry.holds?} />
            <span class="font-mono break-all">{condition_label(entry.condition)}</span>
          </li>
        </ul>
      </div>
    </.section>
    """
  end

  # A section of the result: the expanded exchange's collapsible
  # subsection, toggled on the client (sticky across the re-render every
  # editor change brings) and remembered per browser. `aside` shows next to
  # the title always; `summary` (what happened inside: changes, step
  # outcome counts) only while the section is collapsed, since the open
  # section shows the same in full. CSS decides, off the `aria-expanded`
  # the toggle's own command flips on the button before it, so the summary
  # follows the client-side toggle and the remembered state with no round
  # trip.
  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :remember, :string, required: true
  slot :inner_block, required: true
  slot :aside
  slot :summary

  defp section(assigns) do
    ~H"""
    <AlterneraDetailsView.details_subsection
      id={@id}
      title={@title}
      remember={"pipelinePreview." <> @remember}
      class=""
    >
      <:aside>
        {render_slot(@aside)}
        <span
          :if={@summary != []}
          id={"#{@id}-summary"}
          class="hidden [[aria-expanded=false]~&]:inline-flex flex-wrap items-center gap-2 font-normal"
        >
          {render_slot(@summary)}
        </span>
      </:aside>
      {render_slot(@inner_block)}
    </AlterneraDetailsView.details_subsection>
    """
  end

  attr :id, :string, required: true
  attr :notes, :list, required: true

  defp change_note(assigns) do
    ~H"""
    <span :if={@notes != []} id={@id} class="text-xs text-gray-500 dark:text-gray-300">
      {Enum.join(@notes, " · ")}
    </span>
    """
  end

  attr :holds?, :boolean, required: true

  defp holds(assigns) do
    ~H"""
    <.icon
      :if={@holds?}
      name="hero-check-circle"
      class="w-4 h-4 flex-shrink-0 text-green-600 dark:text-green-400"
    />
    <.icon
      :if={not @holds?}
      name="hero-x-circle"
      class="w-4 h-4 flex-shrink-0 text-red-600 dark:text-red-400"
    />
    """
  end

  # A body the recording kept only part of (`Preview`'s `cut_bodies`): what
  # gets the whole of it. On the response side, Call upstream now keeps
  # the answer whole for the preview; for the next recording,
  # `record_whole/1`.
  attr :id, :string, required: true
  attr :side, :atom, required: true, values: [:request, :response]
  attr :cut, :map, default: nil
  attr :upstream, :map, default: nil
  attr :tenant_id, :string, default: nil

  defp cut_body_hint(%{cut: nil} = assigns), do: ~H""

  defp cut_body_hint(assigns) do
    assigns =
      assign(assigns,
        callable?: assigns.side == :response and callable?(assigns.upstream),
        host: assigns.cut.host,
        hold_max: Defaults.in_memory_hold_max_bytes()
      )

    ~H"""
    <.callout id={@id} kind={:info} size={:sm} class="mt-2">
      <:title>The recording kept only the first part of this body.</:title>
      <p :if={@callable?} id={"#{@id}-call"}>
        <span class="font-medium">Call upstream now</span>
        on Upstream in the pipeline gets the whole response, up to {CoreComponents.format_bytes(
          @hold_max
        )}, and the preview runs on it.
      </p>
      <.record_whole
        id={"#{@id}-record"}
        link_id={"#{@id}-settings-link"}
        host={@host}
        tenant_id={@tenant_id}
      />
    </.callout>
    """
  end

  # How to have a body recorded whole next time: a Configuration step's
  # Large bodies, or the tenant's large-payload file domains.
  attr :id, :string, required: true
  attr :link_id, :string, required: true
  attr :host, :string, default: nil
  attr :tenant_id, :string, default: nil

  defp record_whole(assigns) do
    assigns = assign(assigns, host: assigns.host || "the host")

    ~H"""
    <p id={@id}>
      To record it whole next time, add a Configuration step in Before with
      <span class="font-medium">Large bodies</span>
      set to <span class="font-medium">Record in full to a file</span>, or add
      <code class="font-mono">{@host}</code>
      to the tenant's
      <.link
        :if={@tenant_id}
        id={@link_id}
        navigate={"/tenants/#{@tenant_id}?tenants_tab=storage"}
        class="font-medium underline"
      >
        Large Payload File Storage
      </.link>
      <span :if={!@tenant_id}>Large Payload File Storage</span> domains, then send the request again.
    </p>
    """
  end

  defp cut_body(result, side), do: result |> Map.get(:cut_bodies, %{}) |> Map.get(side)

  defp callable?(%{playable?: true}), do: true
  defp callable?(_upstream), do: false

  # The editor session's sampling control, at the top of Response body
  # and shown only for a response over
  # `BodySample.threshold_bytes/0`: on or off, the items kept of each
  # array, and the size the sample is cut to when that leaves it larger
  # (`Pipelines.BodySample`). Each change re-runs the preview.
  attr :sampling, :map, required: true
  attr :target, :any, required: true
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  defp sampling_controls(assigns) do
    assigns = assign(assigns, :threshold_kb, div(BodySample.threshold_bytes(), 1024))

    ~H"""
    <form
      id={@dom_prefix <> "pipeline-preview-sampling"}
      phx-change="preview_sampling"
      phx-target={@target}
      class="mb-2 flex flex-wrap items-end gap-x-3 text-xs text-gray-700 dark:text-gray-200"
    >
      <%!-- Plain controls in a compact row, not `<.input>`: its labels and
           margins are a form's, too large beside the preview. --%>
      <label
        for={@dom_prefix <> "pipeline-preview-sampling-enabled"}
        class="flex items-center gap-2 mb-2"
      >
        <input type="hidden" name="sampling[enabled]" value="false" />
        <input
          type="checkbox"
          class="alternera-check"
          id={@dom_prefix <> "pipeline-preview-sampling-enabled"}
          name="sampling[enabled]"
          value="true"
          checked={@sampling.enabled}
          class="alternera-check"
        /> The response is over {@threshold_kb} KB: preview it on a sample
      </label>
      <label for={@dom_prefix <> "pipeline-preview-sampling-items"} class="flex flex-col gap-1 mb-2">
        Items kept of each array
        <input
          type="number"
          id={@dom_prefix <> "pipeline-preview-sampling-items"}
          name="sampling[max_items]"
          value={@sampling.max_items}
          min="1"
          max="10000"
          phx-debounce="500"
          disabled={not @sampling.enabled}
          class="alternera-input-xs w-20"
        />
      </label>
      <label for={@dom_prefix <> "pipeline-preview-sampling-max-kb"} class="flex flex-col gap-1 mb-2">
        then cut to at most (KB)
        <input
          type="number"
          id={@dom_prefix <> "pipeline-preview-sampling-max-kb"}
          name="sampling[max_kb]"
          value={@sampling.max_kb}
          min="1"
          max="16384"
          phx-debounce="500"
          disabled={not @sampling.enabled}
          class="alternera-input-xs w-24"
        />
      </label>
    </form>
    """
  end

  # Over a sampled response body: that the steps ran on a sample, what it
  # leaves out, and a run on the full body.
  attr :id, :string, required: true
  attr :sampled, :map, required: true
  attr :viewer, :map, required: true

  defp sampled_note(assigns) do
    ~H"""
    <.callout id={@id} kind={:warning} size={:sm} class="mb-2">
      <:title>
        Previewed on a sample: {BodySample.describe(@sampled)} ({CoreComponents.format_bytes(
          @sampled.sample_size
        )} of {CoreComponents.format_bytes(@sampled.size)}).
      </:title>
      What you see, and what the steps ran on, is that sample: counts, totals, and anything past the cut differ from live traffic, which runs on the whole body.
      <button
        :if={@viewer[:target]}
        type="button"
        id={"#{@id}-full"}
        phx-click="preview_full_body"
        phx-target={@viewer.target}
        class="ml-1 font-medium text-blue-600 hover:text-blue-800 underline dark:text-blue-400 dark:hover:text-blue-300"
      >
        Run on the full body
      </button>
    </.callout>
    """
  end

  # One side's body as a collapsible section of its own, inside that
  # side's section: the line diff, the full bodies and the outcomes of the
  # body steps, or why the body was not previewed.
  attr :id, :string, required: true
  attr :side, :atom, required: true, values: [:request, :response]
  attr :label, :string, required: true
  attr :body, :any, required: true
  attr :descriptions, :map, default: %{}
  attr :client_names, :map, default: %{}
  attr :streaming, :map, default: %{}
  attr :viewer, :map, required: true
  attr :controls_for, :any, default: []
  attr :sampling, :map, default: nil, doc: "the sampling control's settings, nil hides it"
  attr :tenant_id, :string, default: nil
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  defp body_section(assigns) do
    ~H"""
    <.section
      :if={body_shown?(@body)}
      id={"#{@id}-section"}
      title={@label}
      remember={"#{@side}_body"}
    >
      <:summary>
        <span id={"#{@id}-section-status"} class="text-xs text-gray-500 dark:text-gray-300">
          {body_status(@body)}
        </span>
        <PipelineExecutionComponents.outcome_counts
          id={"#{@id}-section-counts"}
          steps={body_outcomes(@body)}
        />
      </:summary>
      <.sampling_controls
        :if={@sampling}
        sampling={@sampling}
        target={@viewer.target}
        dom_prefix={@dom_prefix}
      />
      <.body_preview
        id={@id}
        side={@side}
        label={@label}
        body={@body}
        descriptions={@descriptions}
        client_names={@client_names}
        streaming={@streaming}
        viewer={@viewer}
        controls_for={@controls_for}
        tenant_id={@tenant_id}
        dom_prefix={@dom_prefix}
      />
    </.section>
    """
  end

  attr :id, :string, required: true
  attr :side, :atom, required: true, values: [:request, :response]
  attr :label, :string, required: true
  attr :body, :any, required: true
  attr :descriptions, :map, default: %{}
  attr :client_names, :map, default: %{}
  attr :streaming, :map, default: %{}
  attr :viewer, :map, required: true
  attr :controls_for, :any, default: []
  attr :tenant_id, :string, default: nil
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  defp body_preview(%{body: {:skipped, _reason}} = assigns) do
    ~H"""
    <div id={@id} class="space-y-1 text-xs">
      <p class="text-amber-700 dark:text-amber-400">Not previewed: {elem(@body, 1)}.</p>
    </div>
    """
  end

  # Nothing to run on: the side's body is empty (a response the upstream
  # answered with no body).
  defp body_preview(%{body: %{passed: %{body: ""}}} = assigns) do
    ~H"""
    <div id={@id} class="space-y-1 text-xs">
      <p id={"#{@id}-empty"} class="text-gray-500 dark:text-gray-300">
        No body step runs on it, and there is nothing to run on: the {@side} has an empty body.
      </p>
    </div>
    """
  end

  # No body step runs on this body, so there is nothing to compare: it goes
  # through as it is, shown behind a toggle so it does not take the panel
  # over.
  defp body_preview(%{body: %{passed: %{body: _}}} = assigns) do
    ~H"""
    <div id={@id} class="space-y-2 text-xs">
      <div class="flex items-center justify-between gap-2">
        <p class="text-gray-500 dark:text-gray-300">
          No body step runs on it: it goes through unchanged.
        </p>
        <button
          type="button"
          id={"#{@id}-toggle"}
          phx-click={
            JS.toggle(to: "##{@id}-passed")
            |> JS.toggle(to: "##{@id}-toggle-show", display: "inline")
            |> JS.toggle(to: "##{@id}-toggle-hide", display: "inline")
          }
          class="text-xs font-medium text-blue-600 hover:text-blue-800 dark:text-blue-400 dark:hover:text-blue-300"
        >
          <span id={"#{@id}-toggle-show"}>Show body</span>
          <span id={"#{@id}-toggle-hide"} class="hidden">Hide body</span>
        </button>
      </div>
      <.sampled_note
        :if={Map.get(@body.passed, :sampled)}
        id={"#{@id}-sampled"}
        sampled={@body.passed.sampled}
        viewer={@viewer}
      />
      <div id={"#{@id}-passed"} class="hidden">
        <BeforeAfterComponents.body_pane
          id={"#{@id}-passed-body"}
          side={@side}
          caption={if(Map.get(@body.passed, :sampled), do: "Body (sample)", else: "Body")}
          body={@body.passed.body}
          content_type={@body.passed.content_type}
          display_max={BeforeAfterComponents.display_max(@body.passed)}
        />
      </div>
    </div>
    """
  end

  defp body_preview(%{body: %{passed: %{unavailable: _reason}}} = assigns) do
    ~H"""
    <div id={@id} class="space-y-1 text-xs">
      <p class="text-gray-500 dark:text-gray-300">
        No body step runs on it, and it cannot be shown: {@body.passed.unavailable}.
      </p>
    </div>
    """
  end

  defp body_preview(%{body: %{unheld: _reason}} = assigns) do
    ~H"""
    <div id={@id} class="space-y-2 text-xs">
      <p id={"#{@id}-unheld"} class="text-amber-700 dark:text-amber-400">
        Not held: {@body.unheld}. {unheld_note(@body)}
      </p>
      <PipelineExecutionComponents.step_outcomes
        :if={@body.outcomes != []}
        id={"#{@id}-steps"}
        steps={@body.outcomes}
        settings_tenant_id={@tenant_id}
        descriptions={@descriptions}
        client_names={@client_names}
        streaming={@streaming}
        streams_title="Streams on live traffic; the preview holds the body"
      />
    </div>
    """
  end

  # An answer the pipeline gave has no body before it to compare with (or,
  # on the response side, replaces the upstream's whole), so it is shown
  # whole and open rather than as "Unchanged" behind a toggle, with the
  # outcomes of the body steps that ran before the answer, if any.
  defp body_preview(%{body: %{answer?: true}} = assigns) do
    ~H"""
    <div id={@id} class="space-y-2 text-xs">
      <BeforeAfterComponents.body_pane
        id={"#{@id}-answer"}
        side={@side}
        caption="Answer"
        body={@body.after}
        content_type={@body.content_type}
      />
      <PipelineExecutionComponents.step_outcomes
        :if={Map.get(@body, :outcomes, []) != []}
        id={"#{@id}-steps"}
        steps={@body.outcomes}
        settings_tenant_id={@tenant_id}
        descriptions={@descriptions}
        client_names={@client_names}
        streaming={@streaming}
        streams_title="Streams on live traffic; the preview holds the body"
        controls_for={@controls_for}
      >
        <:step_state :let={step}>
          <PipelineExecutionComponents.output_state_badge
            id={"#{@dom_prefix}pipeline-preview-state-#{step.step_id}"}
            saved={step.saved_output}
          />
        </:step_state>
        <:step_controls :let={step}>
          <.step_output
            step_id={step.step_id}
            saved={step.saved_output}
            viewer={@viewer}
            dom_prefix={@dom_prefix}
          />
        </:step_controls>
      </PipelineExecutionComponents.step_outcomes>
    </div>
    """
  end

  defp body_preview(assigns) do
    ~H"""
    <.sampled_note
      :if={Map.get(@body, :sampled)}
      id={"#{@id}-sampled"}
      sampled={@body.sampled}
      viewer={@viewer}
    />
    <BeforeAfterComponents.body_change
      id={@id}
      side={@side}
      label={@label}
      body={@body}
      show_label={false}
    >
      <PipelineExecutionComponents.step_outcomes
        :if={Map.get(@body, :outcomes, []) != []}
        id={"#{@id}-steps"}
        steps={@body.outcomes}
        settings_tenant_id={@tenant_id}
        descriptions={@descriptions}
        client_names={@client_names}
        streaming={@streaming}
        streams_title="Streams on live traffic; the preview holds the body"
        controls_for={@controls_for}
      >
        <:step_state :let={step}>
          <PipelineExecutionComponents.output_state_badge
            id={"#{@dom_prefix}pipeline-preview-state-#{step.step_id}"}
            saved={step.saved_output}
          />
        </:step_state>
        <:step_controls :let={step}>
          <.step_output
            step_id={step.step_id}
            saved={step.saved_output}
            viewer={@viewer}
            dom_prefix={@dom_prefix}
          />
        </:step_controls>
      </PipelineExecutionComponents.step_outcomes>
    </BeforeAfterComponents.body_change>
    """
  end

  # The upstream call between the request side and the response: read-only
  # here; the editor's Pipeline column calls it.
  attr :upstream, :map, required: true
  attr :current_user, :any, default: nil
  attr :recorded, :map, required: true
  attr :kind, :atom, default: :upstream
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  defp upstream(assigns) do
    assigns = assign(assigns, :saved, Map.get(assigns.upstream, :saved_output))

    ~H"""
    <.upstream_node
      id={@dom_prefix <> "pipeline-preview-upstream"}
      prefix={@dom_prefix <> "pipeline-preview-upstream"}
      kind={@kind}
      title={if @kind == :continue, do: "Inner pipelines, then the upstream", else: "Upstream"}
      upstream={@upstream}
      recorded={@recorded}
      current_user={@current_user}
    >
      <details
        :if={@upstream.state == "called" and is_map(@saved) and is_map(saved(@saved, :record))}
        id={@dom_prefix <> "pipeline-preview-upstream-copy"}
        class="mt-1 text-xs group"
      >
        <summary class="cursor-pointer select-none text-gray-600 hover:text-gray-900 dark:text-gray-300 dark:hover:text-white">
          The call as saved
        </summary>
        <.saved_call
          id={@dom_prefix <> "pipeline-preview-upstream-copy"}
          record={saved(@saved, :record)}
        />
      </details>
    </.upstream_node>
    """
  end

  # A Continue's node shows what comes back from the chain, an Upstream's
  # the call (`upstream_node/1`'s `kind`).
  defp upstream_kind(%{state: "continue"}), do: :continue
  defp upstream_kind(_pivot), do: :upstream

  @doc """
  What the response side runs on, from the preview's `upstream` node
  (`Pipelines.PreviewUpstream`): `"answered"`, `"no_upstream"` (an
  answer-only reverse site's own 404), `"recorded"`, `"called"`,
  `"stale"` (a recorded or called response for another request), or nil
  without a node.
  """
  @spec upstream_state(map() | nil) :: String.t() | nil
  def upstream_state(nil), do: nil
  def upstream_state(%{state: "answered"}), do: "answered"
  def upstream_state(%{state: "no_upstream"}), do: "no_upstream"
  def upstream_state(%{stale?: true}), do: "stale"
  def upstream_state(%{state: state}), do: state

  @doc """
  The upstream call as a block between the request side and the response,
  for the preview and the editor's Pipeline column: a dashed rail in On
  receive's colour (the same in every state), a title row (Upstream, the
  forwarded call, `actions` on the right: the editor's buttons), and the
  state as one sentence with a muted second line: the recorded response in
  use ("<status> from the upstream on <time>", or who made it when the
  upstream did not: `recorded.by`, `recorded_by/1`; View exchange unless
  `recorded` has no `exchange_id`), the response of a call ("<status>
  when you called the upstream at <time>"), either one stale (a warning callout: what differs, the
  calls now and then when the method or URL changed, and `stale_tail`), or
  no call because a step answered. `hint` is a muted line under a recorded
  response; under a recorded response whose body the recording cut
  (`recorded.cut`, `%{kept, size}`), a warning callout says how much was
  kept and that the body steps are not previewed on it, then `cut_action`
  (the editor's Call upstream now) and how to have it recorded whole next
  time (`recorded.cut`'s `host` and `tenant_id`); `inner_block`
  goes last (the error line, the call's copy).
  Ids derive from `prefix`: `-outside`, `-forwarded`, `-summary` (with `data-state`),
  `-output`, `-output-exchange`, `-stale-reason`, `-cut`. `title` is the
  title row's name, "Upstream"; nil leaves it out, where a card around the
  node already says it (the editor's Upstream step).

  `kind` `:continue` is the node of a Continue: what answers there is the
  inner pipelines, then the upstream, which the editor cannot call on its
  own. It shows that in one line instead of the call, and the response it
  came back with, never as stale: the request the chain finally sent is
  not this pipeline's.
  """
  attr :id, :string, required: true
  attr :prefix, :string, required: true
  attr :title, :string, default: "Upstream"
  attr :kind, :atom, default: :upstream, values: [:upstream, :continue]
  attr :upstream, :map, default: nil
  attr :recorded, :map, default: %{}
  attr :current_user, :any, default: nil
  attr :hint, :string, default: nil
  attr :stale_tail, :string, default: nil
  slot :actions
  slot :cut_action
  slot :inner_block

  def upstream_node(assigns) do
    state =
      case {assigns.kind, upstream_state(assigns.upstream)} do
        {:continue, "stale"} -> "recorded"
        {_kind, state} -> state
      end

    assigns = assign(assigns, :state, state)

    ~H"""
    <div
      id={@id}
      data-state={@state}
      class="border-l-[3px] border-dashed border-sky-400 dark:border-sky-600 pl-3 py-1"
    >
      <div class="flex flex-wrap items-center gap-2 text-sm">
        <.icon name="hero-server" class="w-4 h-4 text-gray-500 dark:text-gray-400" />
        <span :if={@title} class="font-medium text-gray-800 dark:text-gray-200">{@title}</span>
        <span
          :if={@kind == :continue}
          id={"#{@prefix}-chain"}
          class="min-w-0 text-xs text-gray-600 dark:text-gray-300"
        >
          After runs on what comes back.
        </span>
        <span
          :if={@kind == :upstream}
          id={"#{@prefix}-outside"}
          title="Reaches outside the proxy"
          aria-label="Reaches outside the proxy"
          role="img"
        >
          <.icon name="hero-globe-alt" class="w-3.5 h-3.5 text-amber-600 dark:text-amber-400" />
        </span>
        <span
          :if={@kind == :upstream}
          id={"#{@prefix}-forwarded"}
          class="min-w-0 font-mono text-xs text-gray-700 dark:text-gray-300 break-all"
        >
          {if @state == "no_upstream",
            do: "no upstream",
            else: upstream_call(@upstream && @upstream.forwarded)}
        </span>
        <span :if={@actions != []} class="ml-auto flex flex-wrap items-center gap-2 text-xs">
          {render_slot(@actions)}
        </span>
      </div>

      <.callout :if={@state == "stale"} kind={:warning} size={:sm} class="mt-1.5">
        <p
          id={"#{@prefix}-summary"}
          data-state={@state}
          class={["font-medium", Callout.accent(:warning)]}
        >
          {upstream_summary(@upstream)}
        </p>
        <p id={"#{@prefix}-stale-reason"} class="break-all">
          {upstream_stale_reason(@upstream)}{if @stale_tail, do: " " <> @stale_tail}
        </p>
      </.callout>

      <div :if={@state && @state != "stale"} class="mt-1.5 flex items-start gap-2 text-xs">
        <.icon
          name={
            case @state do
              "called" -> "hero-play"
              answered when answered in ["answered", "not_called"] -> "hero-arrow-uturn-left"
              "no_upstream" -> "hero-no-symbol"
              _recorded -> "hero-clock"
            end
          }
          class={[
            "w-4 h-4 mt-px flex-shrink-0",
            if(@state in ["answered", "not_called", "no_upstream"],
              do: "text-gray-500 dark:text-gray-400",
              else: "text-blue-600 dark:text-blue-400"
            )
          ]}
        />
        <div class="min-w-0">
          <p
            id={"#{@prefix}-summary"}
            data-state={@state}
            class="font-medium text-gray-800 dark:text-gray-200"
          >
            {upstream_summary(@upstream)}
          </p>
          <p
            :if={@state in ["recorded", "called"]}
            id={"#{@prefix}-output"}
            data-source={@upstream.state}
            class="text-gray-600 dark:text-gray-300"
          >
            <%= if @upstream.state == "called" do %>
              {called_line(@upstream.saved_output, @current_user)}
            <% else %>
              {recorded_line(@recorded, @current_user, @kind)}
              <.link
                :if={@recorded[:exchange_id]}
                id={"#{@prefix}-output-exchange"}
                navigate={"/search?exchange_id=#{@recorded[:exchange_id]}"}
                data-workbench-open={"exchange:#{@recorded[:exchange_id]}"}
                class="text-blue-600 hover:text-blue-800 dark:text-blue-400 dark:hover:text-blue-300"
              >
                · View exchange
              </.link>
            <% end %>
          </p>
        </div>
      </div>
      <.callout
        :if={@state == "recorded" and is_map(@recorded[:cut])}
        id={"#{@prefix}-cut"}
        kind={:warning}
        size={:sm}
        class="mt-1.5 ml-6"
      >
        <:title :if={@recorded.cut.size > @recorded.cut.kept}>
          The recording kept only the first {CoreComponents.format_bytes(@recorded.cut.kept)} of the {CoreComponents.format_bytes(
            @recorded.cut.size
          )} response body.
        </:title>
        <:title :if={@recorded.cut.size <= @recorded.cut.kept}>
          The recording kept only the first part of the response body.
        </:title>
        The preview runs no body step on a body recorded in part.
        <div :if={@cut_action != []} class="my-1.5 flex flex-wrap items-center gap-2">
          {render_slot(@cut_action)}
        </div>
        <.record_whole
          id={"#{@prefix}-cut-record"}
          link_id={"#{@prefix}-cut-settings-link"}
          host={@recorded.cut[:host]}
          tenant_id={@recorded.cut[:tenant_id]}
        />
      </.callout>
      <p
        :if={@hint && @state == "recorded"}
        id={"#{@prefix}-hint"}
        class="mt-1 ml-6 text-xs text-gray-500 dark:text-gray-400"
      >
        {@hint}
      </p>
      {render_slot(@inner_block)}
    </div>
    """
  end

  defp upstream_summary(%{state: "answered"}), do: "No upstream call: a step answered locally"

  defp upstream_summary(%{state: "no_upstream"}),
    do:
      "This site has no upstream: live traffic gets the proxy's 404 Not Found, and After does not run."

  defp upstream_summary(%{recorded_answer?: true}),
    do:
      "A step would make this response; a dry run calls nothing, so the steps below run on the recorded response"

  defp upstream_summary(%{state: "not_called"}),
    do: "No upstream call: the Implementation's own steps make the response"

  defp upstream_summary(%{state: "called", stale?: true}),
    do: "The steps below run on the response from your call, but the request has changed"

  defp upstream_summary(%{state: "called"}),
    do: "The steps below run on the response from your call"

  defp upstream_summary(%{stale?: true}),
    do: "The steps below run on the recorded response, but the request has changed"

  defp upstream_summary(_recorded), do: "The steps below run on the recorded response"

  @doc """
  What differs between the request the steps forward now and the one that
  got the response in use (`changed`), with both calls when the method or
  the URL changed and both are known.
  """
  @spec upstream_stale_reason(map()) :: String.t()
  def upstream_stale_reason(upstream) do
    parts = List.wrap(Map.get(upstream, :changed))
    verb = if length(parts) > 1 or parts == ["headers"], do: "differ", else: "differs"

    reason =
      case parts do
        [] -> "The request differs from the one that got it."
        _parts -> "The #{join_parts(parts)} #{verb} from the request that got it."
      end

    now = call_line(Map.get(upstream, :call_now))
    then = call_line(Map.get(upstream, :call_then))

    if Enum.any?(parts, &(&1 in ["URL", "method"])) and now != nil and then != nil,
      do: reason <> " Now: #{now} · then: #{then}.",
      else: reason
  end

  defp join_parts([one]), do: one
  defp join_parts(parts), do: Enum.join(Enum.drop(parts, -1), ", ") <> " and " <> List.last(parts)

  @doc "The forwarded call as one line, `GET https://…`."
  @spec upstream_call(map() | nil) :: String.t()
  def upstream_call(call),
    do: call_line(call) || "The request as the steps above leave it, sent to its URL"

  @doc "The host the forwarded call goes to, for the editor's hint."
  @spec upstream_host(map() | nil) :: String.t()
  def upstream_host(%{forwarded: %{url: url}}) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: host} when is_binary(host) and host != "" -> host
      _other -> "the upstream"
    end
  end

  def upstream_host(_upstream), do: "the upstream"

  defp called_line(saved, current_user) when is_map(saved) do
    status =
      saved(saved, :status) ||
        case saved(saved, :record) do
          %{"response" => %{"status" => status}} -> status
          _none -> nil
        end

    time = ran_at(saved(saved, :ran_at), current_user)

    case status do
      nil -> "Called at #{time}"
      status -> "#{status} when you called the upstream at #{time}"
    end
  end

  defp called_line(_saved, _current_user), do: "Called"

  defp recorded_line(recorded, user, kind) do
    status = recorded[:status]

    time =
      case recorded[:at] do
        %DateTime{} = at -> " on " <> LastMatch.absolute_time(at, user)
        _unknown -> ""
      end

    case {kind, recorded[:by]} do
      {:continue, _by} ->
        if status, do: "#{status} came back#{time}", else: "Came back#{time}"

      {_kind, nil} ->
        if status, do: "#{status} from the upstream#{time}", else: "From the upstream#{time}"

      {_kind, by} ->
        not_upstream_line(status, by, time)
    end
  end

  # "<status> <who> on <time>: <what of the upstream>", for a recorded
  # response the upstream did not send as it is.
  defp not_upstream_line(status, by, time) do
    {who, upstream} = not_upstream(by)
    line = "#{who}#{time}#{upstream}"
    if status, do: "#{status} #{line}", else: String.capitalize(line)
  end

  defp not_upstream(:cache), do: {"from the response cache", ": the upstream was not called"}
  defp not_upstream(:pipeline), do: {"answered by a pipeline", ": the upstream was not called"}

  defp not_upstream(:replaced),
    do: {"answered by a pipeline", ", in place of the upstream's response"}

  defp not_upstream(:proxy), do: {"answered by the proxy", ": the upstream was not called"}
  defp not_upstream(:failed), do: {"answered by the proxy", ": the upstream failed"}

  @doc """
  Who made the recorded response of `exchange` (`{:ok, exchange}` or the
  exchange) when it is not the upstream's as it came back, from what the
  exchange records (`answered_by`, `upstream`): `:cache` (a response
  cache's hit), `:pipeline` (a pipeline's answer, the upstream not called),
  `:replaced` (a pipeline's answer in place of the upstream's), `:proxy`
  (the upstream not called and no pipeline answered: the pipeline error
  answer to a failure, a mock, a refusal), `:failed` (the upstream failed
  and the proxy answered), else nil: the upstream's, or not recorded (an
  exchange from before those columns, the copy of a deleted one).
  """
  @spec recorded_by(term()) :: :cache | :pipeline | :replaced | :proxy | :failed | nil
  def recorded_by({:ok, exchange}), do: recorded_by(exchange)

  def recorded_by(%{} = exchange) do
    case {Map.get(exchange, :answered_by), Map.get(exchange, :upstream)} do
      {"cache", _upstream} -> :cache
      {"pipeline", "replaced"} -> :replaced
      {"pipeline", _upstream} -> :pipeline
      {_none, "not_called"} -> :proxy
      {_none, "failed"} -> :failed
      _other -> nil
    end
  end

  def recorded_by(_exchange), do: nil

  # Which list shows a step's Run controls: the first that lists the step
  # (request steps, response steps, request body steps, response body
  # steps), so a step listed twice gets them, and their ids, once.
  defp controls_by_list(result) do
    lists = [
      request: result.request_outcomes,
      response: response_outcomes(result.response),
      request_body: body_outcomes(result.bodies.request),
      response_body: body_outcomes(result.bodies.response)
    ]

    {controls, _seen} =
      Enum.reduce(lists, {%{}, MapSet.new()}, fn {list, outcomes}, {acc, seen} ->
        ids = MapSet.new(outcomes, &step_id_of/1) |> MapSet.delete(nil)
        {Map.put(acc, list, MapSet.difference(ids, seen)), MapSet.union(seen, ids)}
      end)

    controls
  end

  defp step_id_of(%{} = outcome) do
    case Map.get(outcome, :id) || Map.get(outcome, "id") do
      id when is_binary(id) and id != "" -> id
      _none -> nil
    end
  end

  defp step_id_of(_outcome), do: nil

  @doc """
  Under the row of a step that reaches outside: the output saved for it,
  read-only (the step's card in the editor runs it), and the call as
  saved. Nothing when there is none. The editor's preview and the flow's
  step panel (on a dry run) render it in `step_outcomes/1`'s
  `step_controls`; `viewer` carries the `current_user` its times are
  shown for.
  """
  attr :step_id, :string, required: true
  attr :saved, :map, default: nil
  attr :viewer, :map, required: true
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  def step_output(assigns) do
    ~H"""
    <div
      :if={@saved}
      id={"#{@dom_prefix}pipeline-preview-step-output-#{@step_id}"}
      class="space-y-1 text-xs"
    >
      <.saved_output
        ids={
          %{
            line: "#{@dom_prefix}pipeline-preview-output-#{@step_id}",
            stale_reason: "#{@dom_prefix}pipeline-preview-stale-reason-#{@step_id}",
            exchange: "#{@dom_prefix}pipeline-preview-output-exchange-#{@step_id}",
            dropped: "#{@dom_prefix}pipeline-preview-output-dropped-#{@step_id}"
          }
        }
        saved={@saved}
        current_user={@viewer.current_user}
      />
      <details
        :if={is_map(saved(@saved, :record))}
        id={"#{@dom_prefix}pipeline-preview-output-copy-#{@step_id}"}
        class="group"
      >
        <summary class="cursor-pointer select-none text-gray-600 hover:text-gray-900 dark:text-gray-300 dark:hover:text-white">
          The call as saved
        </summary>
        <.saved_call
          id={"#{@dom_prefix}pipeline-preview-output-copy-#{@step_id}"}
          record={saved(@saved, :record)}
        />
      </details>
    </div>
    """
  end

  @doc """
  The line of a step's saved output (`Pipelines.SavedStepOutputs.shown/2`,
  as the preview hands it): "<status> · ran <time>" or "<status> · from
  live traffic <time>", a link to the call's exchange, then, when it is
  stale, why (`changed`: the method or URL it calls now against the one
  that made the output, else its headers, body or client), a note
  when the writes were too large to keep, and one when its body leaves no
  `body` output (`body_output: false`: cut or not text). `ids` names the line (`line`),
  the link (`exchange`), the reason (`stale_reason`) and the note
  (`dropped`), so the preview row and the step's card each have their own.
  `actions` goes after the link (the card's Forget).
  """
  attr :ids, :map, required: true
  attr :saved, :map, required: true
  attr :current_user, :any, default: nil
  slot :actions

  def saved_output(assigns) do
    ~H"""
    <div
      id={@ids.line}
      data-source={saved(@saved, :source)}
      class="flex flex-wrap items-center gap-x-2 gap-y-1 text-xs text-gray-600 dark:text-gray-300"
    >
      <span>
        <span :if={saved(@saved, :status)}>{saved(@saved, :status)} · </span>{output_origin(
          saved(@saved, :source)
        )} {ran_at(saved(@saved, :ran_at), @current_user)}
      </span>
      <.link
        :if={saved(@saved, :exchange_id)}
        id={@ids.exchange}
        navigate={"/search?exchange_id=#{saved(@saved, :exchange_id)}"}
        data-workbench-open={"exchange:#{saved(@saved, :exchange_id)}"}
        class="text-blue-600 hover:text-blue-800 dark:text-blue-400 dark:hover:text-blue-300"
      >
        View exchange
      </.link>
      {render_slot(@actions)}
    </div>
    <p
      :if={saved(@saved, :stale?) == true}
      id={@ids.stale_reason}
      class="text-xs text-amber-700 dark:text-amber-400 break-all"
    >
      {stale_reason(@saved)}
    </p>
    <p
      :if={saved(@saved, :writes_kept?) == false}
      id={@ids.dropped}
      class="text-xs text-amber-700 dark:text-amber-400"
    >
      <%= if saved(@saved, :writes_partial?) == true do %>
        Part of the output was too large to keep (over 64 KB a value, {saved(@saved, :writes_bytes) ||
          0} bytes in all); the steps after this one see only the rest.
      <% else %>
        The output was too large to keep ({saved(@saved, :writes_bytes) || 0} bytes, over 64 KB); the steps after this one see nothing from it.
      <% end %>
    </p>
    <%!-- A replayed call whose saved body was cut or not text leaves no
         `body` output (`Runner`'s saved values): its status and headers only. --%>
    <p
      :if={saved(@saved, :body_output) == false}
      id={"#{@ids.line}-no-body"}
      class="text-xs text-gray-500 dark:text-gray-300"
    >
      Its body was cut or not text: the steps after it read no body from this saved output.
    </p>
    """
  end

  # Why a saved output is stale: the call the step makes now against the
  # one that made it, when the method or the URL changed and both are
  # known; otherwise the fingerprint's other parts.
  defp stale_reason(saved) do
    changed = List.wrap(saved(saved, :changed))
    call_then = saved(saved, :call_then)
    call_now = saved(saved, :call_now)

    if Enum.any?(changed, &(&1 in ["URL", "method"])) and call_line(call_then) != nil and
         call_line(call_now) != nil do
      "The step now calls #{call_line(call_now)}; this output came from " <>
        "#{call_line(call_then)}. Run the step again to refresh it."
    else
      "The step's headers, body or client changed since this output was made. " <>
        "Run the step again to refresh it."
    end
  end

  defp call_line(%{} = call) do
    method = Map.get(call, :method, Map.get(call, "method"))
    url = Map.get(call, :url, Map.get(call, "url"))
    if is_binary(method) and is_binary(url), do: "#{method} #{url}"
  end

  defp call_line(_call), do: nil

  attr :id, :string, required: true
  attr :record, :map, required: true

  @doc "A saved call's copy: the request and the response, headers and bodies."
  def saved_call(assigns) do
    assigns =
      assigns
      |> assign(:request, record_side(assigns.record, "request"))
      |> assign(:response, record_side(assigns.record, "response"))

    ~H"""
    <div class="mt-1 ml-3 space-y-2">
      <div :if={@request} id={"#{@id}-request"} class="space-y-1">
        <p class="font-mono text-gray-800 dark:text-gray-200 break-all">
          {@request["method"]} {@request["url"]}
        </p>
        <.saved_headers id={"#{@id}-request-headers"} headers={@request["headers"]} />
        <.saved_body id={"#{@id}-request-body"} body={@request["body"]} />
      </div>
      <div :if={@response} id={"#{@id}-response"} class="space-y-1">
        <p class="font-medium text-gray-800 dark:text-gray-200">
          Response {@response["status"]}
        </p>
        <.saved_headers id={"#{@id}-response-headers"} headers={@response["headers"]} />
        <.saved_body id={"#{@id}-response-body"} body={@response["body"]} />
      </div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :headers, :any, default: []

  defp saved_headers(assigns) do
    assigns = assign(assigns, :pairs, header_pairs(assigns.headers))

    ~H"""
    <ul :if={@pairs != []} id={@id} class="font-mono text-gray-600 dark:text-gray-300 space-y-0.5">
      <li :for={{name, value} <- @pairs} class="break-all">{name}: {value}</li>
    </ul>
    """
  end

  attr :id, :string, required: true
  attr :body, :any, default: nil

  # A kept body is shown at most its first 64 KB (`ExchangeSnapshot.cut_body/1`):
  # a call's response is kept whole up to 16 MiB, and the copy is rendered
  # with every preview, collapsed or not, so a whole large body would be
  # re-sent on every change. The preview runs on all of it.
  defp saved_body(%{body: %{"text" => text}} = assigns) when is_binary(text) and text != "" do
    assigns =
      assign(assigns,
        shown: ExchangeSnapshot.cut_body(text),
        size: assigns.body["size"] || byte_size(text),
        shown_cut?: byte_size(text) > ExchangeSnapshot.max_body_size(),
        decoded_from: assigns.body["decoded_from"]
      )

    ~H"""
    <div class="flex justify-end">
      <EditorFind.editor_find
        id={@id <> "-find"}
        target_id={@id}
        mode="text"
        placeholder="Find in body"
        input_class="w-36"
      />
    </div>
    <pre
      id={@id}
      class="max-h-64 overflow-auto p-2 rounded bg-white dark:bg-gray-800 border border-gray-200 dark:border-gray-700 font-mono text-gray-800 dark:text-gray-200 whitespace-pre-wrap break-all"
    >{@shown}</pre>
    <p :if={@body["truncated"] == true} id={"#{@id}-cut"} class="text-gray-500 dark:text-gray-400">
      Cut at 64 KB of {@size} bytes.
    </p>
    <p
      :if={@body["truncated"] != true and @shown_cut?}
      id={"#{@id}-cut"}
      class="text-gray-500 dark:text-gray-400"
    >
      The first 64 KB of {@size} bytes shown; the preview runs on all of it.
    </p>
    <p :if={@decoded_from} id={"#{@id}-decoded"} class="text-gray-500 dark:text-gray-400">
      Decoded from {@decoded_from}.
    </p>
    """
  end

  defp saved_body(assigns) do
    ~H"""
    <%= case @body do %>
      <% %{"file" => true} -> %>
        <p id={@id} class="text-gray-500 dark:text-gray-400">
          Kept in a file, {@body["size"] || 0} bytes{if @body["decoded_from"],
            do: ", decoded from #{@body["decoded_from"]}"}; the preview runs on all of it.
        </p>
      <% %{"undecoded" => reason} when is_binary(reason) -> %>
        <p id={@id} class="text-gray-500 dark:text-gray-400">Not kept: {reason}.</p>
      <% %{"base64" => _} -> %>
        <p id={@id} class="text-gray-500 dark:text-gray-400">
          Binary, {@body["size"] || 0} bytes{if @body["truncated"] == true, do: ", cut at 64 KB"}.
        </p>
      <% _empty -> %>
        <p id={@id} class="text-gray-500 dark:text-gray-400">No body.</p>
    <% end %>
    """
  end

  # An External step's output saved before its record took a Request
  # step's shape holds only the input and the answer: shown as a call to
  # the operation with the input as its body and the answer as the
  # response's.
  defp record_side(%{"answer" => answer, "operation" => op} = record, side)
       when not is_map_key(record, "request") do
    case side do
      "request" ->
        %{
          "method" => "CALL",
          "url" => "#{record["host"]} #{op}",
          "headers" => [],
          "body" => legacy_body(Map.get(record, "input"))
        }

      "response" ->
        %{"status" => 200, "headers" => [], "body" => legacy_body(answer)}
    end
  end

  defp record_side(%{} = record, side) do
    case Map.get(record, side) do
      %{} = message -> message
      _none -> nil
    end
  end

  defp legacy_body(nil), do: %{}
  defp legacy_body(text) when is_binary(text), do: %{"text" => text}

  defp legacy_body(value) do
    case Jason.encode(value, pretty: true) do
      {:ok, json} -> %{"text" => json}
      {:error, _reason} -> %{}
    end
  end

  defp header_pairs(headers) when is_list(headers) do
    for header <- headers, pair = header_pair(header), pair != nil, do: pair
  end

  defp header_pairs(%{} = headers), do: Enum.sort(headers)
  defp header_pairs(_headers), do: []

  defp header_pair([name, value]), do: {name, value}
  defp header_pair({name, value}), do: {name, value}
  defp header_pair(_other), do: nil

  # A saved output's field: atom keys as the preview hands it, string keys
  # after a JSON round trip.
  defp saved(saved, key), do: Map.get(saved, key, Map.get(saved, Atom.to_string(key)))

  defp ran_at(iso, user) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, at, _offset} -> LastMatch.absolute_time(at, user)
      {:error, _reason} -> iso
    end
  end

  defp ran_at(%DateTime{} = at, user), do: LastMatch.absolute_time(at, user)
  defp ran_at(_at, _user), do: "an unknown time"

  defp output_origin("recorded"), do: "from live traffic"
  defp output_origin(_run), do: "ran"

  # What became of the body steps of a body traffic would not hold: refused
  # by a pipeline whose Over the limit is Refuse (`BodyRewrite.unheld/5`),
  # or skipped, with the steps that must run without a body run.
  defp unheld_note(%{stop: %{error: %{type: type}}})
       when type in ["body_too_large", "body_unavailable"],
       do: "The pipeline refuses it: its body step fails with #{type}."

  defp unheld_note(_body), do: "The body steps are skipped; the steps that must still run did."

  defp body_shown?(%{passed: _passed}), do: true
  defp body_shown?({:skipped, _reason}), do: true
  defp body_shown?(%{unheld: _reason}), do: true
  defp body_shown?(%{before: _, after: _}), do: true
  defp body_shown?(_body), do: false

  defp body_status(%{passed: %{body: ""}}), do: "empty · no body step"
  defp body_status(%{passed: %{sampled: _}}), do: "no body step · on a sample"
  defp body_status(%{passed: _passed}), do: "no body step"
  defp body_status({:skipped, _reason}), do: "not previewed"
  defp body_status(%{unheld: _reason}), do: "no body"
  defp body_status(%{answer?: true}), do: "answer"

  defp body_status(%{sampled: _sampled} = body),
    do: body |> Map.delete(:sampled) |> body_status() |> Kernel.<>(" · on a sample")

  defp body_status(body), do: if(body_changed?(body), do: "changed", else: "unchanged")

  defp body_changed?(%{before: before, after: after_body} = body),
    do: Map.get(body, :changed?, before != after_body)

  defp body_changed?(_body), do: false

  # The body a side carries when no body step ran on it (`Preview.mask/2`
  # masked it), in the shape `body_section/1` takes; nil when there is none.
  defp passed(result, side) do
    case result |> Map.get(:passed, %{}) |> Map.get(side) do
      nil -> nil
      passed -> %{passed: passed}
    end
  end

  defp body_outcomes(%{outcomes: outcomes}) when is_list(outcomes), do: outcomes
  defp body_outcomes(_body), do: []

  defp body_stop(%{stop: stop}), do: stop
  defp body_stop(_body), do: nil

  defp response_outcomes(%{outcomes: outcomes}) when is_list(outcomes), do: outcomes
  defp response_outcomes(_response), do: []

  # What the steps changed on a side, for its collapsed section's summary.
  defp request_changes(request, body) do
    change_notes([
      {changed(request, :method) == true, "method changed"},
      {changed(request, :url) == true, "URL changed"},
      {true, headers_changed(changed(request, :headers))},
      {body_changed?(body), "body changed"}
    ])
  end

  defp response_changes(nil, _body), do: []

  defp response_changes(response, body) do
    change_notes([
      {changed(response, :status) == true, "status changed"},
      {true, headers_changed(changed(response, :headers))},
      {body_changed?(body), "body changed"}
    ])
  end

  defp change_notes(notes), do: for({true, note} <- notes, is_binary(note), do: note)

  defp headers_changed([_ | _] = names),
    do: "#{length(names)} #{if length(names) == 1, do: "header", else: "headers"} changed"

  defp headers_changed(_names), do: nil

  @doc false
  # Every header of either side, with what the steps did to it.
  defdelegate header_rows(before, after_headers), to: BeforeAfterComponents

  # What `Preview.run/3` judged changed on the raw values, before masking;
  # nil (the components then compare what they show) for a result without it.
  defp changed(%{changed: %{} = changed}, key), do: Map.get(changed, key)
  defp changed(_side, _key), do: nil

  # One condition as a line: its type, operator and what it compares.
  defp condition_label(condition) when is_map(condition) do
    [
      condition["type"],
      condition["operator"],
      condition["json_path"] || condition["xpath"],
      condition["pattern"],
      condition["value"],
      condition["expected_value"]
    ]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.map_join(" ", &format_value/1)
  end

  defp condition_label(condition), do: format_value(condition)

  defp format_value(value), do: BeforeAfterComponents.format_value(value)
end
