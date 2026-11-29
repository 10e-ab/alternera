defmodule AlterneraProxyWeb.PipelinesLive.Editor.NodeCard do
  @moduledoc """
  One node's card in the pipeline editor (`PipelinesLive.Editor`): its
  header (drag handle, chevron, name, the cue that a plugin reaches
  outside the proxy, badges, who else is in it, Enabled, move and remove),
  the save errors, Id & description, what a step that reaches outside did
  in the last run (`step_run`), then its body (`Editor.StepBodies`). The
  pivot's call is `upstream_node/1`, which `StepBodies.step_body/1`
  draws in place of a plugin form.

  Function components only: the editor's events go to the editor, whose
  `myself` each takes in `ctx` or as `myself`.

  ## A node's card

  A card's header names the node's step id (typed, or the one save gives
  it, `Step.assign_flow_ids/2`) and its plugin (or Choice, Try), with a
  drag handle, a chevron that collapses the card to its header
  (`toggle_step_collapsed`, from the chevron or a click on the title;
  the flag moves with the node, save never
  stores it; the body is hidden, not dropped), move up and down, an
  Enabled switch (`toggle_step_enabled`: a disabled node keeps its card,
  muted and badged "Disabled", is stored with `"enabled" => false` and
  does not run; a disabled container skips everything in it) and remove.
  Under it, behind an "Id & description" toggle
  (`StepFields.step_meta/1`), the node's Id and optional Description,
  checked as they are typed (`set_step_id`, `set_step_description`): an
  id that is not a slug, or that another node has anywhere in the
  pipeline, is flagged under the field.

  A plugin step has, under its plugin's editor and behind an "Advanced"
  toggle (`StepFields.disclosure/1`, shown when the timeout has an error), an
  **On failure** select
  (`set_step_on_error`: **Fail**, the default, or **on failure: go on**,
  worded apart from the Continue step; not on a Throttle or Circuit
  breaker step that fails, whose On refusal stands in for it:
  `ExchangePairs.on_error_offered?/2`) and
  **Timeout (ms)** (`set_step_timeout`, enforced for every plugin:
  `Pipelines.StepWatchdog`); the card's header badge says
  "Goes on after a failure" whatever the toggle shows. Its plugin's editor (`plugin.editor/0`
  names it, `StepBodies` maps the name to the module) is a
  LiveComponent given `id`, `prefix`, `node_key`, `plugin`, `section`,
  `settings`, `errors`, `tenant_id`, `read_only`, `json_paths`,
  `name_hints`, `step_input?`, `starter`, `pipelines`,
  `pipeline_id`, `calls_back`, `granted_proxy_users` (the tenant's proxy
  users granted to pipelines, `ProxyUser.granted_proxy_users/1`, read once
  when the editor mounts; the Request editor's picker) and `notify` (the
  editor's `@myself`). Under
  it, the first enabled step whose plugin asks for a body phase carries the
  note that body transformations are off for the tenant, when they are. The
  step's side is its phase: a step's settings carry no `direction`, so
  the editor hands a directional plugin's editor (Rewrite, Transform, Map,
  Script, Request, Validate) its settings with the side's direction
  (`Runner.side_direction/2`: `request` in Before, `answer` for the own
  Implementation steps, `response` in After; On error: the request) and drops it
  again from what the editor sends back.
  `pipelines` lists the tenant's other pipelines (`%{id, name, inputs,
  parameters}`, `inputs` the names each reads, `parameters` its
  declaration) and `calls_back` the ids of those that
  call this one back, directly or through others (the Call editor notes
  the cycle).

  A step editor reports a change with `Editor.notify_step_settings_changed/2`,
  which hands the editor `{:step_settings_changed, key, settings}` through
  `send_update/2`. A Script step's starter (`Plugins.Script.Starter`, key
  names only) is built from its input: its side's body of the preview
  exchange as the enabled steps the walk visits before it leave it
  (`Pipelines.Preview.step_input/4`); a Script step added from a picker
  gets it at once, and one whose editor asks with `Plugin.Editor.request_step_input/3`.

  A node with an error, from the live check of its fields or from the last
  save, is marked as a whole (`data-error`, a red border), and the save's
  message is shown in a red box under its header. Save refusals name the
  node by its step id or path (`"after step rewrite-1: …"`,
  `Pipelines.FlowCheck`); everything else goes above the form.

  A stored step whose plugin is not licensed, or not installed, is shown
  read-only with a note and can be moved, switched or removed, never
  edited.
  """

  use Phoenix.Component

  import AlterneraProxyWeb.AlterneraCoreComponents, only: [alternera_badge: 1]
  import AlterneraProxyWeb.Components.Disclosure, only: [disclosure_chevron: 1]
  import AlterneraProxyWeb.Components.Icon, only: [icon: 1]

  alias AlterneraProxy.Pipelines.Catalogue
  alias AlterneraProxy.Pipelines.PreviewUpstream
  alias AlterneraProxy.Pipelines.StepKinds
  alias AlterneraProxy.Plugin.Editor.LocationPicker
  alias AlterneraProxy.Settings.Defaults
  alias AlterneraProxyWeb.Components.PipelineExecutionComponents
  alias AlterneraProxyWeb.PipelinesLive.EditingPresence
  alias AlterneraProxyWeb.PipelinesLive.Editor.Sections
  alias AlterneraProxyWeb.PipelinesLive.Editor.StepBodies
  alias AlterneraProxyWeb.PipelinesLive.Editor.StepFields
  alias AlterneraProxyWeb.PipelinesLive.EditorTree
  alias AlterneraProxyWeb.PipelinesLive.ExchangePairs
  alias AlterneraProxyWeb.PipelinesLive.GuardText
  alias AlterneraProxyWeb.PipelinesLive.PreviewPanel

  # Whether a node is the pivot or the Try or cache around it.
  defp pinned?(node, ctx) do
    node.key == ctx.pivot_key or (ctx.pivot_try != nil and node.key == ctx.pivot_try.key) or
      (ctx.pivot_cache != nil and node.key == ctx.pivot_cache.key)
  end

  @doc """
  One node's card: a plugin step, a choice or a try.
  """
  attr :node, :map, required: true
  attr :index, :integer, required: true
  attr :last?, :boolean, required: true
  attr :section, :string, required: true
  attr :ctx, :map, required: true
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  def node_card(assigns) do
    %{node: node, ctx: ctx} = assigns
    info = Map.get(ctx.info, node.key, %{id: nil, path: node.key})

    error? =
      Map.has_key?(ctx.step_errors, node.key) or Map.has_key?(ctx.field_errors, node.key) or
        Map.has_key?(ctx.live_errors, node.key)

    assigns =
      assigns
      |> assign(:path, info.path)
      |> assign(:dom, assigns.dom_prefix <> "pipeline-step-" <> EditorTree.dom(info.path))
      |> assign(:effective_id, info.id)
      |> assign(:error?, error?)
      |> assign(:collapsed?, Map.get(node, :collapsed, false) and not error?)
      |> assign(:enabled?, EditorTree.enabled?(node))
      # The pivot and the Try and cache around it stay where they are: no
      # drag handle, no move up or down.
      |> assign(:pinned?, pinned?(node, ctx))
      # An opener in Before and its Close in After (`ExchangePairs`).
      |> assign(:pair, Map.get(ctx.pairs, node.key))
      |> assign(
        :accent,
        EditingPresence.node_accent(ctx.collab, Map.get(node, :doc_id), ring: not error?)
      )

    ~H"""
    <div
      id={@dom}
      data-palette-scope={@effective_id || @path}
      data-pipeline-step
      data-node-item
      data-node-key={@node.key}
      data-editing-node={Map.get(@node, :doc_id)}
      data-node-kind={@node.kind}
      data-plugin={Map.get(@node, :plugin)}
      data-path={@path}
      data-step-id={@effective_id}
      data-diff={@effective_id && @ctx.diff_marks.steps[@effective_id]}
      data-disabled={not @enabled? && "true"}
      data-collapsed={@collapsed? && "true"}
      data-error={@error? && "true"}
      class={
        [
          "p-3 border rounded-md",
          cond do
            @error? ->
              "border-red-400 ring-1 ring-red-400 bg-red-50/40 dark:border-red-500 dark:ring-red-500 dark:bg-red-900/10"

            not @enabled? ->
              "border-dashed border-gray-300 dark:border-gray-600 bg-gray-50 dark:bg-gray-900 opacity-70"

            @node.kind == :step ->
              "border-gray-200 dark:border-gray-700 bg-white dark:bg-gray-800"

            true ->
              "border-indigo-200 dark:border-indigo-800 bg-indigo-50/30 dark:bg-indigo-900/10"
          end,
          # Someone else is in this step: a left border and a ring in their
          # colour (an error keeps its red ring, the border still shows who).
          @accent
        ]
      }
      data-editing-others={@accent && "true"}
    >
      <div class={["flex items-center justify-between gap-2", not @collapsed? && "mb-2"]}>
        <span class="flex min-w-0 flex-1 items-center gap-2 text-sm font-medium text-gray-800 dark:text-gray-200">
          <span
            :if={not @pinned?}
            class="node-drag-handle cursor-move text-gray-400 hover:text-gray-700 dark:hover:text-gray-200"
            title="Drag to move"
            aria-hidden="true"
          >
            <.icon name="hero-bars-3" class="w-3.5 h-3.5" />
          </span>
          <button
            type="button"
            id={"#{@dom}-collapse"}
            phx-click="toggle_step_collapsed"
            phx-value-key={@node.key}
            phx-target={@ctx.myself}
            aria-controls={"#{@dom}-card-body"}
            aria-expanded={to_string(not @collapsed?)}
            aria-label={"#{@effective_id || "Step"} details"}
            title={if @collapsed?, do: "Expand this step", else: "Collapse this step"}
            class="p-0.5 -ml-0.5 text-gray-500 hover:text-gray-800 dark:text-gray-300 dark:hover:text-white"
          >
            <.disclosure_chevron open={not @collapsed?} size={:sm} />
          </button>
          <%!-- The title takes the header's free width and toggles the
               card like the chevron (a sibling of it, so a chevron click
               fires once), as the section headers do. It keeps its own
               width (`flex-[1_1_auto]`): the presence chips after it give
               way first (`EditingPresence.chips/1`), so a narrow header
               still shows the step's number, id and plugin. --%>
          <span
            id={"#{@dom}-title"}
            phx-click="toggle_step_collapsed"
            phx-value-key={@node.key}
            phx-target={@ctx.myself}
            class="min-w-[4rem] flex-[1_1_auto] truncate rounded px-1 -mx-1 py-0.5 cursor-pointer select-none hover:bg-gray-100 dark:hover:bg-gray-700"
          >
            {@index + 1}. {@effective_id} · {node_name(@node)}
            <span
              :if={guard_summary(@node)}
              id={"#{@dom}-guard-summary"}
              class="text-xs font-normal text-gray-500 dark:text-gray-300"
            >
              · {guard_summary(@node)}
            </span>
            <.alternera_badge
              :if={@pair && @pair.id != ""}
              id={"#{@dom}-pair"}
              color="indigo"
              title={pair_title(@pair)}
              class="font-normal font-mono"
            >
              {@pair.id}
            </.alternera_badge>
            <.outside_cue
              :if={@node.kind == :step and side_effect?(@node.plugin)}
              id={"#{@dom}-outside"}
            />
            <PipelineExecutionComponents.streaming_cue
              :if={@node.kind == :step and Map.has_key?(@ctx.streaming, @node.key)}
              dom={@dom}
              streams={Map.fetch!(@ctx.streaming, @node.key)}
            />
          </span>
          <EditingPresence.node_chips
            id={"#{@dom}-editing-clients"}
            node={Map.get(@node, :doc_id)}
            collab={@ctx.collab}
          />
          <Sections.folded_signals
            :if={@collapsed? and @node.kind != :step}
            dom={@dom}
            region={{:card, @node.key}}
            ctx={@ctx}
          />
          <StepFields.folded_note
            :if={@collapsed? and @node.kind == :step}
            dom={@dom}
            region={{:card, @node.key}}
            ctx={@ctx}
          />
          <%!-- The two state pills keep one line and, in a crowded header,
               shrink before the title (`shrink-[3]`, the title keeps 4rem)
               and end in an ellipsis; the tooltip has the whole text. --%>
          <span
            :if={not @enabled?}
            id={"#{@dom}-disabled"}
            title="Disabled"
            class="alternera-pill alternera-pill-gray inline-block min-w-[2rem] shrink-[3] truncate"
          >
            Disabled
          </span>
          <span
            :if={@node.kind == :step and Map.get(@node, :on_error) == "continue"}
            id={"#{@dom}-continues"}
            title="Goes on after a failure: a failure of this step is recorded and the exchange goes on"
            class="alternera-pill alternera-pill-amber inline-block min-w-[2rem] shrink-[3] truncate"
          >
            Goes on after a failure
          </span>
        </span>
        <div class="flex items-center gap-1">
          <button
            :if={not @pinned?}
            type="button"
            id={"#{@dom}-move-up"}
            phx-click="move_node"
            phx-value-key={@node.key}
            phx-value-direction="up"
            phx-target={@ctx.myself}
            disabled={@index == 0 or close_blocked?(@pair, :up?)}
            aria-label={"Move #{@effective_id} up"}
            class="p-1 text-gray-600 hover:text-gray-900 disabled:opacity-30 dark:text-gray-300 dark:hover:text-white"
          >
            <.icon name="hero-arrow-up" class="h-3 w-3" />
          </button>
          <button
            :if={not @pinned?}
            type="button"
            id={"#{@dom}-move-down"}
            phx-click="move_node"
            phx-value-key={@node.key}
            phx-value-direction="down"
            phx-target={@ctx.myself}
            disabled={@last? or close_blocked?(@pair, :down?)}
            aria-label={"Move #{@effective_id} down"}
            class="p-1 text-gray-600 hover:text-gray-900 disabled:opacity-30 dark:text-gray-300 dark:hover:text-white"
          >
            <.icon name="hero-arrow-down" class="h-3 w-3" />
          </button>
          <StepFields.step_enabled_switch
            dom={@dom}
            label={@effective_id || "Step"}
            node={@node}
            myself={@ctx.myself}
          />
          <button
            type="button"
            id={"#{@dom}-remove"}
            phx-click="remove_node"
            phx-value-key={@node.key}
            phx-target={@ctx.myself}
            data-confirm={remove_confirm(@node, @pair)}
            aria-label={"Remove #{@effective_id}"}
            class="p-1 text-red-600 hover:text-red-700 dark:text-red-400 dark:hover:text-red-300"
          >
            <.icon name="hero-trash" class="h-3 w-3" />
          </button>
        </div>
      </div>

      <.pair_line :if={@pair} dom={@dom} pair={@pair} ctx={@ctx} />

      <%!-- An error about a From or To shows at its row instead. --%>
      <StepFields.step_errors
        id={"#{@dom}-errors"}
        errors={
          @ctx.step_errors
          |> node_errors(@ctx.live_errors)
          |> StepFields.settings_errors(@node.key)
          |> Enum.reject(&LocationPicker.role_of_error/1)
        }
      />

      <.step_run
        :if={@node.kind == :step and side_effect?(@node.plugin) and is_binary(@effective_id)}
        step_id={@effective_id}
        run={@ctx.run}
        myself={@ctx.myself}
        dom_prefix={@dom_prefix}
      />

      <%!-- What an agent changed in this step, opened from its heading's
           pill (EditingPresence.node_chips/1). --%>
      <EditingPresence.node_mark_panel
        id={"#{@dom}-mark-panel"}
        node={Map.get(@node, :doc_id)}
        collab={@ctx.collab}
      />

      <p
        :if={@collapsed? and node_description(@node)}
        id={"#{@dom}-summary"}
        class="mt-1 ml-5 truncate text-xs text-gray-500 dark:text-gray-300"
      >
        {node_description(@node)}
      </p>

      <%!-- Collapsed, the body is hidden, not dropped: a step editor (a live
           component, with the Lua editor's hook) keeps its state. --%>
      <div id={"#{@dom}-card-body"} class={@collapsed? && "hidden"}>
        <StepFields.step_meta
          dom={@dom}
          node={Map.get(@node, :doc_id)}
          collab={@ctx.collab}
          error?={Map.has_key?(@ctx.field_errors, @node.key)}
        >
          <StepFields.step_id_field
            dom={@dom}
            node={@node}
            placeholder={@effective_id}
            error={StepFields.field_error(@ctx.field_errors, @node.key, :id)}
            collab={@ctx.collab}
            myself={@ctx.myself}
          />
          <StepFields.step_description_field
            dom={@dom}
            node={@node}
            error={StepFields.field_error(@ctx.field_errors, @node.key, :description)}
            collab={@ctx.collab}
            myself={@ctx.myself}
          />
        </StepFields.step_meta>

        <%= case @node.kind do %>
          <% :step -> %>
            <StepBodies.step_body
              node={@node}
              dom={@dom}
              section={@section}
              ctx={@ctx}
              effective_id={@effective_id}
              dom_prefix={@dom_prefix}
            />
            <StepBodies.inline_steps
              :if={EditorTree.inline_loop?(@node)}
              node={@node}
              dom={@dom}
              path={@path}
              section={@section}
              ctx={@ctx}
              dom_prefix={@dom_prefix}
            />
          <% :choice -> %>
            <StepBodies.choice_body
              node={@node}
              dom={@dom}
              path={@path}
              section={@section}
              ctx={@ctx}
              dom_prefix={@dom_prefix}
            />
          <% :try -> %>
            <StepBodies.try_body
              node={@node}
              dom={@dom}
              path={@path}
              section={@section}
              ctx={@ctx}
              dom_prefix={@dom_prefix}
            />
          <% :cache -> %>
            <StepBodies.cache_body
              node={@node}
              dom={@dom}
              path={@path}
              section={@section}
              ctx={@ctx}
              dom_prefix={@dom_prefix}
            />
          <% guard when guard in [:throttle, :circuit_breaker] -> %>
            <StepBodies.guard_body
              node={@node}
              dom={@dom}
              path={@path}
              section={@section}
              ctx={@ctx}
              dom_prefix={@dom_prefix}
            />
        <% end %>
      </div>
    </div>
    """
  end

  @doc """
  The upstream call in the pivot's card, drawn by
  `PreviewPanel.upstream_node/1` as in the preview (`title` nil on an
  Upstream card, whose title says it). On a Continue card (`kind`
  `:continue`) it is "Inner pipelines, then the upstream", the response
  After runs on, with no call of its own. For an Upstream, Call upstream now
  (Call again once called; not when a step answers locally; confirmed
  for a method that is not safe) and, once called, Use the recording
  again (Forget).
  """
  attr :run, :map, required: true
  attr :myself, :any, required: true
  attr :title, :string, default: "Upstream"
  attr :kind, :atom, default: :upstream
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  def upstream_node(assigns) do
    %{run: run} = assigns
    key = PreviewUpstream.key()
    upstream = run.upstream

    assigns =
      assigns
      |> assign(:upstream, upstream)
      |> assign(:running?, run.running == key)
      |> assign(:called?, is_map(upstream) and upstream.state == "called")
      |> assign(:callable?, is_map(upstream) and upstream.playable? == true)
      |> assign(:hold_max, Defaults.in_memory_hold_max_bytes())
      |> assign(
        :error,
        case run.run_error do
          %{step_id: ^key, message: message} -> message
          _other -> upstream && Map.get(upstream, :play_error)
        end
      )

    ~H"""
    <PreviewPanel.upstream_node
      id={@dom_prefix <> "pipeline-upstream-node"}
      prefix={@dom_prefix <> "pipeline-upstream"}
      title={@title}
      kind={@kind}
      upstream={@upstream}
      recorded={@run.recorded}
      current_user={@run.current_user}
      hint={
        (@kind == :upstream and not @run.read_only) &&
          "Call upstream now sends this request to #{PreviewPanel.upstream_host(@upstream)} once and uses its answer instead of the recording."
      }
      stale_tail={not @run.read_only && "Call upstream now to get a fresh response."}
    >
      <:actions :if={
        @kind == :upstream and not @run.read_only and
          (is_nil(@upstream) or @upstream.state not in ["answered", "no_upstream"])
      }>
        <button
          type="button"
          id={@dom_prefix <> "pipeline-upstream-call"}
          phx-click="run_step"
          phx-value-step-id={PreviewUpstream.key()}
          phx-target={@myself}
          disabled={not @run.can_call or not @callable? or not is_nil(@run.running)}
          data-running={@running? && "true"}
          data-confirm={
            @upstream && not @upstream.safe_method? &&
              "This sends #{PreviewPanel.upstream_call(@upstream.forwarded)} to the upstream again. Continue?"
          }
          title={
            cond do
              not @run.can_call ->
                "Link an exchange first: the call sends its request as the steps above leave it"

              not @callable? ->
                upstream_uncallable(@upstream)

              @running? ->
                "Sending the request to the upstream"

              true ->
                "Send the request as the steps above leave it to the upstream, and run the steps below on its response"
            end
          }
          class="alternera-btn alternera-btn-secondary alternera-btn-xs"
        >
          <%= cond do %>
            <% @running? -> %>
              <.icon name="hero-arrow-path" class="w-3.5 h-3.5 mr-1 animate-spin" /> Calling…
            <% @called? -> %>
              <.icon name="hero-play" class="w-3.5 h-3.5 mr-1" /> Call again
            <% true -> %>
              <.icon name="hero-play" class="w-3.5 h-3.5 mr-1" /> Call upstream now
          <% end %>
        </button>
        <button
          :if={@called?}
          type="button"
          id={@dom_prefix <> "pipeline-upstream-forget"}
          phx-click="forget_step_output"
          phx-value-step-id={PreviewUpstream.key()}
          phx-target={@myself}
          title="Forget the response of your call: the steps below run on the recorded one again"
          class="text-blue-600 hover:text-blue-800 hover:underline dark:text-blue-400 dark:hover:text-blue-300"
        >
          Use the recording again
        </button>
      </:actions>
      <:cut_action :if={@kind == :upstream and not @run.read_only and @callable? and @run.can_call}>
        <button
          type="button"
          id={@dom_prefix <> "pipeline-upstream-cut-call"}
          phx-click="run_step"
          phx-value-step-id={PreviewUpstream.key()}
          phx-target={@myself}
          disabled={not is_nil(@run.running)}
          data-confirm={
            not @upstream.safe_method? &&
              "This sends #{PreviewPanel.upstream_call(@upstream.forwarded)} to the upstream again. Continue?"
          }
          title="Send the request as the steps above leave it to the upstream, and run the steps below on its response"
          class="alternera-btn alternera-btn-secondary alternera-btn-xs"
        >
          <%= if @running? do %>
            <.icon name="hero-arrow-path" class="w-3.5 h-3.5 mr-1 animate-spin" /> Calling…
          <% else %>
            <.icon name="hero-play" class="w-3.5 h-3.5 mr-1" /> Call upstream now
          <% end %>
        </button>
        <span>
          gets the whole response, up to {AlterneraProxyWeb.CoreComponents.format_bytes(@hold_max)}, and the preview runs the steps below on it.
        </span>
      </:cut_action>
      <p
        :if={@error}
        id={@dom_prefix <> "pipeline-upstream-call-error"}
        role="alert"
        class="mt-1 ml-6 text-xs text-red-700 dark:text-red-400 break-words"
      >
        {@error}
      </p>
    </PreviewPanel.upstream_node>
    """
  end

  defp upstream_uncallable(%{unplayable_reason: reason}) when is_binary(reason),
    do: "Cannot call: " <> reason

  defp upstream_uncallable(_upstream), do: "No exchange to call the upstream against"

  @doc "Run's label for a step that reaches outside: Run, or Run again once it has an output."
  @spec run_label(boolean()) :: String.t()
  def run_label(true = _output?), do: "Run again"
  def run_label(false), do: "Run"

  @doc "Run's title for a step that reaches outside, while its call is sent or not."
  @spec run_title(boolean()) :: String.t()
  def run_title(true = _running?), do: "Sending the step's call"

  def run_title(false),
    do: "Send this step's call for real, record it, and keep its output for later previews"

  # A step that reaches outside: what its dry run uses
  # (`PipelineExecutionComponents.output_state_badge/1`), Run (Run again
  # once it has an output) and Use the recorded call (editors only), the
  # error of the last try, then the output saved for it, as the preview
  # judges it (`PreviewRuntime.card_outputs/2`), with why it is stale. Under the card's header, so a
  # collapsed card shows it too. The flow view's step details show it too
  # (`FlowRuns.controls/1`).
  attr :step_id, :string, required: true
  attr :run, :map, required: true
  attr :myself, :any, required: true
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  def step_run(assigns) do
    %{run: run, step_id: step_id} = assigns

    assigns =
      assigns
      |> assign(:running?, run.running == step_id)
      |> assign(:recorded?, Map.has_key?(run.recorded_calls, step_id))
      |> assign(:saved, Map.get(run.outputs, step_id))
      |> assign(
        :error,
        case run.run_error do
          %{step_id: ^step_id, message: message} -> message
          _other -> nil
        end
      )

    ~H"""
    <div
      id={"#{@dom_prefix}pipeline-step-run-row-#{@step_id}"}
      class="mb-2 space-y-1 rounded border border-gray-200 bg-gray-50 px-2 py-1.5 text-xs dark:border-gray-700 dark:bg-gray-900/40"
    >
      <div class="flex flex-wrap items-center gap-2">
        <PipelineExecutionComponents.output_state_badge
          id={"#{@dom_prefix}pipeline-step-state-#{@step_id}"}
          saved={@saved}
        />
        <button
          :if={not @run.read_only}
          type="button"
          id={"#{@dom_prefix}pipeline-step-run-#{@step_id}"}
          phx-click="run_step"
          phx-value-step-id={@step_id}
          phx-target={@myself}
          disabled={not @run.can_run or not is_nil(@run.running)}
          data-running={@running? && "true"}
          title={
            if @run.can_run,
              do: run_title(@running?),
              else: "Save the pipeline first: a step's run output is kept on the saved pipeline"
          }
          class="alternera-btn alternera-btn-secondary alternera-btn-xs"
        >
          <%= if @running? do %>
            <.icon name="hero-arrow-path" class="w-3.5 h-3.5 mr-1 animate-spin" /> Running…
          <% else %>
            <.icon name="hero-play" class="w-3.5 h-3.5 mr-1" /> {run_label(@saved != nil)}
          <% end %>
        </button>
        <button
          :if={not @run.read_only and @recorded?}
          type="button"
          id={"#{@dom_prefix}pipeline-step-run-use-recorded-#{@step_id}"}
          phx-click="use_recorded_call"
          phx-value-step-id={@step_id}
          phx-target={@myself}
          disabled={not @run.can_run or not is_nil(@run.running)}
          title="Keep, as this step's output, the call it made when the preview's exchange went through the pipeline. Sends nothing."
          class="text-blue-600 hover:text-blue-800 hover:underline disabled:opacity-50 disabled:cursor-not-allowed disabled:no-underline dark:text-blue-400 dark:hover:text-blue-300"
        >
          Use the recorded call
        </button>
      </div>
      <p
        :if={@error}
        id={"#{@dom_prefix}pipeline-step-run-error-#{@step_id}"}
        role="alert"
        class="text-red-700 dark:text-red-400 break-words"
      >
        {@error}
      </p>
      <PreviewPanel.saved_output
        :if={@saved}
        ids={
          %{
            line: "#{@dom_prefix}pipeline-step-output-#{@step_id}",
            stale_reason: "#{@dom_prefix}pipeline-step-stale-reason-#{@step_id}",
            exchange: "#{@dom_prefix}pipeline-step-output-exchange-#{@step_id}",
            dropped: "#{@dom_prefix}pipeline-step-output-dropped-#{@step_id}"
          }
        }
        saved={@saved}
        current_user={@run.current_user}
      >
        <:actions>
          <button
            :if={not @run.read_only}
            type="button"
            id={"#{@dom_prefix}pipeline-step-output-forget-#{@step_id}"}
            phx-click="forget_step_output"
            phx-value-step-id={@step_id}
            phx-target={@myself}
            title="Forget this output: the step runs dry again in the preview"
            class="text-red-600 hover:text-red-800 dark:text-red-400 dark:hover:text-red-300"
          >
            Forget
          </button>
        </:actions>
      </PreviewPanel.saved_output>
    </div>
    """
  end

  # The cue that a step's plugin reaches outside the proxy (D9): one muted
  # icon beside its name, nothing louder.
  attr :id, :string, required: true

  defp outside_cue(assigns) do
    ~H"""
    <span
      id={@id}
      data-outside
      title="Reaches outside the proxy"
      aria-label="Reaches outside the proxy"
      role="img"
      class="inline-flex align-middle ml-0.5"
    >
      <.icon name="hero-globe-alt" class="w-3.5 h-3.5 text-amber-600 dark:text-amber-400" />
    </span>
    """
  end

  defp side_effect?(plugin_id) when is_binary(plugin_id) do
    case StepKinds.fetch(plugin_id) do
      {:ok, module} -> Catalogue.side_effect?(module)
      _error -> false
    end
  end

  defp side_effect?(_plugin_id), do: false

  defp node_name(%{kind: :choice}), do: "Choice"
  defp node_name(%{kind: :try}), do: "Try"
  defp node_name(%{kind: :cache}), do: "Cache"

  defp node_name(%{kind: kind}) when kind in [:throttle, :circuit_breaker],
    do: GuardText.name(kind)

  defp node_name(%{plugin: plugin}), do: plugin_name(plugin)

  # A throttle's or breaker's settings in a line, after its name.
  defp guard_summary(%{kind: kind, guard: guard}) when kind in [:throttle, :circuit_breaker],
    do: GuardText.summary(kind, guard)

  defp guard_summary(_node), do: nil

  # A Close never moves past another (`ExchangePairs`).
  defp close_blocked?(%{role: :close} = pair, way), do: not Map.fetch!(pair, way)
  defp close_blocked?(_pair, _way), do: false

  # The Remove button's question: a container with all it holds, a pair
  # as one (`ExchangePairs`), else none.
  defp remove_confirm(%{kind: :step} = node, nil) do
    if EditorTree.inline_loop?(node), do: "Remove this #{node_name(node)} and everything in it?"
  end

  defp remove_confirm(_node, %{role: :opener, partner: close}) when is_binary(close),
    do: "Remove this step and its Close in After?"

  defp remove_confirm(_node, %{role: :close, partner: opener, id: id}) when is_binary(opener),
    do: "Remove this Close and its step #{id} in Before?"

  defp remove_confirm(%{kind: :step}, _pair), do: nil
  defp remove_confirm(node, _pair), do: "Remove this #{node_name(node)} and everything in it?"

  defp pair_title(%{role: :opener, id: id}),
    do: "Opens the rest of the exchange; Close #{id} in After closes it"

  defp pair_title(%{role: :close, id: id}), do: "Closes #{id}, the step in Before it pairs with"

  # Under an opener's or a Close's header: what the pair does here, and a
  # link to the other half.
  attr :dom, :string, required: true
  attr :pair, :map, required: true
  attr :ctx, :map, required: true

  defp pair_line(assigns) do
    ~H"""
    <p id={"#{@dom}-pair-line"} class="mb-2 ml-5 text-xs text-gray-600 dark:text-gray-300">
      <%= case @pair.role do %>
        <% :opener -> %>
          {ExchangePairs.opener_holds(@pair.kind)}
          <button
            :if={@pair.partner}
            type="button"
            id={"#{@dom}-pair-link"}
            phx-click="reveal_node"
            phx-value-key={@pair.partner}
            phx-target={@ctx.myself}
            class="text-blue-600 hover:underline dark:text-blue-400"
          >
            Go to its Close
          </button>
          <span :if={!@pair.partner} class="text-red-600 dark:text-red-400">
            Its Close is missing from After.
          </span>
        <% :close -> %>
          Close {@pair.id}: {ExchangePairs.close_does(@pair.kind)}. After steps above it run inside, those below outside. {ExchangePairs.close_lands(
            @pair.kind,
            Map.get(@pair, :on_refusal)
          )}
          <button
            :if={@pair.partner}
            type="button"
            id={"#{@dom}-pair-link"}
            phx-click="reveal_node"
            phx-value-key={@pair.partner}
            phx-target={@ctx.myself}
            class="text-blue-600 hover:underline dark:text-blue-400"
          >
            Go to its step in Before
          </button>
          <span :if={!@pair.partner} class="text-red-600 dark:text-red-400">
            No step {@pair.id} in Before.
          </span>
      <% end %>
    </p>
    """
  end

  # The description a collapsed node shows under its header, nil for none.
  defp node_description(node) do
    case node |> Map.get(:description) |> to_string() |> String.trim() do
      "" -> nil
      description -> description
    end
  end

  defp plugin_name(id) do
    case StepKinds.fetch(id) do
      {:ok, plugin} -> StepKinds.meta(plugin).name
      :error -> id
    end
  end

  # The save's refusals and the session's live check, per node: the card's
  # error box shows both.
  defp node_errors(step_errors, session_errors) do
    Map.merge(session_errors, step_errors, fn _key, live, saved -> Enum.uniq(saved ++ live) end)
  end
end
