defmodule AlterneraProxyWeb.PipelinesLive.Editor.Sections do
  @moduledoc """
  The pipeline editor's steps column (`PipelinesLive.Editor`): the four
  sections, Before, Implementation, After and On error, each under its
  sticky header with its note and **Add step...** picker
  (`pipeline_sections/1`), and the node lists inside them and inside the
  containers (`node_list/1`), each a drop target of the `SortableNodes`
  hook with its pickers (`add_row`). `pipeline_sections/1` also builds
  the `ctx` every node card reads (`Editor.NodeCard`, `Editor.StepBodies`):
  the node ids save gives, the earlier steps each may read, the live and
  saved errors of its fields, the streaming cues, the pivot and where
  one may be added.

  Function components only: the editor's events go to the editor, whose
  `myself` comes in as `myself` and travels in `ctx`.

  ## The sections

  Before runs on the request (request targets only), After on the
  response, whichever made it (response targets). Implementation says
  where the response comes from and is a list like the others: while it
  is empty its picker offers **Continue** and **Upstream** first (their
  own optgroup, "Where the response comes from"; Upstream left out while
  the host reaches only an answer-only site, `SiteUpstream.site/3`, held
  in `site`), then the other plugins and the containers. Own steps there
  make the response (`answer` direction: response targets offered), and
  the picker then offers the other plugins only. A pivot (a Continue or
  Upstream step, or a Try whose only step is one) stands alone: the
  section has no picker then (`Events`' `add_container/3` refuses a
  container there too). Inside a Try that is Implementation's only node, the Try's
  picker offers Continue and Upstream while its steps are empty.

  The response cache (a cache whose only step is the Upstream, alone in
  Implementation or in its Try) is made from the Upstream card: its
  "Cache its response" (`#pipeline-upstream-add-cache`, event
  `cache_upstream`, shown on the pivot Upstream when no cache is around
  it and the editor is writable) wraps the Upstream as it is (key, id,
  settings, enabled state) in a new cache with every default
  (`EditorTree.cache_pivot_upstream/1`), where it stands. The cache card
  then shows the response rules and "Remove the cache"
  (`#pipeline-cache-unwrap-<path>`, event `uncache_upstream`), which puts
  the bare Upstream back (`EditorTree.uncache_pivot_upstream/2`). Both
  are ordinary draft changes. Continue is never cached, so its card has
  no such button. Switching kind is delete and add. `#pipeline-section-implementation`
  carries `data-state`: the pivot's kind, else `none` when an own step can
  make the response (`Pipelines.Runner.produces_response?/1`), else
  `empty`, with a warning (`#pipeline-implementation-empty`): nothing
  makes the response yet, or requests fail `no_response`. A private
  pipeline gets no such warning: no request reaches it.

  The pivot is an ordinary step card (no drag handle, no move up or
  down): Id & description, then in place of a plugin form the call
  (`PreviewPanel.upstream_node/1`, with Call upstream now and Use the
  recording again, without its own Upstream title on an Upstream card),
  then Advanced. The
  pivot plugins are offered in no other picker, and the pivot never
  leaves Implementation (`EditorTree.move/4`).

  A blank new pipeline starts with an empty Implementation
  (`PipelineEditorHost.blank_pipeline/1`), whose picker offers Continue,
  Upstream and own steps; one made from an exchange starts with that
  door's default (`Flow.default_implementation/1`). Typing the host
  pattern changes no section.

  ## The tree

  The editor holds the sections and On error as trees of node maps
  (`PipelinesLive.EditorTree`), every node with a key that stays with it
  when it moves; every event names a node by its key. DOM ids derive from
  the node's path (`pipeline-step-<path>`, the path's `/` and `:` as `-`:
  `pipeline-step-before-0`, `pipeline-step-after-2-branch-0-1`),
  so they follow the node where it sits; a step's plugin editor keeps its
  LiveComponent id (`pipeline-step-editor-<key>`) and gets the path-based
  prefix as `prefix`.

  Each list (a section, On error, a branch's steps, a choice's
  **Otherwise**, a try's **Try**, a catch's steps) has an **Add step...**
  picker (`AlterneraProxy.Pipelines.StepKinds.available/0`, each plugin only on the
  sides its `sides/0` names: Configuration on the request only)
  whose last entries, **Choice**, **Try** and **Cache**, add a container: a
  section's in its header, which stays in view while the section scrolls,
  a nested list's under it. A section folds to its header
  (`toggle_section_collapsed` from the chevron or a click on the
  header's title block, the editor's own state in `collapsed_sections`);
  a section with no steps opens folded, and adding a node to a folded
  section unfolds it. A node moves one place up or
  down within its list, and by drag and drop (the `SortableNodes` hook,
  `drop_node`) to any place of any list, a container's own lists apart.

  A branch or catch folds to its header row on its chevron or title
  (`toggle_part_collapsed`, `:collapsed` on the part, never saved), the
  row then summing up its conditions and steps.

  A section's header has a ⋮ menu (`Sections.fold_menu`, `Editor.Folds`)
  with Collapse and Expand for each kind of fold its cards have, at any
  depth: the cards and the branches, catches and Otherwise lists on the
  server (`fold_section` with `section`, `what` "steps" or "parts" and
  `collapsed`, which also opens the section), and the Id & description,
  Configuration and Advanced disclosures inside the cards on the client
  (a `rp:pipeline-fold` event on the section's body, which the
  `PipelineFolds` hook answers by running each toggle's own command). The
  hook remembers every fold but a section's in `localStorage`, one entry
  per pipeline (`alternera-pipeline-folds:<pipeline id>`), keyed by step id: the
  server pushes each card and part fold as `pipeline_folds`, the hook
  records the disclosures itself, and on mount it sends the folded cards
  and parts back as `restore_folds` (a read-only editor answers it too;
  an id the tree does not hold is logged at debug and left out) and
  replays the disclosures it remembers.

  `reveal_step` (`{id, ref}`, from the page's `?step=<step id>` param;
  the editor's node key is taken too) unfolds that node, every container and branch or catch around
  it and its section, and pushes `pipeline_scroll_to_node` with
  `flash: true`, once per ref and for this user only: the editing focus
  does not move. An id the tree does not hold is logged and changes
  nothing.

  A choice holds branches, each with an optional Id and Description of
  its own behind an "Id & description" toggle (`set_branch_id`,
  `set_branch_description`; the id is a slug, unique within the choice,
  shown after "Branch N"), its **When** conditions (the condition
  editor, `Components.ConditionEditor`, as for the match: head conditions,
  variables, the response status in After and On error, the error) and its
  steps; **Add otherwise** adds the **Otherwise** list, which can be
  removed again. A try holds its **Try** list and catches, each with
  **Errors** (error types, comma separated; empty: any), **When**
  conditions, its steps and **Then** (**Continue** or **Propagate**).
  A cache holds its steps and its settings (`set_cache_field`, one field
  per input: **Key**, **TTL**, **Store**, **Wait** and the three
  **Limits**, each blank at its default) and two condition lists edited
  like a branch's When, **Skip the lookup when** and **Keep the result
  only when**; in an editing session each setting travels as a
  `set_cache` operation (`Editing.Diff`). A cache whose only step is the
  Upstream step, alone in Implementation or alone in a Try there, is the
  response cache: its empty steps offer Upstream (never Continue) as an
  empty Try's do, it stays pinned with the pivot, and its panel adds the
  **Response rules** (`response`: **Statuses** through
  `set_cache_field`, three checkboxes through `set_cache_rule`).
  """

  use Phoenix.Component

  import AlterneraProxyWeb.Components.ActionsMenu, only: [actions_menu: 1]
  import AlterneraProxyWeb.Components.Callout, only: [callout: 1]
  import AlterneraProxyWeb.Components.Disclosure, only: [disclosure_chevron: 1]
  import AlterneraProxyWeb.Components.HelpLink, only: [help_link: 1]
  import AlterneraProxyWeb.Components.Icon, only: [icon: 1]

  require Logger

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Pipelines.CallAnswers
  alias AlterneraProxy.Pipelines.Catalogue
  alias AlterneraProxy.Pipelines.ConfiguredBy
  alias AlterneraProxy.Pipelines.Raises
  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.SharedNames
  alias AlterneraProxy.Pipelines.StepKinds
  alias AlterneraProxy.Settings
  alias AlterneraProxyWeb.PipelinesLive.EditingInside
  alias AlterneraProxyWeb.PipelinesLive.EditingPresence
  alias AlterneraProxyWeb.PipelinesLive.Editor.Draft
  alias AlterneraProxyWeb.PipelinesLive.Editor.Folds
  alias AlterneraProxyWeb.PipelinesLive.Editor.Layout
  alias AlterneraProxyWeb.PipelinesLive.Editor.NodeCard
  alias AlterneraProxyWeb.PipelinesLive.Editor.StepFields
  alias AlterneraProxyWeb.PipelinesLive.EditorTree
  alias AlterneraProxyWeb.PipelinesLive.ExchangePairs
  alias AlterneraProxyWeb.PipelinesLive.GuardText
  alias AlterneraProxyWeb.PipelinesLive.OnErrorRaises
  alias AlterneraProxyWeb.PipelinesLive.ResponsesList
  alias Phoenix.LiveView.JS

  @section_titles %{
    "before" => "Before",
    "implementation" => "Implementation",
    "after" => "After",
    "on_error" => "On error"
  }

  # The folds a section's ⋮ menu offers (`Editor.Folds`), as its items
  # name them; cards and parts fold on the server, the rest on the client.
  @fold_labels %{
    "steps" => "steps",
    "parts" => "branches & catches",
    "meta" => "Id & description",
    "configuration" => "configuration",
    "advanced" => "advanced"
  }
  @server_folds ["steps", "parts"]

  @section_notes %{
    "before" => "Runs on the request, on its way in.",
    "implementation" => "Where the response comes from.",
    "after" => "Runs on the response, on its way out.",
    "on_error" =>
      "Steps run when an error no try caught reaches the pipeline, in the phase it happened in; they can read the error and answer with Respond."
  }

  # Each section's colour: the rail down its left edge, the sticky header
  # band and its title, so the section a step sits in reads at a glance
  # however far the list scrolls. Literal class strings, as Tailwind needs.
  @section_styles %{
    "before" => %{
      rail: "border-sky-400 dark:border-sky-600",
      head:
        "bg-sky-50 dark:bg-gray-800 hover:bg-sky-100 dark:hover:bg-gray-700/60 border-sky-200 dark:border-sky-900",
      title: "text-sky-900 dark:text-sky-300",
      dot: "bg-sky-500"
    },
    "implementation" => %{
      rail: "border-violet-400 dark:border-violet-600",
      head:
        "bg-violet-50 dark:bg-gray-800 hover:bg-violet-100 dark:hover:bg-gray-700/60 border-violet-200 dark:border-violet-900",
      title: "text-violet-900 dark:text-violet-300",
      dot: "bg-violet-500"
    },
    "after" => %{
      rail: "border-emerald-400 dark:border-emerald-600",
      head:
        "bg-emerald-50 dark:bg-gray-800 hover:bg-emerald-100 dark:hover:bg-gray-700/60 border-emerald-200 dark:border-emerald-900",
      title: "text-emerald-900 dark:text-emerald-300",
      dot: "bg-emerald-500"
    },
    "on_error" => %{
      rail: "border-amber-400 dark:border-amber-600",
      head:
        "bg-amber-50 dark:bg-gray-800 hover:bg-amber-100 dark:hover:bg-gray-700/60 border-amber-200 dark:border-amber-900",
      title: "text-amber-900 dark:text-amber-300",
      dot: "bg-amber-500"
    }
  }

  @doc """
  The sections and On error, each a list of nodes with its picker, and
  Implementation's mode control. Everything a node needs from the editor
  travels in `ctx`.
  """
  attr :sections, :map, required: true
  attr :previous, :map, required: true
  attr :step_errors, :map, required: true
  attr :tenant_id, :string, default: nil
  attr :read_only, :boolean, required: true
  attr :json_paths, :map, required: true
  attr :name_hints, :map, required: true
  attr :step_input?, :boolean, required: true

  attr :exchange_id, :string,
    default: nil,
    doc: "the preview's exchange; a Call step's Edit link carries it to the called pipeline"

  attr :proxy_user_options, :list, default: []
  attr :call_targets, :list, default: []
  attr :granted_proxy_users, :list, default: []

  attr :current_user_id, :any,
    default: nil,
    doc: "the signed-in user's id, a step editor's `current_user_id`"

  attr :store_names, :list,
    default: [],
    doc: "the tenant's store names (`StoreRefs.tenant_names/1`), a step editor's `store_names`"

  attr :api_definitions, :list,
    default: [],
    doc:
      "the tenant's API definitions (`ApiDefinitions.StepSettings.editor_list/1`), a step editor's `api_definitions`"

  attr :shared_names, :map,
    default: %{},
    doc:
      "the names the tenant's other pipelines share state under (`SharedNames.by_plugin/1`), for a step editor's `shared_names`"

  attr :configured_by, :map,
    default: %{},
    doc:
      "the Configuration steps of the tenant's other pipelines that set plugins' settings (`ConfiguredBy.by_plugin/1`)"

  attr :responses_around, :list,
    default: [],
    doc: "what the pipelines that can wrap this one answer (`Responses.around/2`)"

  attr :responses_proxy, :list,
    default: [],
    doc: "what the proxy answers itself for this pipeline's requests (`Responses.proxy/2`)"

  attr :pipeline_id, :string, default: nil

  attr :cascade, :map,
    default: %{},
    doc:
      "the draft's `priority` and `name`, its place in the cascade: a step on the request head lists no Configuration step of a pipeline after it (`ConfiguredBy.cut/2`)"

  attr :over_limit, :string,
    default: nil,
    doc: "the form's Over the limit: what the body steps make of a body not held"

  attr :collapsed_sections, :any, required: true
  attr :variables_licensed?, :boolean, default: false
  attr :site, :atom, default: :forward
  attr :private?, :boolean, default: false, doc: "the draft is a private pipeline"
  attr :myself, :any, required: true
  attr :collab, :map, default: nil, doc: "the editing session's clients (`collab/1`)"

  attr :notes, :map,
    default: %{},
    doc: "what another client just did inside a folded section or card, by region"

  attr :live_errors, :map,
    default: %{},
    doc:
      "the editing session's save check, by node key: shown on the card, not handed to the step editor"

  attr :var_refs, :map,
    default: %{reads: [], unknown: []},
    doc:
      "the variables the steps read and those of them nothing sets (`PreviewFields.var_refs/1`)"

  attr :step_refs, :map,
    default: %{reads: [], any?: false},
    doc: "the step outputs the steps read of each other (`VarRefs.step_reads/1`)"

  attr :run, :map,
    required: true,
    doc:
      "what a step that reaches outside shows on its card: Run's state and the step's saved output"

  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  attr :deadline_ms, :any,
    default: nil,
    doc: "the form's Deadline, for the any-step errors On error's list names"

  attr :diff_marks, :map,
    default: %{steps: %{}, sections: []},
    doc:
      "the flow's History comparison in Parallel (`FlowParallel`): step id => `added`, `changed` or `moved`, and the sections holding one"

  def pipeline_sections(assigns) do
    sections = assigns.sections
    info = Draft.node_info(sections, assigns.previous)
    stored = Draft.stored_sections(sections)
    draft = stored_draft(stored, assigns)
    raises = Raises.of(draft)

    ctx = %{
      info: info,
      diff_marks: assigns.diff_marks,
      steps_before: readable_steps(sections, info),
      step_errors: assigns.step_errors,
      field_errors: field_errors(sections, assigns.step_errors),
      tenant_id: assigns.tenant_id,
      read_only: assigns.read_only,
      json_paths: assigns.json_paths,
      # The variables as the sections stand now, not as last saved.
      name_hints: Map.put(assigns.name_hints || %{}, :vars, Draft.var_hints(sections)),
      error_keys: EditorTree.error_handling_keys(sections),
      store_names: assigns.store_names,
      current_user_id: assigns.current_user_id,
      api_definitions: assigns.api_definitions,
      shared_names: assigns.shared_names,
      shared_names_here: SharedNames.in_lists(stored),
      configured_by: assigns.configured_by,
      configured_here: ConfiguredBy.walk(stored),
      # Where the other pipelines' Configuration steps are cut for a step
      # on the request head (`ConfiguredBy.cut/2`), and those steps' ids.
      configured_cut: ConfiguredBy.cut(true, Map.merge(stored, assigns.cascade)),
      head_ids: Draft.head_step_ids(stored),
      step_input?: assigns.step_input?,
      exchange_id: assigns.exchange_id,
      body_note_key: body_note_key(sections),
      streaming: Draft.streaming_cues(sections),
      as_recorded: as_recorded_keys(sections),
      body_transformations?: Settings.body_transformations_enabled?(assigns.tenant_id),
      over_limit: assigns.over_limit,
      available: StepKinds.available(),
      proxy_user_options: assigns.proxy_user_options,
      call_targets:
        Enum.map(
          assigns.call_targets,
          &Map.take(&1, [:id, :name, :private?, :inputs, :parameters])
        ),
      calls_back: calls_back(assigns.call_targets, assigns.pipeline_id),
      granted_proxy_users: assigns.granted_proxy_users,
      pipeline_id: assigns.pipeline_id,
      pivot_key: EditorTree.pivot_key(sections),
      pivot_try: EditorTree.pivot_try(sections),
      pivot_cache: EditorTree.pivot_cache(sections),
      pivot_lists: pivot_lists(sections),
      pivot_state: pivot_state(sections, assigns.call_targets),
      pivot_place: EditorTree.pivot_place(sections),
      opener_lists: EditorTree.opener_lists(sections),
      before_lists: [
        "before" | Enum.flat_map(sections["before"] || [], &EditorTree.inner_list_keys/1)
      ],
      pairs: ExchangePairs.sections_pairs(sections),
      raises: OnErrorRaises.summary(draft, raises),
      responses:
        ResponsesList.summary(
          draft,
          assigns.responses_around,
          assigns.responses_proxy,
          raises,
          assigns.tenant_id
        ),
      raises_source_attrs: raises_source_attrs(info, assigns.myself),
      private?: assigns.private?,
      cache_ids: cache_ids(sections, info),
      site: assigns.site,
      run: assigns.run,
      collab: assigns.collab,
      places: EditingInside.places(sections),
      notes: assigns.notes,
      live_errors: assigns.live_errors,
      myself: assigns.myself,
      dom_prefix: assigns.dom_prefix
    }

    assigns =
      assigns
      |> assign(:ctx, ctx)
      |> assign(:names, EditorTree.section_names())

    # What each section's ⋮ menu folds (`Editor.Folds`): a read-only
    # editor folds no card or part (those are its events), only the
    # disclosures, on the client.
    assigns =
      assign(
        assigns,
        :fold_kinds,
        Map.new(assigns.names, fn name ->
          kinds = Folds.kinds(sections, name)
          {name, if(assigns.read_only, do: kinds -- @server_folds, else: kinds)}
        end)
      )

    ~H"""
    <%!-- The `PipelineFolds` hook remembers, per browser and per pipeline,
         the folds of the cards and of the disclosures inside them, and
         puts them back when the editor mounts (`Editor.Folds`). --%>
    <div
      id={@dom_prefix <> "pipeline-steps"}
      phx-hook="PipelineFolds"
      phx-target={@myself}
      data-pipeline-id={@pipeline_id}
    >
      <div class={[Layout.column_header_class(), "mb-4"]} data-editor-header>
        <h3 class="text-sm font-medium text-gray-700 dark:text-gray-300">Steps</h3>
        <Layout.column_collapse
          column="pipeline"
          class="ml-auto"
          label="Pipeline"
          icon="hero-chevron-double-right"
          dom_prefix={@dom_prefix}
        />
      </div>

      <p
        :if={@variables_licensed?}
        id={@dom_prefix <> "pipeline-steps-variables-hint"}
        class="-mt-2 mb-4 text-xs text-gray-500 dark:text-gray-400"
      >
        Step settings take <code phx-no-curly-interpolation>${…}</code>
        placeholders and tenant variables as <code phx-no-curly-interpolation>{{NAME}}</code>;
        <code phx-no-curly-interpolation>{{secret.NAME}}</code>
        only where the value goes to the upstream. <.help_link topic={:pipeline_variables} />
      </p>

      <%!-- The variables the steps read. A pipeline's variables are its own
           (spec 063 S3): a name no step of this pipeline writes is flagged. --%>
      <p
        :if={@var_refs.reads != []}
        id={@dom_prefix <> "pipeline-var-reads"}
        class="-mt-2 mb-4 flex flex-wrap items-center gap-1 text-xs text-gray-600 dark:text-gray-300"
      >
        <span class="font-medium">Reads variables:</span>
        <code
          :for={name <- @var_refs.reads}
          id={"#{@dom_prefix}pipeline-var-read-#{name}"}
          data-unset={to_string(name in @var_refs.unknown)}
          title={
            if(name in @var_refs.unknown,
              do:
                "No step of this pipeline writes it: a variable holds a value for the steps of one pipeline. To take a value from another pipeline, read context or declare a parameter",
              else: "Set by a step of this pipeline"
            )
          }
          class={[
            "px-1.5 py-0.5 rounded font-mono",
            if(name in @var_refs.unknown,
              do: "alternera-pill-amber",
              else: "alternera-pill-gray"
            )
          ]}
        >
          {name}<span :if={name in @var_refs.unknown}> · not written here</span>
        </code>
      </p>

      <%!-- The outputs the steps read of earlier steps (`Plugin.StepOutputs`):
           what a step leaves for the ones after it. A step that reads
           one not before it is refused on save (`Pipelines.FlowCheck`). --%>
      <p
        :if={@step_refs.reads != [] or @step_refs.any?}
        id={@dom_prefix <> "pipeline-step-reads"}
        class="-mt-2 mb-4 flex flex-wrap items-center gap-1 text-xs text-gray-600 dark:text-gray-300"
      >
        <span class="font-medium">Reads step outputs:</span>
        <code
          :for={ref <- @step_refs.reads}
          id={"#{@dom_prefix}pipeline-step-read-#{String.replace(ref, ".", "-")}"}
          class="px-1.5 py-0.5 rounded font-mono bg-gray-100 text-gray-700 dark:bg-gray-800 dark:text-gray-300"
        >
          {ref}
        </code>
        <span
          :if={@step_refs.any?}
          id={@dom_prefix <> "pipeline-step-read-any"}
          title="A script reaches steps by a name it computes at run time, so it may read any earlier step"
          class="px-1.5 py-0.5 rounded bg-gray-100 text-gray-700 dark:bg-gray-800 dark:text-gray-300"
        >
          any step (a script picks it at run time)
        </span>
      </p>

      <%!-- Each section: a coloured rail down its left edge and a header
           that sticks under the Steps header while its steps scroll by
           (5.25rem = the editor heading's 2.5rem + the column header's
           2.75rem, below `--alternera-editor-top`; `xl:top-11` where the column scrolls on its
           own and the column header sits at 0). z-[5] keeps it over the
           cards and under the column header (z-10); while its fold menu is
           open it rises to z-30, as the menu's panel cannot rise above the
           header it sits in. --%>
      <div class="space-y-6">
        <%= for name <- @names do %>
          <section
            id={"#{@dom_prefix}pipeline-section-#{name}"}
            data-section={name}
            data-state={name == "implementation" && @ctx.pivot_state}
            data-diff={name in @ctx.diff_marks.sections && "changed"}
            class={["space-y-2 border-l-4 pl-3", section_style(name, :rail)]}
          >
            <%!-- The whole header line folds the section on a click and
               tints on hover (a background, never a `filter`: a filter
               makes the header the containing block of the fold menu's
               `fixed` panel, which then opens off-screen while the pointer
               is still on the header); the chevron is the keyboard control, and
               the picker opts out (`add_row/1`'s empty command), since
               LiveView hands a click to the closest bound element only. --%>
            <div
              id={"#{@dom_prefix}pipeline-section-#{name}-header"}
              phx-click="toggle_section_collapsed"
              phx-value-name={name}
              phx-target={@myself}
              class={[
                "sticky top-[calc(var(--alternera-editor-top,0px)+5.25rem)] xl:top-11 z-[5] has-[.alternera-menu-panel:not(.hidden)]:z-30 -ml-3 pl-3 pr-2 py-1.5 border-b flex flex-wrap items-start gap-x-3 gap-y-1.5 cursor-pointer select-none",
                section_style(name, :head)
              ]}
            >
              <button
                type="button"
                id={"#{@dom_prefix}pipeline-section-#{name}-collapse"}
                phx-click="toggle_section_collapsed"
                phx-value-name={name}
                phx-target={@myself}
                aria-controls={"#{@dom_prefix}pipeline-section-#{name}-body"}
                aria-expanded={to_string(name not in @collapsed_sections)}
                aria-label={"#{section_title(name)} steps"}
                title={
                  if name in @collapsed_sections,
                    do: "Expand this section",
                    else: "Collapse this section"
                }
                class="mt-0.5 p-0.5 -ml-0.5 -mr-1.5 text-gray-500 hover:text-gray-800 dark:text-gray-300 dark:hover:text-white"
              >
                <.disclosure_chevron open={name not in @collapsed_sections} size={:sm} />
              </button>
              <div id={"#{@dom_prefix}pipeline-section-#{name}-head"} class="min-w-0 flex-1 basis-56">
                <h3 class={[
                  "text-sm font-semibold flex h-5 min-w-0 items-center gap-1.5",
                  section_style(name, :title)
                ]}>
                  <span
                    class={["inline-block w-2 h-2 rounded-full", section_style(name, :dot)]}
                    aria-hidden="true"
                  ></span>
                  <span class="shrink-0">{section_title(name)}</span>
                  <span
                    :if={name in @collapsed_sections}
                    id={"#{@dom_prefix}pipeline-section-#{name}-count"}
                    class="ml-1 inline-flex shrink-0 items-center px-1.5 py-0.5 rounded text-xs font-medium bg-white/70 text-gray-700 dark:bg-gray-700 dark:text-gray-200"
                  >
                    {node_count(Map.get(@sections, name, []))}
                  </span>
                  <%!-- Folded: who is inside and what just happened there,
                       on the title's line, never a line of their own. --%>
                  <.folded_signals
                    :if={name in @collapsed_sections}
                    dom={"#{@dom_prefix}pipeline-section-#{name}"}
                    region={{:section, name}}
                    ctx={@ctx}
                  />
                </h3>
                <p class="text-xs text-gray-600 dark:text-gray-300">{section_note(name)}</p>
                <%!-- What the pipeline may answer (`ResponsesList`), out of
                     the header's fold as the picker is. --%>
                <div
                  :if={name == "implementation"}
                  id={"#{@dom_prefix}pipeline-section-implementation-responses-wrap"}
                  phx-click={%JS{}}
                  class="mt-1 cursor-default"
                >
                  <ResponsesList.responses_list
                    id={"#{@dom_prefix}pipeline-implementation-responses"}
                    summary={@ctx.responses}
                    source_attrs={@ctx.raises_source_attrs}
                  />
                </div>
                <%!-- The errors that can arrive here (`OnErrorRaises`), out of
                     the header's fold as the picker is. --%>
                <div
                  :if={name == "on_error"}
                  id={"#{@dom_prefix}pipeline-section-on_error-raises-wrap"}
                  phx-click={%JS{}}
                  class="mt-1 cursor-default"
                >
                  <OnErrorRaises.raises_list
                    id={"#{@dom_prefix}pipeline-on_error-raises"}
                    summary={@ctx.raises}
                    source_attrs={@ctx.raises_source_attrs}
                    switch_attrs={
                      if(not @ctx.read_only,
                        do: ["phx-click": "add_error_switch", "phx-target": @myself]
                      )
                    }
                  />
                </div>
              </div>
              <%!-- The section's picker lives here, in the header that stays
                 in view, so a node can be added however far its list
                 scrolls; nested lists keep theirs at their foot.
                 Implementation has none while it holds the pivot. The fold
                 menu sits on its right, never wrapped onto a line of its
                 own; the "Adding step…" indicator goes on the picker's left
                 here, so the pair stays flush with the header's edge. --%>
              <div class="flex items-start gap-2">
                <.add_row
                  :if={name not in @ctx.pivot_lists}
                  list_key={name}
                  dom={EditorTree.dom(name)}
                  section={EditorTree.side_of_list(@sections, name)}
                  ctx={@ctx}
                  dom_prefix={@dom_prefix}
                  indicator={:start}
                />
                <.fold_menu
                  :if={@fold_kinds[name] != []}
                  name={name}
                  kinds={@fold_kinds[name]}
                  myself={@myself}
                  dom_prefix={@dom_prefix}
                />
                <%!-- Nothing to fold: the menu's room stays, so every
                   section's picker lines up with the others'. --%>
                <span
                  :if={@fold_kinds[name] == []}
                  class="w-[26px] shrink-0"
                  aria-hidden="true"
                ></span>
              </div>
            </div>
            <div
              id={"#{@dom_prefix}pipeline-section-#{name}-body"}
              class={name in @collapsed_sections && "hidden"}
            >
              <.node_list
                nodes={Map.get(@sections, name, [])}
                list_key={name}
                list_path={name}
                section={EditorTree.side_of_list(@sections, name)}
                ctx={@ctx}
                pickers={:none}
                dom_prefix={@dom_prefix}
              />
              <.callout
                :if={name == "implementation" and @ctx.pivot_state == "empty" and not @ctx.private?}
                id={@dom_prefix <> "pipeline-implementation-empty"}
                kind={:warning}
                size={:sm}
                class="mt-2"
              >
                <%= if Map.get(@sections, "implementation", []) == [] do %>
                  Nothing makes the response yet: add Continue or Upstream, or steps that make it.
                <% else %>
                  Nothing here makes the response: requests fail with <code class="font-mono">no_response</code>.
                <% end %>
              </.callout>
            </div>
          </section>
        <% end %>
      </div>
    </div>
    """
  end

  # The ⋮ menu of a section's header: Collapse and Expand for each kind of
  # fold its cards have (`Folds.kinds/2`), one group per kind. Cards and
  # parts fold on the server (`fold_section`); the disclosures inside the
  # cards on the client, through the `PipelineFolds` hook on
  # `#pipeline-steps`, which flips each toggle of the kind in the
  # section's body with the toggle's own command, so the fold survives
  # the re-render every edit brings as a single click's does. The wrapper
  # opts out of the header's fold, as the picker's does.
  attr :name, :string, required: true
  attr :kinds, :list, required: true
  attr :myself, :any, required: true
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  defp fold_menu(assigns) do
    ~H"""
    <div id={"#{@dom_prefix}pipeline-section-#{@name}-folds"} phx-click={%JS{}} class="cursor-default">
      <.actions_menu
        id={"#{@dom_prefix}pipeline-section-#{@name}-fold-menu"}
        palette_scope={"#{section_title(@name)} section"}
        trigger_id={"#{@dom_prefix}pipeline-section-#{@name}-fold-trigger"}
        trigger_class="alternera-btn alternera-btn-secondary alternera-btn-xs rounded p-1"
        width="w-60"
        fixed
      >
        <:trigger>
          <.icon name="hero-ellipsis-vertical" class="w-4 h-4" />
          <span class="sr-only">Fold in {section_title(@name)}</span>
        </:trigger>
        <%!-- One group per kind, written out rather than a `:for` over
             the slot: the kinds come and go as steps do. --%>
        <:group :if={"steps" in @kinds} id={"#{@dom_prefix}pipeline-section-#{@name}-fold-steps"}>
          <.fold_item name={@name} kind="steps" collapsed myself={@myself} dom_prefix={@dom_prefix} />
          <.fold_item
            name={@name}
            kind="steps"
            collapsed={false}
            myself={@myself}
            dom_prefix={@dom_prefix}
          />
        </:group>
        <:group :if={"parts" in @kinds} id={"#{@dom_prefix}pipeline-section-#{@name}-fold-parts"}>
          <.fold_item name={@name} kind="parts" collapsed myself={@myself} dom_prefix={@dom_prefix} />
          <.fold_item
            name={@name}
            kind="parts"
            collapsed={false}
            myself={@myself}
            dom_prefix={@dom_prefix}
          />
        </:group>
        <:group :if={"meta" in @kinds} id={"#{@dom_prefix}pipeline-section-#{@name}-fold-meta"}>
          <.fold_item name={@name} kind="meta" collapsed myself={@myself} dom_prefix={@dom_prefix} />
          <.fold_item
            name={@name}
            kind="meta"
            collapsed={false}
            myself={@myself}
            dom_prefix={@dom_prefix}
          />
        </:group>
        <:group
          :if={"configuration" in @kinds}
          id={"#{@dom_prefix}pipeline-section-#{@name}-fold-configuration"}
        >
          <.fold_item
            name={@name}
            kind="configuration"
            collapsed
            myself={@myself}
            dom_prefix={@dom_prefix}
          />
          <.fold_item
            name={@name}
            kind="configuration"
            collapsed={false}
            myself={@myself}
            dom_prefix={@dom_prefix}
          />
        </:group>
        <:group
          :if={"advanced" in @kinds}
          id={"#{@dom_prefix}pipeline-section-#{@name}-fold-advanced"}
        >
          <.fold_item
            name={@name}
            kind="advanced"
            collapsed
            myself={@myself}
            dom_prefix={@dom_prefix}
          />
          <.fold_item
            name={@name}
            kind="advanced"
            collapsed={false}
            myself={@myself}
            dom_prefix={@dom_prefix}
          />
        </:group>
      </.actions_menu>
    </div>
    """
  end

  # One item: a card or part fold is the editor's `fold_section`; a
  # disclosure fold the `rp:pipeline-fold` event on the section's body,
  # which the `PipelineFolds` hook answers.
  attr :name, :string, required: true
  attr :kind, :string, required: true
  attr :collapsed, :boolean, required: true
  attr :myself, :any, required: true
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  defp fold_item(assigns) do
    %{name: name, kind: kind, collapsed: collapsed, dom_prefix: dom_prefix} = assigns
    server? = kind in @server_folds

    assigns =
      assign(assigns,
        id:
          "#{dom_prefix}pipeline-section-#{name}-fold-#{kind}-" <>
            if(collapsed, do: "collapse", else: "expand"),
        label:
          "#{if collapsed, do: "Collapse", else: "Expand"} #{Map.fetch!(@fold_labels, kind)}",
        icon: if(collapsed, do: "hero-arrows-pointing-in", else: "hero-arrows-pointing-out"),
        server?: server?,
        click:
          if(server?,
            do: "fold_section",
            else:
              JS.dispatch("rp:pipeline-fold",
                to: "##{dom_prefix}pipeline-section-#{name}-body",
                detail: %{kind: kind, open: not collapsed}
              )
          )
      )

    ~H"""
    <button
      type="button"
      id={@id}
      phx-click={@click}
      phx-value-section={@server? && @name}
      phx-value-what={@server? && @kind}
      phx-value-collapsed={@server? && to_string(@collapsed)}
      phx-target={@server? && @myself}
      class="alternera-menu-item"
    >
      <.icon name={@icon} class="w-4 h-4 mr-2" /> <span>{@label}</span>
    </button>
    """
  end

  # Implementation's state (`#pipeline-section-implementation`'s
  # `data-state`): the pivot's kind, else `none` when an own step can make
  # the response, a callee's through a Call included
  # (`Runner.produces_response?/2`, the call targets' `CallAnswers`
  # summaries), else `empty`.
  defp pivot_state(sections, call_targets) do
    case EditorTree.pivot_kind(sections) do
      kind when kind in ["continue", "upstream"] ->
        kind

      nil ->
        implementation = sections |> Draft.stored_sections() |> Map.get("implementation", [])

        answers =
          call_targets
          |> Map.new(&{to_string(&1.id), Map.get(&1, :answer)})
          |> CallAnswers.from_summaries()
          |> CallAnswers.answering()

        if Runner.produces_response?(implementation, answers), do: "none", else: "empty"
    end
  end

  # The ids of the pipeline's caches, as they are or will be on save, for
  # a Store step's Invalidate (`StoreEditor`).
  defp cache_ids(sections, info) do
    for {%{kind: :cache} = node, _list, _index} <- EditorTree.walk(sections),
        id = get_in(info, [node.key, :id]),
        is_binary(id),
        do: id
  end

  # The draft as On error's errors list (`OnErrorRaises.summary/2`) and
  # the Implementation's list of answers (`ResponsesList.summary/5`) read
  # it, worked out once for both: the ids save gives, so every step is
  # named; the deadline the form's, else the one save gives
  # (`Editor.Save`: a pipeline always has one); the over-limit the form's.
  defp stored_draft(stored, assigns) do
    stored
    |> EditorTree.with_ids(assigns.previous)
    |> Map.put("deadline_ms", deadline(assigns.deadline_ms))
    |> Map.put("over_limit", assigns.over_limit || "refuse")
  end

  defp deadline(ms) when is_integer(ms), do: ms

  defp deadline(text) when is_binary(text) do
    case Integer.parse(String.trim(text)) do
      {ms, ""} -> ms
      _other -> 10_000
    end
  end

  defp deadline(_none), do: 10_000

  # A step the list names brings its card into view (`reveal_node`), found
  # by its path among the tree's nodes.
  defp raises_source_attrs(info, myself) do
    keys = Map.new(info, fn {key, %{path: path}} -> {path, key} end)

    fn source ->
      case Map.fetch(keys, source.path) do
        {:ok, key} -> ["phx-click": "reveal_node", "phx-value-key": key, "phx-target": myself]
        :error -> nil
      end
    end
  end

  # The list keys that hold the pivot alone (`EditorTree.pivot_list?/2`): no picker
  # there, and no drop.
  defp pivot_lists(sections), do: EditorTree.pivot_lists(sections)

  @doc """
  On a folded section's or container card's header: chips of the others
  inside it (`EditingInside.clients_inside/3`) and the note of what one
  of them just did there. One line of a fixed height that cuts off what
  does not fit, so the header keeps its size.
  """
  attr :dom, :string, required: true
  attr :region, :any, required: true
  attr :ctx, :map, required: true

  def folded_signals(assigns) do
    assigns =
      assign(
        assigns,
        :inside,
        EditingInside.clients_inside(assigns.ctx.collab, assigns.ctx.places, assigns.region)
      )

    ~H"""
    <span class="flex h-5 min-w-0 flex-[0_1000_auto] items-center gap-1 overflow-hidden">
      <EditingPresence.chips id={"#{@dom}-editing-inside"} clients={@inside} where="inside" />
      <StepFields.folded_note dom={@dom} region={@region} ctx={@ctx} />
    </span>
    """
  end

  defp node_count([]), do: "no steps"
  defp node_count([_]), do: "1 step"
  defp node_count(nodes), do: "#{length(nodes)} steps"

  defp section_title(name), do: Map.fetch!(@section_titles, name)
  defp section_note(name), do: Map.fetch!(@section_notes, name)
  defp section_style(name, part), do: @section_styles |> Map.fetch!(name) |> Map.fetch!(part)

  @doc """
  A list of nodes (a section, a branch, an otherwise, a try's body, a
  catch), a drop target of the `SortableNodes` hook, and its pickers.
  """
  attr :nodes, :list, required: true
  attr :list_key, :string, required: true
  attr :list_path, :string, required: true
  attr :section, :string, required: true
  attr :ctx, :map, required: true
  # `:foot` renders the list's pickers under it; `:none` leaves them to
  # the caller (a section renders them in its sticky header).
  attr :pickers, :atom, default: :foot
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  def node_list(assigns) do
    assigns =
      assigns
      |> assign(:dom, EditorTree.dom(assigns.list_path))
      |> assign(:last, length(assigns.nodes) - 1)

    ~H"""
    <div class="space-y-2">
      <p
        :if={@nodes == []}
        id={"#{@dom_prefix}pipeline-list-#{@dom}-empty"}
        class="text-xs text-gray-500 dark:text-gray-300"
      >
        No steps.
      </p>
      <%!-- A list that holds the pivot alone takes no drop. --%>
      <div
        id={"#{@dom_prefix}pipeline-list-#{@dom}"}
        data-node-list={@list_key}
        data-list-path={@list_path}
        data-read-only={to_string(@ctx.read_only or @list_key in @ctx.pivot_lists)}
        phx-hook="SortableNodes"
        phx-target={@ctx.myself}
        class="space-y-3 min-h-2"
      >
        <NodeCard.node_card
          :for={{node, index} <- Enum.with_index(@nodes)}
          node={node}
          index={index}
          last?={index == @last}
          section={@section}
          ctx={@ctx}
          dom_prefix={@dom_prefix}
        />
      </div>
      <.add_row
        :if={@pickers == :foot and @list_key not in @ctx.pivot_lists}
        list_key={@list_key}
        dom={@dom}
        section={@section}
        ctx={@ctx}
        dom_prefix={@dom_prefix}
      />
    </div>
    """
  end

  # A list's Add step... picker: the plugins, then the containers.
  # ResetPicker puts the picker back to "Add step..." after a choice: the
  # server cannot, LiveView never patches a focused input.
  attr :list_key, :string, required: true
  attr :dom, :string, required: true
  attr :section, :string, required: true
  attr :ctx, :map, required: true
  attr :prompt, :string, default: "Add step..."

  attr :indicator, :atom,
    default: :end,
    values: [:end, :start],
    doc:
      "the Adding step… indicator after the picker in the row, or laid over the space before it"

  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  defp add_row(assigns) do
    %{ctx: ctx, list_key: list_key} = assigns
    pivots = offered_pivots(ctx, list_key)

    {openers, plugins} =
      ctx
      |> offered_plugins(assigns.section, list_key)
      |> Enum.split_with(&ExchangePairs.opener?(StepKinds.meta(&1).id))

    assigns =
      assigns
      |> assign(:pivots, pivots)
      |> assign(:plugins, plugins)
      |> assign(:openers, openers)
      # In Before the guard containers say how they differ from the
      # opener steps (`ExchangePairs`): around their steps' calls.
      |> assign(:in_before?, list_key in ctx.before_lists)

    ~H"""
    <div
      id={"#{@dom_prefix}pipeline-add-#{@dom}"}
      phx-click={%JS{}}
      class="relative flex flex-wrap items-center gap-2 cursor-default"
    >
      <select
        id={"#{@dom_prefix}pipeline-add-step-#{@dom}"}
        phx-hook="ResetPicker"
        name={"add_step[#{@list_key}]"}
        phx-change="add_step"
        phx-target={@ctx.myself}
        aria-label="Add step"
        class="alternera-input-xs peer hover:border-gray-400 dark:hover:border-gray-500"
      >
        <option value="" selected>{@prompt}</option>
        <%!-- Continue and Upstream first, where a pivot may stand alone:
             an empty Implementation, the empty steps of a Try that is
             its only node, those of a cache there (Upstream only). --%>
        <optgroup :if={@pivots != []} label="Where the response comes from">
          <.plugin_option :for={plugin <- @pivots} plugin={plugin} />
        </optgroup>
        <%= if @pivots == [] do %>
          <.plugin_option :for={plugin <- @plugins} plugin={plugin} />
        <% else %>
          <optgroup label="Own steps">
            <.plugin_option :for={plugin <- @plugins} plugin={plugin} />
          </optgroup>
        <% end %>
        <optgroup :if={@openers != []} label="The rest of the exchange">
          <option
            :for={plugin <- @openers}
            value={StepKinds.meta(plugin).id}
            title={StepKinds.meta(plugin).description}
          >
            {ExchangePairs.opener_label(plugin)}
          </option>
        </optgroup>
        <optgroup label="Containers">
          <option
            value="container:choice"
            title="Runs the first branch whose conditions hold, else Otherwise."
          >
            Choice
          </option>
          <option
            value="container:try"
            title="Runs its steps; an error inside runs the first catch that matches."
          >
            Try
          </option>
          <option
            value="container:cache"
            title="Runs its steps on a miss and keeps what they did; on a hit replays it without running them."
          >
            Cache
          </option>
          <option
            :for={kind <- [:throttle, :circuit_breaker]}
            value={"container:#{kind}"}
            title={GuardText.description(kind)}
          >
            {if @in_before?, do: "#{GuardText.name(kind)}: around steps", else: GuardText.name(kind)}
          </option>
        </optgroup>
      </select>
      <%!-- While the add is in flight LiveView marks the select
           `phx-change-loading`; the indicator fades in after 200 ms, so a
           quick add never flickers. --%>
      <span
        id={"#{@dom_prefix}pipeline-add-step-#{@dom}-adding"}
        aria-hidden="true"
        class={[
          "inline-flex items-center text-xs text-gray-500 dark:text-gray-300 opacity-0 transition-opacity duration-0 peer-[.phx-change-loading]:opacity-100 peer-[.phx-change-loading]:delay-200",
          @indicator == :start &&
            "pointer-events-none absolute right-full top-1/2 mr-2 -translate-y-1/2 whitespace-nowrap"
        ]}
      >
        <.icon name="hero-arrow-path" class="w-3.5 h-3.5 mr-1 animate-spin" /> Adding step…
      </span>
    </div>
    """
  end

  # A picker's option for a plugin. An option holds text only: a plugin
  # that reaches outside the proxy carries a muted arrow and says so in
  # its title.
  attr :plugin, :atom, required: true

  defp plugin_option(assigns) do
    ~H"""
    <option
      value={StepKinds.meta(@plugin).id}
      data-outside={Catalogue.side_effect?(@plugin) && "true"}
      title={
        if Catalogue.side_effect?(@plugin),
          do: "#{StepKinds.meta(@plugin).description} Reaches outside the proxy.",
          else: StepKinds.meta(@plugin).description
      }
    >
      {StepKinds.meta(@plugin).name}{if Catalogue.side_effect?(@plugin), do: " ↗"}
    </option>
    """
  end

  # The pivots a picker on `list_key` offers: Continue and Upstream where
  # a pivot may stand alone (`EditorTree.pivot_place/1`), Upstream not while the host
  # reaches only an answer-only site, Continue not in a cache; none
  # elsewhere.
  defp offered_pivots(%{pivot_place: list_key} = ctx, list_key) do
    ctx.available
    |> Enum.filter(
      &(EditorTree.pivot_plugin?(&1) and
          EditorTree.pivot_fits?(StepKinds.meta(&1).id, ctx.site, list_key))
    )
    |> Enum.sort_by(&(StepKinds.meta(&1).id != "continue"))
  end

  defp offered_pivots(_ctx, _list_key), do: []

  # The plugins a picker on `side` offers: those of its side, never a
  # pivot (`offered_pivots/2` adds those where one may stand), a step
  # that opens the rest of the exchange only where it may stand
  # (`EditorTree.opener_lists/1`), never a Close: it comes with its opener.
  defp offered_plugins(ctx, side, list_key),
    do:
      Enum.filter(
        ctx.available,
        &(not EditorTree.pivot_plugin?(&1) and
            not ExchangePairs.close?(StepKinds.meta(&1).id) and
            StepKinds.allowed_in?(&1, Draft.plugin_side(side)) and
            (not ExchangePairs.opener?(StepKinds.meta(&1).id) or list_key in ctx.opener_lists))
      )

  # The one step that carries the note that body transformations are off
  # for the tenant: the first enabled step whose plugin, with its settings
  # as they stand, asks for a body phase (`StepKinds.requirements/3`,
  # what the runner asks), whatever the plugin: a Transform body action, a
  # Script writing or reading a body, a Map. The note is the same for every
  # such step, so it is shown once.
  defp body_note_key(sections) do
    Enum.find_value(Draft.side_groups(sections), fn {section, group} ->
      group
      |> EditorTree.walk()
      |> Enum.find_value(fn {node, list, _index} ->
        if node.kind == :step and EditorTree.enabled?(node) and
             Draft.body_step?(
               node.plugin,
               node.settings,
               Draft.node_side(sections, section, list)
             ),
           do: node.key
      end)
    end)
  end

  # The steps that see their side's body as the exchange recorded it:
  # no enabled body step comes before them on that side. Only for those
  # do the exchange's JSON paths describe the step's input (a Script
  # step's check of its `stream` line, `Script.Editor`).
  defp as_recorded_keys(sections) do
    Enum.reduce(Draft.side_groups(sections), MapSet.new(), fn {section, group}, acc ->
      group
      |> EditorTree.walk()
      |> Enum.reduce_while(acc, fn {node, list, _index}, acc ->
        cond do
          node.kind != :step ->
            {:cont, acc}

          EditorTree.enabled?(node) and
              Draft.body_step?(
                node.plugin,
                node.settings,
                Draft.node_side(sections, section, list)
              ) ->
            {:halt, MapSet.put(acc, node.key)}

          true ->
            {:cont, MapSet.put(acc, node.key)}
        end
      end)
    end)
  end

  # Per node key, the earlier steps whose outputs it may read
  # (`EditorTree.steps_before/2`), as the location picker and the `step`
  # condition offer them: `%{id, outputs}`, the id it has or gets on save
  # (`Draft.node_info/2`) and its plugin's `outputs/0`. A step without an id or
  # whose plugin has no outputs is left out.
  defp readable_steps(sections, info) do
    readable =
      Enum.reduce(EditorTree.walk(sections), %{}, fn
        {%{kind: :step} = node, _list, _index}, acc ->
          case readable_node(node, info) do
            nil -> acc
            entry -> Map.put(acc, node.key, entry)
          end

        _container, acc ->
          acc
      end)

    for {node, _list, _index} <- EditorTree.walk(sections), into: %{} do
      {node.key,
       sections
       |> EditorTree.steps_before(node.key)
       |> Enum.flat_map(&List.wrap(Map.get(readable, &1.key)))}
    end
  end

  defp readable_node(node, info) do
    case Map.get(info, node.key) do
      %{id: id} -> readable_step(id, node.plugin, Map.get(node, :settings))
      _none -> nil
    end
  end

  @doc """
  A step a later one may read, as the location picker and the `step`
  condition take it: `%{id, outputs}` with its plugin's `outputs/0`, each
  output with the `keys` its settings are known to give it
  (`output_keys/1`, `[]` when none), or nil for a step without an id or
  whose plugin has no outputs.
  """
  @spec readable_step(String.t() | nil, String.t() | nil, map() | nil) :: map() | nil
  def readable_step(id, plugin_id, settings \\ %{})

  def readable_step(id, plugin_id, settings)
      when is_binary(id) and id != "" and is_binary(plugin_id) do
    with {:ok, plugin} <- StepKinds.fetch(plugin_id),
         [_ | _] = outputs <- plugin.outputs() do
      keys = output_keys(plugin, settings || %{})

      %{
        id: id,
        outputs:
          Enum.map(outputs, fn output ->
            output
            |> Map.take([:name, :label, :keyed?, :kind])
            |> Map.put(:keys, Map.get(keys, output.name, []))
          end)
      }
    else
      _none -> nil
    end
  end

  def readable_step(_id, _plugin_id, _settings), do: nil

  # A plugin's `output_keys/1` (optional): the keys its keyed outputs are
  # known to carry for these settings. One that fails is logged and offers
  # none: the field still takes a typed key.
  defp output_keys(plugin, settings) do
    if function_exported?(plugin, :output_keys, 1) do
      case plugin.output_keys(settings) do
        %{} = keys ->
          keys

        other ->
          Logger.warning("#{inspect(plugin)}.output_keys/1 returned #{inspect(other)}, not a map")
          %{}
      end
    else
      %{}
    end
  rescue
    error ->
      Logger.error("#{inspect(plugin)}.output_keys/1 raised: #{Exception.message(error)}")
      %{}
  end

  # The errors of each node's Id and Description fields, key =>
  # %{id: message | nil, description: message | nil}, only for a node with
  # one: the live check first, else what the last save was refused with.
  defp field_errors(sections, step_errors) do
    id_errors = id_errors(sections)
    description_errors = description_errors(sections)

    for {node, _list, _index} <- EditorTree.walk(sections),
        errors = %{
          id: Map.get(id_errors, node.key) || saved_error(step_errors, node.key, "id "),
          description:
            Map.get(description_errors, node.key) ||
              saved_error(step_errors, node.key, "description ")
        },
        errors.id || errors.description,
        into: %{},
        do: {node.key, errors}
  end

  defp saved_error(step_errors, key, prefix) do
    step_errors
    |> Map.get(key, [])
    |> Enum.find(&String.starts_with?(&1, prefix))
    |> case do
      nil -> nil
      message -> sentence(message)
    end
  end

  # "id …" as a sentence: only the first letter changes.
  defp sentence(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest
  defp sentence(""), do: ""

  # The live check of every node's Id field, key => message: the format
  # (`Step.id_error/1`), then a step id an earlier node has. A blank field
  # gets a step id on save and is not flagged.
  defp id_errors(sections) do
    {errors, _seen} =
      sections
      |> EditorTree.walk()
      |> Enum.reduce({%{}, %{}}, fn {node, _list, _index}, {errors, seen} ->
        step_id = String.trim(node.step_id || "")

        cond do
          step_id == "" ->
            {errors, seen}

          message = Pipelines.Step.id_error(step_id) ->
            {Map.put(errors, node.key, sentence(message)), seen}

          Map.has_key?(seen, step_id) ->
            {Map.put(errors, node.key, "Id #{inspect(step_id)} is already used by another step"),
             seen}

          true ->
            {errors, Map.put(seen, step_id, node.key)}
        end
      end)

    errors
  end

  # The live check of every node's Description field, key => message
  # (`Step.description_error/1` on the description as it is stored).
  defp description_errors(sections) do
    sections
    |> EditorTree.walk()
    |> Enum.reduce(%{}, fn {node, _list, _index}, errors ->
      with {:ok, %{"description" => description}} <-
             Pipelines.Step.normalize(%{
               "plugin" => "-",
               "description" => Map.get(node, :description)
             }),
           message when is_binary(message) <- Pipelines.Step.description_error(description) do
        Map.put(errors, node.key, sentence(message))
      else
        _valid_or_blank -> errors
      end
    end)
  end

  # The ids of the pipelines that call this one back, directly or through
  # others: a Call step naming one of them closes a cycle. A new pipeline
  # has none.
  defp calls_back(_call_targets, nil), do: MapSet.new()

  defp calls_back(call_targets, own_id) do
    graph = Map.new(call_targets, &{&1.id, &1.calls})

    call_targets
    |> Enum.filter(&reaches?(graph, &1.id, own_id, MapSet.new()))
    |> MapSet.new(& &1.id)
  end

  defp reaches?(graph, from, target, seen) do
    cond do
      from == target ->
        true

      MapSet.member?(seen, from) ->
        false

      true ->
        seen = MapSet.put(seen, from)
        Enum.any?(Map.get(graph, from, []), &reaches?(graph, &1, target, seen))
    end
  end
end
