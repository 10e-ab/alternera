defmodule ReactiveProxyWeb.PipelinesLive.Editor do
  @moduledoc """
  The pipeline editor, in the Pipelines page's modal (`PipelinesLive.Index`)
  or, with the Workbench on, a Workbench tab
  (`ReactiveProxyWeb.Workbench.PipelineEditorItem`). Its messages to its
  LiveView process are the host's to handle; both hosts hand them to
  `ReactiveProxyWeb.Live.Shared.PipelineEditorHost`. A new pipeline's host
  may name the draft session to join (`new_document_id`, `"new:<uuid>"`),
  so the editor drawn again later finds its draft.

  The match fields (name, description, host pattern,
  priority, enabled, deadline, labels, conditions) and the pipeline's
  steps (`Pipelines.Flow`): four sections, top to bottom, **Before**,
  **Implementation**, **After** and **On error**, each a tree of steps and
  containers (`Pipelines.Node`) under a heading with a one-line note and
  its own **Add step...** picker (`add_step[<section>]`).

  ## Parameters

  The **Parameters** panel (`#pipeline-parameters`, spec 059 FR-008,
  Q10) edits the pipeline's `parameters` (`Pipelines.Declarations`): one
  row per parameter (`pipeline-parameter-<index>-<field>`: name, kind,
  type, required, default, description; a required one has no default
  field), **Add** and a row's remove. A row's kind (spec 063 D5, D7) is
  `input`, "From the caller", a value a Call step
  passes, or `inner`, "From the inner pipelines", a value the pipelines
  inside this one fill with a To row to Outer pipeline parameter and this
  one reads as `input.<name>` after its Continue. A new row is `input`;
  the kind select offers `inner` only while the Implementation is a
  Continue, and an inner row left on a pipeline without one stays shown
  (save refuses it). **Declare from the steps** adds every input the
  steps read (`CallInputs.refs/1`) that is not declared, as an optional
  text parameter: of kind `inner` on a wrapper when it is read only once
  the pipelines inside have answered
  (`CallInputs.read_after_continue_only/1`), else `input`. While the
  declaration is not empty, a line names the inputs
  the steps read that it lacks (`#pipeline-parameters-undeclared`); save
  refuses those. A save refusal on `parameters` is shown under the panel
  too (`#pipeline-parameters-errors`). The rows are one editing field,
  `{"meta", "parameters"}`, sent to the session whole (`set_parameters`).

  Under it, the nesting (`Pipelines.Nesting`) over the tenant's other
  pipelines, read with the Call editor's list (`nesting_pipelines`): on a
  wrapper, the endpoints inside it (`#pipeline-nesting-inner`, rows
  `pipeline-nesting-inner-<id>`), each classed matches or may match, with
  whether it fills each inner parameter; on any pipeline, the wrappers
  around it (`#pipeline-nesting-wrappers`, rows
  `pipeline-nesting-wrapper-<id>`) with their inner parameters and
  whether this pipeline, as edited, fills each.

  ## Context

  The **Context** panel (`#pipeline-context`, spec 063 FR-020) edits the
  pipeline's `context` (`Pipelines.ContextDeclarations`): one row per
  name (`pipeline-context-<index>-<field>`: name, type, description),
  **Add** and a row's remove. The rows are one editing field,
  `{"meta", "context"}`, sent to the session whole (`set_context`). A
  line names the context names the steps write (`ContextRefs.write_sites/1`)
  that the rows do not declare (`#pipeline-context-undeclared`); save
  refuses those, and a save refusal on `context` is shown under the panel
  (`#pipeline-context-errors`). The declared names are the To place
  Context's suggestions (`LocationPicker`, `name_hints[:context]`), which
  is offered as a To place only while there are any. In the nesting lists
  a wrapper row names the context it declares, the names this pipeline
  reads marked (`-context-<name>`, `data-reads`), and an endpoint row the
  context names it reads (`-reads-<name>`).

  The preview's **Context** group (`#pipeline-preview-context`) holds the
  values the pipelines around this one would have written, name and value
  rows (`inputs[context][<index>][name|value]`) passed to the run as
  `inputs.context`. It starts from the names the wrappers around this
  pipeline declare and the names its steps read, less the ones it declares
  itself, each with the value an outer pipeline wrote on the previewed
  exchange when that was recorded whole and is shown unmasked, else empty.
  An empty value passes nothing; a value is converted to the type its
  wrapper declares it with.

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
  makes the response yet, or requests fail `no_response`.

  The pivot is an ordinary step card (no drag handle, no move up or
  down): Id & description, then in place of a plugin form the call
  (`PreviewPanel.upstream_node/1`, with Call upstream now and Use the
  recording again, without its own Upstream title on an Upstream card),
  then Advanced. The
  pivot plugins are offered in no other picker, and the pivot never
  leaves Implementation (`EditorTree.move/4`).

  A new pipeline starts with `Flow.default_sections/1` for where its
  requests come in: the page gives `[Upstream]` (no host yet: the forward
  proxy's) or the exchange's door's, and while its sections are a
  default left as it was (`Flow.default?/1`) it follows the host pattern
  typed (`Events`' `follow_host_default/3`).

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
  picker (`ReactiveProxy.Plugins.available/0`, each plugin only on the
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
  per pipeline (`rp-pipeline-folds:<pipeline id>`), keyed by step id: the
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
  worded apart from the Continue step) and, when
  its plugin's `stoppable?/1` says a timeout interrupts it (Script, Call),
  **Timeout (ms)** (`set_step_timeout`); the card's header badge says
  "Goes on after a failure" whatever the toggle shows. Its plugin's editor (`plugin.editor/0`
  names it, `StepBodies` maps the name to the module) is a
  LiveComponent given `id`, `prefix`, `node_key`, `plugin`, `section`,
  `settings`, `errors`, `tenant_id`, `read_only`, `json_paths`,
  `name_hints`, `step_input?`, `starter`, `pipelines`,
  `pipeline_id`, `calls_back`, `granted_proxy_users` (the tenant's proxy
  users granted to pipelines, `ProxyUser.granted_proxy_users/1`, read once
  when the editor mounts; the Request editor's picker) and `notify` (this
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

  A step editor reports a change with `notify_step_settings_changed/2`,
  which hands this editor `{:step_settings_changed, key, settings}` through
  `send_update/2`. A Script step's starter (`Plugins.Script.Starter`, key
  names only) is built from its input: its side's body of the preview
  exchange as the enabled steps the walk visits before it leave it
  (`Pipelines.Preview.step_input/4`); a Script step added from a picker
  gets it at once, and one whose editor asks with `request_step_input/1`.

  A node with an error, from the live check of its fields or from the last
  save, is marked as a whole (`data-error`, a red border), and the save's
  message is shown in a red box under its header. Save refusals name the
  node by its step id or path (`"after step rewrite-1: …"`,
  `Pipelines.FlowCheck`); everything else goes above the form.

  A stored step whose plugin is not licensed, or not installed, is shown
  read-only with a note and can be moved, switched or removed, never
  edited.

  ## Linked exchange and preview

  The Linked Exchange box sets the pipeline's `source_exchange_id`: a
  pasted id (Update) that names an exchange the user can read in the
  tenant, the pipeline's last match (Link to last match), or none (Clear).
  Enter in the id box links it as Update does. It changes the editor's
  state at once and is written on save (`Changes.ValidateSourceExchange`,
  `Changes.SnapshotLinkedExchange`).

  The preview (`PreviewPanel`) runs against the exchange the editor was
  opened from, the linked exchange or the pipeline's last match
  (`PipelinesLive.LastMatch`), whichever the selector names
  (`preview_choice`: "opened", "source" or "last"); without a choice, the
  opened exchange when there is one, else the linked exchange, else the
  last match.

  The opened exchange (`opened_from_exchange_id`, the page's `exchange=`
  param, which every Edit Pipeline link on an execution or an exchange
  carries through `PipelineExecutionComponents.pipeline_edit_path/4`) is
  checked once the editor connects, as Update checks a pasted id: an
  exchange the user can read in the tenant. It is preview-only: choosing it
  changes neither the link nor the draft. One the user cannot read is not
  offered; the Preview column says so in a line
  (`pipeline-preview-opened-unavailable`). One that is the linked exchange
  is not offered twice. While it differs from the linked exchange, the
  Linked Exchange box offers it under the box ("Opened from exchange …
  Link it", `link_opened_exchange`), which links it as Update does. The last match
  is read once, when the editor connects, and kept until Refresh with
  "Last match" selected. The preview runs when the editor opens and after
  every change; the exchange is read on the first run and kept, and
  Refresh reads it again. Once the saved linked exchange is no longer
  stored, the preview runs against the pipeline's copy of it
  (`linked_exchange_snapshot`). The exchange also gives the step editors
  their `json_paths` and `name_hints`, and Script steps their starter. A
  choice in the selector is sent to the page as
  `{:pipeline_editor_preview, choice}`.

  In the Workbench the editor tells its tab its draft
  (`{:pipeline_editor_draft, draft}`: `%{name, pipeline}` with
  `preview_pipeline/2`, nil while the draft has no unsaved changes or the
  pipeline is not stored yet) and the ids of the pipelines its preview runs
  on the way out, once per change, and takes `called_drafts` (pipeline id
  => draft) from it: the drafts of the pipeline editors open beside it
  that its pipeline calls, at any depth, or that it runs inside
  (`Workbench.PipelineEditorItem.sync_called_drafts/2`). The preview runs
  those in place of the saved pipelines (`Preview`'s `:called_drafts`)
  and names them in a note (`pipeline-preview-called-drafts`,
  `pipeline-preview-wrapper-drafts`). On the
  Pipelines page it is given none, and calls run the saved pipelines.

  Under the header, a saved pipeline shows its linked exchange and its
  last match in the last hour (`PipelinesLive.ActivityLinks`). The header
  shows the editor's own `last_match` (`editor_last_match`), the one the
  selector and Link to last match use, so the three agree. The refresh
  button after it (`pipeline-last-match-refresh`, `refresh_last_match`)
  reads the last match again; a preview on the last match runs again
  against it, any other stays where it is.

  A saved pipeline with no link still lists the linked exchange in the
  selector, disabled ("Linked exchange · none"); it is never chosen, and
  `preview=source` without a link falls back to the first offered option.

  ## Steps that run for real

  A step whose plugin reaches outside the proxy (`side_effect?/0`,
  `Pipelines.Catalogue.side_effect?/1`: the Request step) is marked with a
  globe beside its plugin's name on its card and in the preview, and a `↗`
  on its option in the plugin picker (a `<select>` holds no icon). The
  preview runs it dry, unless it has a saved output (`step_outputs`, read
  with the pipeline: a private attribute not selected by default), which
  its dry run then writes. Such a step's card has, under its header (shown
  while the card is collapsed too), the state badge
  (`PipelineExecutionComponents.output_state_badge/1`: dry, ran,
  recorded, stale or dropped, the same badge the preview's row carries),
  **Run** (**Run again** once an output exists; `run_step`:
  `Pipelines.ApiActions.run_step/2` on the pipeline as the editor holds
  it, run with `start_async/3` since the call can take up to the step's
  timeout; `running` names the step meanwhile) and, when the pipeline's
  execution for the preview's exchange recorded a call of the step
  (`recorded_calls`, read again when the preview's exchange changes),
  **Use the recorded call** (`use_recorded_call`, a text link). Under
  them, the saved output as the last preview run judged it (`card_outputs/2`:
  stale or not, and for a stale one what changed; before a run, the stored
  entry without a verdict) with **Forget** (`forget_step_output`). The
  preview's step row shows the same badge and output read-only, with a
  coloured edge when it uses a saved output and a copy of the call. Run needs a saved pipeline, the
  output being kept on it. The three events write, so a read-only editor
  refuses them and hides their buttons; it still shows the saved outputs.
  After each the editor reads `step_outputs` again and re-runs the
  preview; a failure is logged and shown on the card (`run_error`).

  Implementation with a pivot carries the upstream call
  (`#pipeline-upstream-node`, `PreviewPanel.upstream_node/1`, as in the
  preview). It names the request the steps forward and says, as one
  sentence, what the response side runs on (the preview's `upstream`,
  `Pipelines.PreviewUpstream`: the recorded response, the response of a call, either
  with the request changed since, or no call because a step answered).
  For editors, Call upstream now (`run_step` with `PreviewUpstream.key/0`;
  Call again once called; confirmed for a method that is not safe; not
  offered when a step answers; disabled for an exchange that cannot be called)
  and, once called, Use the recording again (`forget_step_output`). A
  failed call saves nothing; the sender's error from the run that tried is
  kept in `run_error`. Unlike a step, the upstream can be called before
  the pipeline is stored: `ApiActions.call_upstream/2` (refused unless the
  user may create pipelines) answers the kept copy without saving it, the
  editor holds it in `unsaved_outputs` and previews on it, Use the
  recording again drops it, and Create saves it onto the new pipeline
  (`ApiActions.keep_upstream_output/3`, a failure logged without undoing
  the create).

  Save writes `before`, `implementation`, `after`, `on_error`, `parameters` and `deadline_ms`,
  building the update from the pipeline as the page handed it in
  (`given_pipeline`), not from `@pipeline`: label and condition edits are
  made on `@pipeline` in place, and a changeset whose data already holds
  the new values sees no change to write.

  ## Editing together

  The editor is a client of the pipeline's editing session
  (`ReactiveProxy.Editing.Session`). The header (`#editing-presence`,
  `PipelinesLive.EditingPresence`) shows everyone in it. The
  `EditingFocus` hook on the form reports where this client is
  (`editing_focus` with a node and a field or none, `editing_blur`): a
  click or focus anywhere in a node's card puts it in that node, and a
  field marked `data-editing-node` and `data-editing-field` puts it in
  that field. A node card shows the others in it, a solid chip each in
  their colour, with a left border and ring in the first one's colour
  (`<dom>-editing-clients`); a field shows the others in it and who is
  typing in it (`editing-in-<node>-<field>`). Nothing is held: every field
  stays enabled for everyone and the last change wins. A step's plugin
  settings are one field, a fieldset around the plugin's editor
  (`<dom>-step-settings`). An operation the session refuses (a node
  removed meanwhile) does not stop the others of the same change; the
  refused field shows the session's value again with the reason on its
  node. The session's save
  check shows on the cards as it changes. Under the editor
  (`PipelinesLive.EditingPanels`), *Changes in this draft*
  (`#editing-draft-changes`) lists what the draft changes against the
  stored pipeline (the session's `{:changes, items}`), with the values and
  who changed each, and the Activity panel (`#editing-activity`) the
  session's log, back-to-back repeats as one line, the newest eight until
  *Show all*.

  A folded section or container card shows on its header who else is
  inside it (`<dom>-editing-inside`, `PipelinesLive.EditingInside`), and
  a folded section or card another client's operation lands in says so
  for a few seconds (`<dom>-editing-note`, cleared by `send_update_after`).
  A branch or catch does the same on its header line, its chips open or
  folded. A card's subsections show who is in one of their fields on
  their heading line, open or closed (`<disclosure id>-editing`): Id &
  description (`step_id`, `description`), Advanced (`on_error`,
  `timeout_ms`), a plugin's Configuration (`settings`), a branch's Id &
  description. Header chips are the first client and "+N" for the rest,
  names cut short, and give way to the title when the header is narrow.

  Presence never moves the page: field chips are drawn over it, a card's
  accent is a box shadow, header chips sit in one row of a fixed height,
  the draft note's line is kept from the start, and a step another client
  renames keeps its key (and so its card, step editor and folding).

  The same hook draws the others' mouse pointers and text carets
  (`#editing-cursors`, an overlay over the form): it pushes
  `editing_cursor` `{kind, position}` (`"pointer"` with `node`, `field`,
  `rx`, `ry`: fractions of the box of the field, or else the node, under
  the mouse; `"caret"` with `node`, `field`, `offset` and `input`, the
  index of the text input among the field's; nil for none), which goes
  to the session as it is (`Session.cursor/4`), and gets the others' as
  the push event `"editing:cursor"`, with `"editing:clients"` (the ids
  still in the session) on every presence change. Nothing of it is kept
  in the assigns.

  Without the `:collaborative_editing` gate the session takes one editing
  user: a second one watches (`#editing-watching`, read-only), and gets
  *Start editing* once nobody else edits. The page's `read_only` (a member
  who may not write pipelines) is kept as `read_only_access`; `read_only`
  is that or watching.
  """
  use ReactiveProxyWeb, :live_component
  require Ash.Query
  require Logger

  alias ReactiveProxy.Accounts.ProxyUser
  alias ReactiveProxy.Editing.Diff
  alias ReactiveProxy.Editing.Document
  alias ReactiveProxy.Editing.Session
  alias ReactiveProxy.Editing.Sessions
  alias ReactiveProxy.HostPattern
  alias ReactiveProxy.Partition.UUIDv7
  alias ReactiveProxy.Pipelines
  alias ReactiveProxy.Pipelines.ApiActions
  alias ReactiveProxy.Pipelines.BodySample
  alias ReactiveProxy.Pipelines.CallInputs
  alias ReactiveProxy.Pipelines.ContextDeclarations
  alias ReactiveProxy.Pipelines.ContextRefs
  alias ReactiveProxy.Pipelines.Declarations
  alias ReactiveProxy.Pipelines.Flow
  alias ReactiveProxy.Pipelines.JsonPaths
  alias ReactiveProxy.Pipelines.Nesting
  alias ReactiveProxy.Pipelines.Node
  alias ReactiveProxy.Pipelines.PathLabel
  alias ReactiveProxy.Pipelines.PathParams
  alias ReactiveProxy.Pipelines.PreviewInputs
  alias ReactiveProxy.Pipelines.PreviewUpstream
  alias ReactiveProxy.Pipelines.Runner
  alias ReactiveProxy.Pipelines.SavedStepOutputs
  alias ReactiveProxy.Pipelines.SiteUpstream
  alias ReactiveProxy.Pipelines.TenantVars
  alias ReactiveProxy.Pipelines.VarRefs
  alias ReactiveProxy.Plugins
  alias ReactiveProxy.Plugins.Script.Starter
  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxy.Settings
  alias ReactiveProxy.Settings.Defaults
  alias ReactiveProxy.Testing.ExchangeSnapshot
  alias ReactiveProxyWeb.Components.ConditionEditor
  alias ReactiveProxyWeb.Components.EnabledSwitch
  alias ReactiveProxyWeb.Components.ProxyUserCondition
  alias ReactiveProxyWeb.Components.ReactiveDetailsView
  alias ReactiveProxyWeb.EditingFeedback
  alias ReactiveProxyWeb.EditingPostedFields
  alias ReactiveProxyWeb.NotificationHelpers
  alias ReactiveProxyWeb.PipelinesLive.EditingInside
  alias ReactiveProxyWeb.PipelinesLive.EditingPanels
  alias ReactiveProxyWeb.PipelinesLive.EditingPresence
  alias ReactiveProxyWeb.PipelinesLive.Editor.Events
  alias ReactiveProxyWeb.PipelinesLive.Editor.Layout
  alias ReactiveProxyWeb.PipelinesLive.Editor.Panels
  alias ReactiveProxyWeb.PipelinesLive.Editor.PreviewFields
  alias ReactiveProxyWeb.PipelinesLive.Editor.Sections
  alias ReactiveProxyWeb.PipelinesLive.Editor.StepFields
  alias ReactiveProxyWeb.PipelinesLive.EditorSync
  alias ReactiveProxyWeb.PipelinesLive.EditorTree
  alias ReactiveProxyWeb.PipelinesLive.FlowComponents
  alias ReactiveProxyWeb.PipelinesLive.LastMatch
  alias ReactiveProxyWeb.PipelinesLive.NameHints
  alias ReactiveProxyWeb.PipelinesLive.PreviewPanel
  alias ReactiveProxyWeb.PipelinesLive.PreviewSetup
  alias ReactiveProxyWeb.PipelineWriteAccess

  # What a read-only editor still answers: the history panel and the
  # preview are reads (the preview sends and writes nothing), and so are
  # where this client is in the editing session, and *Start editing*
  # (which checks for itself that it may). A watcher points and has a
  # caret too, and gets back the folds its browser remembers.
  @read_only_events ~w(toggle_history run_preview set_preview_source refresh_last_match
    preview_sampling
    preview_full_body preview_inputs_change preview_inputs_reset preview_context_add
    preview_context_remove editing_focus editing_blur
    editing_cursor editing_start_editing toggle_change_diff toggle_activity_all
    editing_mark_seen editing_mark_open restore_folds)

  # Events that change nothing the editing session holds: reads, the
  # page's own folding, buffers that are not the pipeline yet, the step
  # outputs (written on the stored pipeline, not the draft), and Save and
  # the session's own buttons, which talk to the session themselves.
  @unsynced_events @read_only_events ++
                     ~w(save toggle_section_collapsed toggle_step_collapsed
                        toggle_part_collapsed toggle_otherwise_collapsed fold_section
                        update_new_label set_exchange_id_input
                        run_step forget_step_output use_recorded_call
                        editing_confirm_resolve editing_take_theirs editing_overwrite
                        editing_discard_ask editing_discard_cancel editing_discard
                        editing_discard_close)

  @no_json_paths %{request: [], response: []}

  # No value typed over a recorded input (`Pipelines.PreviewInputs`).
  @no_input_edits %{start: %{}, inner: %{}}

  @doc "No value typed over a recorded input: the preview's input edits at rest."
  def no_input_edits, do: @no_input_edits

  @doc """
  Logs `message` at `level` from this module (`Logger.log/2`). The
  editor's events (`Editor.Events`) log through here, so a level set for
  the editor, as its tests set one, covers them as it did when they were
  the editor's own clauses.
  """
  def log(level, message), do: Logger.log(level, message)

  # The Activity panel keeps as many entries as the session's snapshot
  # carries.
  @activity_kept 50

  # How long a folded section's or card's header shows what another
  # client just did inside it.
  @note_ms 5_000

  # Above this body size the preview runs in the background
  # (`background_preview?/2`).
  @background_preview_bytes 262_144

  @default_deadline_ms 10_000
  @over_limit_values ["refuse", "bypass"]
  @failure_log_level_values ["off", "debug", "info", "warning", "error"]

  @doc """
  Called by a step editor (a plugin's LiveComponent) with the step's new
  settings. `assigns` are the step editor's own: `notify` names this editor
  and `node_key` the step.
  """
  @spec notify_step_settings_changed(map(), map()) :: :ok
  def notify_step_settings_changed(%{notify: notify, node_key: key}, settings)
      when is_map(settings) do
    send_update(notify, %{step_settings_changed: {key, settings}})
    :ok
  end

  @doc """
  Called by a Script step editor for the starter of its step's input
  ("Generate from step input", or a switch of its mode: `mode`, the mode to
  write it for, `Script.Starter.starter/3`). This editor puts it in the step's source,
  or, when there is no input body to build from, sends the step editor
  (`myself`) a `generate_note` saying why.
  """
  @spec request_step_input(map(), :stream | :full_body) :: :ok
  def request_step_input(%{notify: notify, node_key: key, myself: myself}, mode \\ :full_body) do
    send_update(notify, %{step_input_requested: {key, myself, mode}})
    :ok
  end

  @doc """
  Convert list to map for UI editing
  """
  def list_to_map_for_ui(nil), do: %{}
  def list_to_map_for_ui([]), do: %{}

  def list_to_map_for_ui(list) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.into(%{}, fn {item, idx} -> {"item_#{idx}", item} end)
  end

  def list_to_map_for_ui(map) when is_map(map), do: map

  # The parameters of the pipeline's path template, for the From pickers'
  # `path` kind (`LocationPicker.hints/2`), in the form `NameHints` gives
  # header names.
  defp with_path_hints(name_hints, pipeline) do
    names =
      pipeline
      |> Map.get(:conditions)
      |> convert_map_to_list()
      |> PathParams.names()

    context = pipeline |> Map.get(:context) |> List.wrap() |> context_names()

    (name_hints || %{})
    |> Map.put(:path, Enum.map(names, &{&1, nil}))
    # The declared context names, the To place Context's suggestions; none
    # leaves the place out of the To pickers (`LocationPicker`).
    |> Map.put(:context, Enum.map(context, &{&1, nil}))
  end

  # A message of the editing session, forwarded by the host (the Pipelines
  # page, or the Workbench's pipeline tab, `Live.Shared.PipelineEditorHost`):
  # the session sends to the host's process.
  @impl true
  def update(%{editing_message: message}, socket),
    do: {:ok, on_session_message(socket, message)}

  # A folded header's note has been shown long enough (`@note_ms`); a
  # newer note in its place stays.
  def update(%{editing_note_expired: {region, id}}, socket) do
    notes =
      case socket.assigns.editing_notes do
        %{^region => %{id: ^id}} = notes -> Map.delete(notes, region)
        notes -> notes
      end

    {:ok, assign(socket, :editing_notes, notes)}
  end

  # A step editor's change (`notify_step_settings_changed/2`). A key the
  # tree no longer has (the step was removed in between) changes nothing.
  def update(%{step_settings_changed: {key, settings}}, socket) do
    sections = socket.assigns.sections

    cond do
      socket.assigns.read_only ->
        Logger.warning("PipelinesLive.Editor ignored a step change: the editor is read-only")
        {:ok, socket}

      match?({:ok, %{kind: :step}, _list, _index}, EditorTree.find(sections, key)) ->
        sections =
          EditorTree.update_node(sections, key, fn step ->
            Map.put(step, :settings, strip_direction(step.plugin, settings))
          end)

        {:ok, socket |> put_sections(sections) |> sync_session() |> refresh_preview()}

      true ->
        Logger.warning("PipelinesLive.Editor ignored a change to step #{key}: no such step")
        {:ok, socket}
    end
  end

  # A Script step editor's "Generate from step input"
  # (`request_step_input/1`).
  def update(%{step_input_requested: {key, step_editor, mode}}, socket) do
    sections = socket.assigns.sections

    found =
      if socket.assigns.read_only, do: :read_only, else: EditorTree.find(sections, key)

    case found do
      :read_only ->
        Logger.warning("PipelinesLive.Editor ignored a starter request: the editor is read-only")
        {:ok, socket}

      {:ok, %{kind: :step, plugin: "script", settings: settings}, _list, _index} ->
        case step_input_starter(socket, sections, key, mode) do
          {:ok, starter} ->
            send_update(step_editor, %{generate_note: nil})

            sections =
              EditorTree.update_node(sections, key, fn step ->
                step
                |> Map.put(:settings, with_starter_settings(settings, starter))
                |> Map.put(:generated, starter.source)
              end)

            {:ok, socket |> put_sections(sections) |> sync_session() |> refresh_preview()}

          {:none, why} ->
            Logger.info("PipelinesLive.Editor: no Script starter for step #{key}: #{why}")
            send_update(step_editor, %{generate_note: "No body before this step: #{why}."})
            {:ok, socket}
        end

      _other ->
        Logger.warning(
          "PipelinesLive.Editor ignored a starter request for step #{key}: no Script step there"
        )

        {:ok, socket}
    end
  end

  # The page rendered the editor again with the pipeline it opened on (a
  # patch that changed `preview_choice`): the unsaved edits stay, only the other
  # assigns and the preview's exchange follow.
  def update(%{pipeline: given} = assigns, %{assigns: %{given_pipeline: given}} = socket) do
    {:ok,
     socket
     |> assign(Map.delete(assigns, :pipeline))
     |> assign(:read_only_access, Map.get(assigns, :read_only, socket.assigns.read_only_access))
     |> assign_dom_prefix()
     |> put_read_only()
     |> assign_opened_exchange()
     |> assign_preview_target()
     |> refresh_preview()
     |> maybe_reveal_step()}
  end

  def update(%{pipeline: given} = assigns, socket) do
    pipeline = given

    pipeline =
      %{
        pipeline
        | conditions: list_to_map_for_ui(pipeline.conditions),
          labels: pipeline.labels || %{}
      }
      |> Map.put(:parameters, parameter_rows(Map.get(pipeline, :parameters)))
      |> Map.put(:context, context_rows(Map.get(pipeline, :context)))

    changeset = build_changeset(pipeline)
    socket_tenant_id = assigns[:tenant_id] || socket.assigns[:tenant_id]

    socket =
      socket
      |> assign(assigns)
      |> assign_dom_prefix()
      |> assign_new(:read_only, fn -> false end)
      |> assign(:read_only_access, Map.get(assigns, :read_only, false))
      |> assign(:pipeline, pipeline)
      |> assign(:sections, EditorTree.from_pipeline(pipeline, &stored_skipped/3))
      |> assign(:site, read_site(socket_tenant_id, pipeline))
      |> assign(:step_errors, %{})
      |> assign(:form, to_form(changeset))
      |> assign(:form_params, %{})
      |> assign(:form_error, nil)
      |> assign(:parameter_errors, [])
      |> assign(:context_errors, [])
      |> assign(:condition_types, ConditionEditor.match_types())
      |> assign_new(:proxy_user_options, fn ->
        ProxyUserCondition.options(assigns[:tenant_id], assigns[:current_user])
      end)
      |> assign_new(:granted_proxy_users, fn ->
        ProxyUser.granted_proxy_users(socket_tenant_id)
      end)
      |> assign_new(:show_history, fn -> false end)
      |> assign_new(:collapsed_sections, fn assigns -> empty_section_names(assigns.sections) end)
      |> assign(:given_pipeline, given)
      |> assign(:linked_exchange_id, Map.get(pipeline, :source_exchange_id))
      |> assign(:exchange_id_input, "")
      |> assign_new(:preview_choice, fn -> nil end)
      |> assign_new(:opened_from_exchange_id, fn -> nil end)
      |> assign_new(:reveal_step, fn -> nil end)
      |> assign_new(:revealed_step, fn -> nil end)
      |> assign_new(:running, fn -> nil end)
      |> assign_new(:preview_running, fn -> false end)
      |> assign_new(:preview_stale, fn -> false end)
      |> assign_new(:preview_failed, fn -> false end)
      |> assign_new(:preview_stale_full, fn -> false end)
      |> assign_new(:preview_generation, fn -> 0 end)
      # The variables other pipelines gave this one on the previewed
      # exchange (`Pipelines.PreviewInputs`), and the values typed over
      # them, for this editor session only.
      |> assign_new(:preview_inputs, fn -> PreviewInputs.none() end)
      |> assign_new(:preview_input_edits, fn -> @no_input_edits end)
      # The preview of a pipeline another calls (spec 059 FR-009): a field
      # per parameter (`PreviewInputs.load_parameters/4`), the declaration
      # they were read for, the values typed over them, and "Run as a
      # call" as the user set it (nil: on when the pipeline declares).
      |> assign_new(:preview_parameters, fn -> [] end)
      |> assign_new(:preview_parameters_for, fn -> nil end)
      |> assign_new(:preview_parameter_edits, fn -> %{} end)
      |> assign_new(:preview_as_call, fn -> nil end)
      # The drafts of the pipelines it calls open beside it in the
      # Workbench (`tell_draft/1`); none on the Pipelines page.
      |> assign_new(:called_drafts, fn -> %{} end)
      # The preview's Context group (spec 063): nil until the user edits
      # it (the rows are then worked out from the wrappers), else the rows.
      |> assign_new(:preview_context, fn -> nil end)
      |> assign_new(:response_paths_cache, fn -> nil end)
      # Sampling a large response body while editing, for this editor
      # session only (`Pipelines.BodySample`); `preview_full` while the
      # result shown is a run on the full body.
      |> assign_new(:preview_sampling, fn -> default_sampling() end)
      |> assign_new(:preview_full, fn -> false end)
      |> assign_new(:preview_large, fn -> false end)
      |> assign_new(:run_error, fn -> nil end)
      # An upstream call made before the pipeline is stored, held here
      # until Create saves it (`ApiActions.call_upstream/2`).
      |> assign_new(:unsaved_outputs, fn -> %{} end)
      |> assign(:step_outputs, read_step_outputs(pipeline, assigns, socket))
      |> assign_call_targets()
      |> assign_new(:nesting_pipelines, fn -> [] end)
      |> assign_last_match()
      |> assign_opened_exchange()
      |> assign_preview_target()
      |> assign(:new_label_key, "")
      |> assign(:new_label_value, "")
      # Read on every update: the note under the conditions follows the
      # tenant setting, and both reads are settings-cache lookups.
      |> assign(:body_matching_enabled, Settings.body_matching_enabled?(socket_tenant_id))
      |> assign(:body_match_max_bytes, Settings.get_body_match_max_bytes(socket_tenant_id))
      |> assign(:variables_licensed?, TenantVars.licensed?())
      |> assign_variable_warnings()
      |> assign_new(:editing, fn -> nil end)
      |> assign_new(:editing_diverged, fn -> nil end)
      |> assign_new(:editing_confirm, fn -> nil end)
      |> assign_new(:editing_discard_confirm, fn -> false end)
      |> assign_new(:editing_dirty, fn -> false end)
      |> assign_new(:editing_clients, fn -> [] end)
      |> assign_new(:editing_refused, fn -> [] end)
      |> assign_new(:editing_activity, fn -> [] end)
      |> assign_new(:editing_activity_all, fn -> false end)
      |> assign_new(:editing_changes, fn -> [] end)
      |> assign_new(:editing_change_open, fn -> MapSet.new() end)
      |> assign_new(:editing_notes, fn -> %{} end)
      |> assign_new(:editing_focus, fn -> nil end)
      |> assign_new(:editing_watching, fn -> nil end)
      |> assign_new(:editing_can_start, fn -> false end)
      |> assign_new(:session_errors, fn -> %{} end)
      |> assign_new(:session_form_errors, fn -> [] end)
      |> join_session()
      |> put_read_only()
      |> refresh_preview()
      |> maybe_reveal_step()

    {:ok, socket}
  end

  # `reveal_step` (`{id, ref}`, the page's `?step=` param, a step id or
  # a node key, `reveal_target/2`): the node, the containers and
  # branches or catches around it and its section unfold, and the
  # browser brings its card into view with a flash. For this user only:
  # the folding is the page's own state and the editing focus does not
  # move, so nobody else in the draft sees anything. Each ref is acted on
  # once; later renders hand the same one back. An id no node has
  # changes nothing and is logged.

  # What every DOM id of the editor starts with (`dom_prefix`): nothing on
  # the Pipelines page, the pane's prefix in another pane of the Workbench
  # (`Workbench.dom_prefix/1`), so two editors drawn at once have ids of
  # their own. Its form's id is what the editing session's events to the
  # `EditingFocus` hook name (`EditingFeedback.push/3`).
  defp assign_dom_prefix(socket) do
    socket = assign_new(socket, :dom_prefix, fn -> "" end)
    assign(socket, :editing_scope, socket.assigns.dom_prefix <> "pipeline-editor-form")
  end

  defp maybe_reveal_step(
         %{assigns: %{reveal_step: {id, _ref} = request, revealed_step: revealed}} = socket
       )
       when request != revealed do
    socket = assign(socket, :revealed_step, request)
    sections = socket.assigns.sections

    case reveal_target(sections, id) do
      {node, list_key} ->
        socket
        |> assign(:sections, unfold_path(sections, node.key, list_key))
        |> unfold_section(EditorTree.section_of_list(sections, list_key))
        |> push_event("pipeline_scroll_to_node", %{key: node.key, flash: true})

      nil ->
        Logger.warning(
          "PipelinesLive.Editor: no step #{inspect(id)} to bring into view " <>
            "in pipeline #{inspect(socket.assigns.pipeline.id)}"
        )

        socket
    end
  end

  defp maybe_reveal_step(socket), do: socket

  # The node a link names: by its step id (the id the pipeline stores,
  # unique in it, the one a link can know), else by the editor's own node
  # key, which lives only as long as this editor.
  defp reveal_target(sections, id) do
    walked = EditorTree.walk(sections)

    found =
      Enum.find(walked, fn {node, _list, _index} -> Map.get(node, :step_id) == id end) ||
        Enum.find(walked, fn {node, _list, _index} -> node.key == id end)

    case found do
      {node, list_key, _index} -> {node, list_key}
      nil -> nil
    end
  end

  # The node `key`, in `list_key`, unfolded with every container and
  # branch or catch it lies in.
  defp unfold_path(sections, key, list_key) do
    unfold = &Map.put(&1, :collapsed, false)

    sections
    |> enclosing(list_key, [{:node, key}])
    |> Enum.reduce(sections, fn
      {:node, node_key}, acc -> EditorTree.update_node(acc, node_key, unfold)
      {:part, part_key}, acc -> EditorTree.update_part(acc, part_key, unfold)
    end)
  end

  defp enclosing(sections, list_key, acc) do
    owner =
      Enum.find(EditorTree.walk(sections), fn {node, _list, _index} ->
        Enum.any?(EditorTree.child_lists(node), &(elem(&1, 0) == list_key))
      end)

    case owner do
      nil ->
        acc

      {node, owner_list, _index} ->
        acc = if EditorTree.part?(sections, list_key), do: [{:part, list_key} | acc], else: acc
        enclosing(sections, owner_list, [{:node, node.key} | acc])
    end
  end

  @doc """
  A change to the tree: the save's errors were about the tree as it was.
  """
  def put_sections(socket, sections) do
    socket
    |> assign(:sections, sections)
    |> assign(:step_errors, %{})
    |> assign_variable_warnings()
  end

  # ── the editing session (feature 055) ───────────────────────────────────
  #
  # The document lives in an editing session (`ReactiveProxy.Editing.Session`)
  # while the editor is open: its working copy is written to a draft row on
  # every change, survives a reload, and is what Save stores. The editor
  # keeps its own state for the page and changes it as before; after each
  # change `sync_session/1` sends the difference (`EditorSync`,
  # `Editing.Diff`). A page that is not connected yet, or a session that
  # could not be reached, edits without one and saves as before.

  defp join_session(socket) do
    cond do
      socket.assigns[:editing] -> socket
      not connected?(socket) -> socket
      is_nil(socket.assigns[:tenant_id]) -> socket
      true -> do_join_session(socket)
    end
  end

  defp do_join_session(socket) do
    %{tenant_id: tenant_id, current_user: user, given_pipeline: given} = socket.assigns

    # A new pipeline's draft is a session of its own under a random id; a
    # host that shows the editor again later (the Workbench's tab, after a
    # switch) names the one it started with (`new_document_id`).
    key =
      cond do
        given.id -> Sessions.key(tenant_id, :pipeline, given.id)
        doc_id = socket.assigns[:new_document_id] -> Sessions.key(tenant_id, :pipeline, doc_id)
        true -> Sessions.new_key(tenant_id, :pipeline)
      end

    mode = if socket.assigns.read_only_access, do: :watch, else: :edit

    with {:ok, pid} <- Sessions.open(key, seed: seed(given)),
         {:ok, client_id, snapshot, watching} <- join_as(pid, user, mode) do
      socket
      |> assign(:editing, %{
        pid: pid,
        client_id: client_id,
        key: key,
        doc: snapshot.document,
        rev: snapshot.rev
      })
      |> assign(:editing_watching, watching)
      |> put_read_only()
      |> assign_snapshot_state(snapshot)
      |> show_document(snapshot.document)
      |> tell_new_draft(key)
      |> tell_session()
    else
      error ->
        Logger.error(
          "PipelinesLive.Editor: no editing session for #{inspect(key)}, editing without one: " <>
            inspect(error)
        )

        assign(socket, :editing, nil)
    end
  catch
    :exit, reason ->
      Logger.error("PipelinesLive.Editor: the editing session did not answer: #{inspect(reason)}")
      assign(socket, :editing, nil)
  end

  # Joins in `mode`. Without the `:collaborative_editing` gate a session
  # takes one editing user: refused, the editor watches instead and names
  # who edits (`watching`, nil when editing).
  defp join_as(pid, user, mode) do
    case Session.join(pid, user, mode: mode) do
      {:ok, client_id, snapshot} ->
        {:ok, client_id, snapshot, nil}

      {:error, {:editor_cap, names}} ->
        Logger.warning(
          "PipelinesLive.Editor: #{Enum.join(names, ", ")} edits this pipeline and the licence allows one editor, watching"
        )

        case Session.join(pid, user, mode: :watch) do
          {:ok, client_id, snapshot} -> {:ok, client_id, snapshot, names}
          other -> other
        end

      other ->
        other
    end
  end

  @doc """
  The editor is read-only for a member who may not write pipelines (the
  page's `read_only`, kept as `read_only_access`) and while it watches
  someone else edit. The page, whose Update buttons sit outside the
  component, hears when watching starts or ends.
  """
  def put_read_only(socket) do
    watching? = not is_nil(socket.assigns[:editing_watching])

    if socket.assigns[:editing_watching_told] != watching?,
      do: notify_host(socket, {:pipeline_editor_watching, watching?})

    socket
    |> assign(:read_only, socket.assigns.read_only_access or watching?)
    |> assign(:editing_watching_told, watching?)
  end

  # A new pipeline has no id until it is saved; its draft's "new:<uuid>" is
  # what the page tells the assistant, so the agent can join the same draft.
  defp tell_new_draft(socket, {_tenant_id, :pipeline, "new:" <> _ = document_id}) do
    notify_host(socket, {:pipeline_editor_new_draft, document_id})
    socket
  end

  defp tell_new_draft(socket, _key), do: socket

  @doc """
  Sends `message` (`Live.Shared.PipelineEditorHost.message/2`) to the
  editor's LiveView process. A page gets it as it is; the Workbench, which
  can draw two editors at once (one in each pane), gets it as
  `{:workbench_item, host_tag, message}`, `host_tag` being the key of the
  tab the editor is drawn in (`Workbench.PipelineEditorItem`), so it reaches
  that tab and no other.
  """
  def notify_host(socket, message) do
    case socket.assigns[:host_tag] do
      nil -> send(self(), message)
      tag -> send(self(), {:workbench_item, tag, message})
    end
  end

  @doc """
  The session this editor is in, for the page: a live component has no
  unmount, so the page leaves it once it shows another editor or none
  (`Live.Shared.ModalEditorNav.release_session/2`).
  """
  def tell_session(%{assigns: %{editing: %{pid: pid, client_id: client_id}}} = socket) do
    notify_host(socket, {:pipeline_editor_session, socket.assigns.id, pid, client_id})
    socket
  end

  def tell_session(socket), do: socket

  # Whether the draft has unsaved changes. The page, whose Close sits
  # outside the component and asks first while it has, hears when it
  # changes.
  defp put_dirty(socket, dirty?) do
    if socket.assigns[:editing_dirty_told] != dirty?,
      do: notify_host(socket, {:pipeline_editor_dirty, dirty?})

    socket
    |> assign(:editing_dirty, dirty?)
    |> assign(:editing_dirty_told, dirty?)
    |> tell_draft()
  end

  # The Workbench's tab hears the draft when it changes (`draft_told`), so
  # the editors open beside this one whose pipelines call it, or run inside
  # it, preview on it (`Workbench.PipelineEditorItem`): the pipeline as the
  # preview runs it and its name, nil while nothing is unsaved or it is not
  # stored yet (nothing can name it). With it go the ids of the pipelines
  # this one's preview runs on the way out (`PreviewInputs`' `outer`), so
  # the tab knows whose drafts this preview takes. The Pipelines page hosts
  # one editor and hears none.
  defp tell_draft(%{assigns: %{host_tag: tag}} = socket) when not is_nil(tag) do
    draft =
      if socket.assigns[:editing_dirty] == true and is_binary(socket.assigns.pipeline.id) and
           Map.has_key?(socket.assigns, :sections) do
        pipeline = preview_pipeline(socket)
        %{name: pipeline.name, pipeline: pipeline}
      end

    told = {draft, outer_ids(socket.assigns)}

    case socket.assigns do
      %{draft_told: ^told} ->
        socket

      _changed ->
        notify_host(socket, {:pipeline_editor_draft, draft, elem(told, 1)})
        assign(socket, :draft_told, told)
    end
  end

  defp tell_draft(socket), do: socket

  defp outer_ids(assigns) do
    case assigns[:preview_inputs] do
      %{outer: [_ | _] = outer} -> Enum.map(outer, &to_string(Map.get(&1, :id)))
      _none -> []
    end
  end

  # What a pipeline not saved yet starts with: the fields the page gave the
  # editor (a seed from an exchange), the session's defaults for the rest.
  defp seed(%{id: nil} = given) do
    given
    |> Map.take(
      Enum.map(Document.meta_fields(), &String.to_existing_atom/1) ++
        [:conditions, :labels, :parameters, :context, :source_exchange_id | Flow.keys()]
    )
    |> Map.reject(fn {_field, value} -> is_nil(value) end)
  end

  defp seed(_given), do: %{}

  @doc "An editing session's snapshot on the socket: whether the draft diverged, whether it is dirty, its clients and activity, any open confirmation cleared."
  def assign_snapshot_state(socket, snapshot) do
    socket
    |> assign(:editing_diverged, snapshot.diverged)
    |> assign(:editing_confirm, nil)
    |> assign(:editing_discard_confirm, false)
    |> put_dirty(snapshot.dirty)
    |> assign(:editing_clients, snapshot.clients)
    |> assign(:editing_activity, Map.get(snapshot, :activity, []))
    |> assign_changes(Map.get(snapshot, :changes, []))
    |> assign_can_start()
  end

  # A watcher may start editing once nobody else edits, here or on another
  # instance, unless it may not write pipelines at all.
  defp assign_can_start(socket) do
    me = socket.assigns.editing && socket.assigns.editing.client_id

    can? =
      not is_nil(socket.assigns.editing_watching) and not socket.assigns.read_only_access and
        not Enum.any?(socket.assigns.editing_clients, fn client ->
          client.id != me and to_string(client.mode) == "edit"
        end)

    assign(socket, :editing_can_start, can?)
  end

  @doc """
  The editor's state from the session's document: the tree (keeping the
  keys and folding of what it already showed), the match conditions,
  labels, form fields and linked exchange.
  """
  def show_document(socket, doc) do
    current = socket.assigns.pipeline

    meta =
      Map.new(Document.meta_fields(), fn field -> {String.to_existing_atom(field), doc[field]} end)

    pipeline =
      current
      |> Map.merge(meta)
      |> Map.put(:conditions, match_conditions(doc["conditions"], current.conditions))
      |> Map.put(:labels, doc["labels"] || %{})
      |> Map.put(:parameters, parameter_rows(doc["parameters"]))
      |> Map.put(:context, context_rows(doc["context"]))

    socket
    |> assign(:pipeline, pipeline)
    |> assign(
      :sections,
      EditorTree.from_document(doc, socket.assigns.sections, &stored_skipped/3)
    )
    |> assign(:linked_exchange_id, doc["source_exchange_id"])
    |> assign(:form, to_form(build_changeset(pipeline)))
    |> assign(:form_params, %{})
    |> assign_variable_warnings()
  end

  # The match conditions as the condition editor holds them, each under the
  # key it had when the editor already showed it.
  defp match_conditions(conditions, shown) do
    shown = if is_map(shown), do: shown, else: %{}

    by_eid =
      for {key, %{"_eid" => eid}} <- shown, into: %{}, do: {eid, key}

    # Shown before the session named them (the editor's first render): the
    # keys they had, in their order.
    unnamed =
      shown
      |> Enum.reject(fn {_key, condition} ->
        is_map(condition) and Map.has_key?(condition, "_eid")
      end)
      |> Enum.sort_by(fn {key, _condition} -> EditorTree.key_order(key) end)
      |> Enum.map(&elem(&1, 0))

    {pairs, _unnamed} =
      conditions
      |> List.wrap()
      |> Enum.with_index()
      |> Enum.map_reduce(unnamed, fn {condition, index}, unnamed ->
        case {Map.fetch(by_eid, condition["_eid"]), unnamed} do
          {{:ok, key}, unnamed} -> {{key, condition}, unnamed}
          {:error, [key | rest]} -> {{key, condition}, rest}
          {:error, []} -> {{free_key(shown, index), condition}, []}
        end
      end)

    Map.new(pairs)
  end

  defp free_key(shown, index) do
    key = "item_#{index}"
    if Map.has_key?(shown, key), do: EditorTree.new_key("cond_"), else: key
  end

  @doc """
  Sends the editor's changes to the session.
  """
  def sync_session(%{assigns: %{editing: %{} = editing, read_only: false}} = socket) do
    {sections, conditions} =
      EditorSync.assign_ids(
        socket.assigns.sections,
        socket.assigns.pipeline.conditions,
        editing.doc
      )

    wanted =
      EditorSync.wanted(%{
        sections: sections,
        match_conditions: conditions,
        labels: socket.assigns.pipeline.labels,
        parameters: stored_parameters(Map.get(socket.assigns.pipeline, :parameters)),
        context: Map.get(socket.assigns.pipeline, :context) || [],
        meta: form_meta(socket),
        linked_exchange_id: socket.assigns.linked_exchange_id,
        strip: &strip_direction/2
      })

    %{ops: ops, refused: refused, doc: doc} = Diff.diff(editing.doc, wanted)

    socket =
      socket
      |> forget_stale(ops)
      |> assign(:sections, sections)
      |> assign(:pipeline, %{socket.assigns.pipeline | conditions: conditions})

    case send_ops(editing, ops) do
      {:ok, rev, []} ->
        socket
        |> assign(:editing, %{editing | doc: doc, rev: rev})
        |> put_dirty(socket.assigns.editing_dirty or ops != [])
        |> apply_renames(ops)
        |> assign(:editing_refused, refused)
        |> show_refusals(refused)

      # Some operations were refused (a node removed in the meantime), the
      # others landed: the copy is the
      # session's document with those, and the refused fields show the
      # session's values again, with the reason on their node.
      {:ok, rev, session_refused} ->
        refused_ops = Enum.map(session_refused, &elem(&1, 0))
        applied = Enum.reject(ops, &(&1 in refused_ops))

        socket
        |> assign(:editing, %{editing | doc: doc_with(editing.doc, applied), rev: rev})
        |> put_dirty(socket.assigns.editing_dirty or applied != [])
        |> apply_renames(applied)
        |> then(&show_document(&1, &1.assigns.editing.doc))
        |> assign(:editing_refused, [])
        |> show_refusals(session_refused)

      {:error, reason} ->
        Logger.warning(
          "PipelinesLive.Editor: the editing session refused a change (#{inspect(reason)}), reloading its copy"
        )

        resync(socket)
    end
  end

  def sync_session(socket), do: socket

  # Sends the operations in order. A refusal of one operation (a node
  # already gone) does not stop the others; any other refusal does, and
  # the editor then takes the session's copy.
  defp send_ops(editing, ops) do
    ops
    |> Enum.reduce_while({:ok, editing.rev, []}, fn op, {:ok, last, refused} ->
      case Session.apply(editing.pid, editing.client_id, op) do
        {:ok, rev} ->
          {:cont, {:ok, rev, refused}}

        {:error, :gone = reason} ->
          Logger.warning(
            "PipelinesLive.Editor: the editing session refused #{inspect(op["type"])}: #{inspect(reason)}"
          )

          {:cont, {:ok, last, [{op, reason} | refused]}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, rev, refused} -> {:ok, rev, Enum.reverse(refused)}
      error -> error
    end
  catch
    :exit, reason -> {:error, {:session_down, reason}}
  end

  defp doc_with(doc, ops) do
    Enum.reduce(ops, doc, fn op, doc ->
      case Document.apply(doc, op) do
        {:ok, doc, _applied} ->
          doc

        {:error, reason} ->
          Logger.warning(
            "PipelinesLive.Editor: an operation the session took does not apply to the copy: #{inspect(reason)}"
          )

          doc
      end
    end)
  end

  # The form's fields as the document holds them (string keys); a value the
  # form could not cast keeps the one before.
  defp form_meta(socket) do
    changeset = socket.assigns.form.source

    Map.new(Document.meta_fields(), fn field ->
      {field, Ecto.Changeset.get_field(changeset, String.to_existing_atom(field))}
    end)
  end

  # A node the session renamed is known by its new id from now on.
  defp apply_renames(socket, ops) do
    renames =
      for %{"type" => "set_node", "field" => "step_id", "id" => old, "value" => new} <- ops,
          into: %{},
          do: {old, new}

    if renames == %{} do
      socket
    else
      sections =
        socket.assigns.sections
        |> EditorTree.walk()
        |> Enum.reduce(socket.assigns.sections, fn {node, _list, _index}, sections ->
          case Map.fetch(renames, Map.get(node, :doc_id)) do
            {:ok, new} -> EditorTree.update_node(sections, node.key, &Map.put(&1, :doc_id, new))
            :error -> sections
          end
        end)

      socket
      |> assign(:sections, sections)
      |> follow_rename(renames)
    end
  end

  # Where this client is goes by the node's id: typing in its Id field
  # renames it, so the editor tells the session it is in the new id.
  defp follow_rename(%{assigns: %{editing_focus: {old, field}}} = socket, renames)
       when is_map_key(renames, old) do
    socket
    |> assign(:editing_focus, nil)
    |> move_focus(Map.fetch!(renames, old), field)
  end

  defp follow_rename(socket, _renames), do: socket

  @doc """
  A change the session would refuse (a taken or malformed step id, a
  plugin moved where it may not run) stays on the page, with the reason
  on its node, until it is put right.
  """
  def show_refusals(socket, []), do: socket

  def show_refusals(socket, refused) do
    keys =
      socket.assigns.sections
      |> EditorTree.walk()
      |> Map.new(fn {node, _list, _index} -> {Map.get(node, :doc_id), node.key} end)

    {by_node, other} =
      Enum.reduce(refused, {%{}, []}, fn {op, reason}, {by_node, other} ->
        message = refusal_text(reason)

        case Map.fetch(keys, op["id"]) do
          {:ok, key} -> {Map.update(by_node, key, [message], &(&1 ++ [message])), other}
          :error -> {by_node, other ++ [message]}
        end
      end)

    socket
    |> assign(:step_errors, Map.merge(socket.assigns.step_errors, by_node))
    |> then(&if(other == [], do: &1, else: assign(&1, :form_error, Enum.join(other, " "))))
  end

  defp refusal_text({:invalid, message}), do: message
  defp refusal_text(:gone), do: "This was removed in the meantime."
  defp refusal_text(other), do: inspect(other)

  # Throws the editor's copy away for the session's.
  defp resync(%{assigns: %{editing: %{} = editing}} = socket) do
    snapshot = Session.snapshot(editing.pid)

    socket
    |> assign(:editing, %{editing | doc: snapshot.document, rev: snapshot.rev})
    |> assign_snapshot_state(snapshot)
    |> show_document(snapshot.document)
  catch
    :exit, reason ->
      Logger.error(
        "PipelinesLive.Editor: the editing session is gone (#{inspect(reason)}), joining again"
      )

      socket |> assign(:editing, nil) |> join_session()
  end

  defp resync(socket), do: socket

  # The pipeline fields another client set: a Save does not take them from
  # the submitted form until this page changes them again
  # (`EditingPostedFields`).
  defp mark_stale(socket, ops) do
    set = MapSet.new(EditorSync.fields_set(ops))

    assign(
      socket,
      :editing_stale,
      MapSet.union(socket.assigns[:editing_stale] || MapSet.new(), set)
    )
  end

  defp forget_stale(socket, ops) do
    set = MapSet.new(EditorSync.fields_set(ops))

    assign(
      socket,
      :editing_stale,
      MapSet.difference(socket.assigns[:editing_stale] || MapSet.new(), set)
    )
  end

  # Another client's values into the fields this page shows: LiveView leaves
  # a focused input's value alone, so `EditingFocus` sets it while the user
  # has not typed there (`EditorSync.field_values/3`).
  # A condition's inputs by their DOM ids (`pipeline-condition-<key>-<field>`,
  # match, branch and catch conditions alike), by the keys they had here.
  defp condition_values(socket, before, after_ops, ops) do
    key_of =
      EditingPostedFields.keys_by_eid([
        socket.assigns.pipeline.conditions,
        socket.assigns.sections
      ])

    EditingPostedFields.condition_values(before, after_ops, ops, key_of, "pipeline-condition-")
  end

  defp push_field_values(socket, []), do: socket

  defp push_field_values(socket, values) do
    values = EditingPostedFields.prefix_ids(values, socket.assigns.dom_prefix)
    EditingFeedback.push(socket, "editing:field-value", %{values: values})
  end

  defp on_session_message(%{assigns: %{editing: nil}} = socket, _message), do: socket

  defp on_session_message(socket, {:ops, rev, entries}) do
    editing = socket.assigns.editing

    cond do
      # Our own, already applied when they were sent.
      rev <= editing.rev ->
        socket

      rev - length(entries) == editing.rev ->
        doc =
          Enum.reduce(entries, editing.doc, fn %{op: op}, doc ->
            case Document.apply(doc, op) do
              {:ok, doc, _applied} ->
                doc

              {:error, reason} ->
                Logger.warning(
                  "PipelinesLive.Editor: another client's #{inspect(op["type"])} does not apply to the copy: #{inspect(reason)}"
                )

                doc
            end
          end)

        before = EditingInside.places(socket.assigns.sections)
        ops = Enum.map(entries, & &1.op)

        socket
        |> assign(:editing, %{editing | doc: doc, rev: rev})
        |> mark_stale(ops)
        |> put_dirty(true)
        # A step another client renamed keeps its key (its card, its step
        # editor and its folding) under the new id: without this the tree
        # took it for a new node and remounted its card on every keystroke
        # in the other's Id field.
        |> apply_renames(Enum.map(entries, & &1.op))
        |> show_document(doc)
        |> push_field_values(
          EditorSync.field_values(editing.doc, doc, ops) ++
            condition_values(socket, editing.doc, doc, ops)
        )
        |> EditingFeedback.after_ops(entries, doc, editing.doc)
        |> note_inside(entries, before)
        |> refresh_preview()

      true ->
        socket |> resync() |> refresh_preview()
    end
  end

  defp on_session_message(socket, {:resync, snapshot}) do
    before = socket.assigns.editing.doc
    # What changed against this copy, as the operations that would have
    # done it: the same marks and pushes as another client's operations.
    %{ops: changed} = Diff.diff(before, snapshot.document)

    socket
    |> assign(:editing, %{socket.assigns.editing | doc: snapshot.document, rev: snapshot.rev})
    |> mark_stale(changed)
    |> assign_snapshot_state(snapshot)
    |> show_document(snapshot.document)
    |> push_field_values(
      EditorSync.field_values(before, snapshot.document, changed) ++
        condition_values(socket, before, snapshot.document, changed)
    )
    |> refresh_preview()
  end

  defp on_session_message(socket, {:diverged, info}),
    do: socket |> assign(:editing_diverged, info) |> assign(:editing_confirm, nil)

  defp on_session_message(socket, {:presence, clients}) do
    socket
    |> assign(:editing_clients, clients)
    |> assign_can_start()
    |> EditingFeedback.push("editing:clients", %{
      ids: Enum.map(clients, & &1.id),
      typing: for(client <- clients, client[:typing], do: client.id)
    })
    |> EditingFeedback.after_presence(clients, socket.assigns.editing.doc)
  end

  # Another client's pointer or caret: straight on to the EditingFocus
  # hook, which draws it. No assign, no render.
  defp on_session_message(socket, {:cursor, info}) do
    EditingFeedback.push(socket, "editing:cursor", %{
      client_id: info.client_id,
      name: info.name,
      kind: info.kind,
      position: info.position,
      color: EditingPresence.solid_color(info.client_id)
    })
  end

  defp on_session_message(socket, {:activity, entries}),
    do: update(socket, :editing_activity, &Enum.take(&1 ++ entries, -@activity_kept))

  defp on_session_message(socket, {:changes, items}), do: assign_changes(socket, items)

  defp on_session_message(socket, {:errors, errors}), do: assign_session_errors(socket, errors)

  # A new pipeline saved by another member of its draft (the assistant, a
  # colleague): the session ended with the create, so the editor follows
  # it to the stored pipeline as after its own Save. Its own save has
  # already let go of `editing` by the time this arrives.
  defp on_session_message(
         %{assigns: %{editing: %{key: {_tenant_id, :pipeline, "new:" <> _}}}} = socket,
         {:committed, %{created: true, pipeline_id: id}}
       ) do
    # Someone else's save: its warnings were theirs to see.
    created(socket, id, false, [])

    socket
    |> put_dirty(false)
    |> assign(:editing, nil)
  end

  defp on_session_message(socket, {:committed, _info}) do
    socket
    |> put_dirty(false)
    |> assign(:editing_confirm, nil)
    |> assign(:editing_discard_confirm, false)
  end

  defp on_session_message(socket, :discarded) do
    socket
    |> assign(:editing, nil)
    |> assign(:form_error, "This pipeline was deleted, or its draft discarded, elsewhere.")
  end

  defp on_session_message(socket, _message), do: socket

  # The session's save check, live: messages about a node go on its card
  # (by its key), the others above the steps. They replace the previous
  # check's, never the refusals the editor itself shows.
  defp assign_session_errors(socket, errors) do
    keys =
      socket.assigns.sections
      |> EditorTree.walk()
      |> Map.new(fn {node, _list, _index} -> {Map.get(node, :doc_id), node.key} end)

    {by_node, other} =
      Enum.reduce(errors, {%{}, []}, fn {where, messages}, {by_node, other} ->
        case Map.fetch(keys, where) do
          {:ok, key} -> {Map.put(by_node, key, messages), other}
          :error -> {by_node, other ++ messages}
        end
      end)

    socket
    |> assign(:session_errors, by_node)
    |> assign(:session_form_errors, other)
  end

  # The draft's changes (`Editing.DraftDiff`); a diff left open stays open
  # while its item is still there.
  defp assign_changes(socket, items) when is_list(items) do
    keys = MapSet.new(items, & &1.key)

    socket
    |> assign(:editing_changes, items)
    |> update(:editing_change_open, &MapSet.intersection(&1, keys))
  end

  # Another client's operations that land inside a folded section or card:
  # its header says so, in that client's colour, for `@note_ms`. An
  # unfolded part shows the change itself.
  defp note_inside(socket, entries, before) do
    now = EditingInside.places(socket.assigns.sections)
    folded = folded_regions(socket.assigns)

    entries
    |> Enum.flat_map(fn %{op: op} = entry ->
      op
      |> EditingInside.touched(before, now)
      |> Enum.filter(&MapSet.member?(folded, &1))
      |> Enum.map(&{&1, entry})
    end)
    |> Enum.reduce(socket, fn {region, entry}, socket ->
      {text, code} = EditingInside.note(entry[:by], entry.op)
      id = System.unique_integer([:positive])

      note = %{
        id: id,
        text: text,
        code: code,
        color: EditingPresence.name_solid_color(entry[:by], socket.assigns.editing_clients)
      }

      Phoenix.LiveView.send_update_after(
        socket.assigns.myself,
        %{editing_note_expired: {region, id}},
        @note_ms
      )

      update(socket, :editing_notes, &Map.put(&1, region, note))
    end)
  end

  # The folded sections, cards and branches or catches
  # (`toggle_section_collapsed`, `toggle_step_collapsed`,
  # `toggle_part_collapsed`), as regions (`EditingInside`).
  defp folded_regions(assigns) do
    sections = Enum.map(assigns.collapsed_sections, &{:section, &1})
    walked = EditorTree.walk(assigns.sections)

    cards =
      for {node, _list, _index} <- walked,
          Map.get(node, :collapsed, false),
          do: {:card, node.key}

    parts =
      for {node, _list, _index} <- walked,
          part <- node_parts(node),
          Map.get(part, :collapsed, false),
          do: {:part, part.key}

    MapSet.new(sections ++ cards ++ parts)
  end

  defp node_parts(%{kind: :choice, branches: branches}), do: branches
  defp node_parts(%{kind: :try, catches: catches}), do: catches
  defp node_parts(_step), do: []

  @doc """
  ── where this client is ────────────────────────────────────────────────

  The `EditingFocus` hook reports the node this client is in, and the
  field in it (or none); the session shows it to the others. Nothing is
  held: the others' fields stay enabled and the last change wins.
  """

  def move_focus(%{assigns: %{editing: nil}} = socket, _node, _field),
    do: assign(socket, :editing_focus, nil)

  def move_focus(socket, node, field) do
    %{editing: editing, editing_focus: old} = socket.assigns
    new = if node, do: {node, field}

    if new == old do
      socket
    else
      Session.focus(editing.pid, editing.client_id, node, field)
      assign(socket, :editing_focus, new)
    end
  end

  @doc """
  Created: a new pipeline's session ends with its create. Kept open, the
  page opens the editor again on the stored pipeline (its own session);
  unread back, it closes as on Save and close. Either way the page shows
  the save's `warnings` (`{:pipeline_saved, action, warnings}`): the
  editor component that holds them now is replaced by the edit route's.
  """
  def created(socket, id, close?, warnings) do
    case Ash.get(ReactiveProxy.Pipelines.Pipeline, id, actor: socket.assigns.current_user) do
      {:ok, pipeline} ->
        keep_unsaved_outputs(socket, pipeline)

        notify_host(
          socket,
          {:pipeline_saved, if(close?, do: :created, else: {:created_open, pipeline}), warnings}
        )

      {:error, error} ->
        Logger.error(
          "PipelinesLive.Editor: created pipeline #{id} could not be read back: #{inspect(error)}"
        )

        notify_host(socket, {:pipeline_saved, :created, warnings})
    end
  end

  @doc """
  The last save's warnings, shown by the page above the Save bar, go
  with a failed save, a discarded draft and *Take theirs*: what they
  warned about is no longer what the editor holds.
  """
  def clear_save_warnings(socket) do
    notify_host(socket, :pipeline_editor_save_warnings_cleared)
    socket
  end

  @doc """
  The tenant variables the sections and the match conditions reference
  that the tenant does not define (`TenantVars.warnings/3`). Recomputed
  only where the sections or the match conditions change; a save does
  not refuse them, so they are a note, not an error.
  """
  def assign_variable_warnings(socket) do
    %{sections: sections, pipeline: pipeline} = socket.assigns

    warnings =
      TenantVars.warnings(
        stored_sections(sections),
        convert_map_to_list(Map.get(pipeline, :conditions)),
        socket.assigns[:tenant_id]
      )

    assign(socket, :variable_warnings, warnings)
  end

  @doc """
  The pipeline's stored sections and On error, for the step ids save gives
  and the exemptions of stored steps.
  """
  def previous_sections(socket_or_assigns) do
    pipeline = Map.get(socket_or_assigns, :given_pipeline) || %{}
    Map.new(Flow.keys(), &{Atom.to_string(&1), Flow.get(pipeline, &1)})
  end

  # The tenant's other pipelines a Call step may name, `%{id, name, calls,
  # inputs, parameters}` (`inputs`: the names each reads, `CallInputs.refs/1`,
  # `parameters`: its declaration, `Pipelines.Declarations`, for the Call
  # editor's fields), read once, when the editor connects. The same read
  # gives `nesting_pipelines`, what `Pipelines.Nesting` needs of each for
  # the nesting lists (`nesting_entry/1`).
  defp assign_call_targets(socket) do
    cond do
      Map.has_key?(socket.assigns, :call_targets) ->
        socket

      not connected?(socket) ->
        socket
        |> assign(:call_targets, [])
        |> assign(:nesting_pipelines, [])

      true ->
        pipelines = read_tenant_pipelines(socket.assigns)

        socket
        |> assign(:call_targets, Enum.map(pipelines, &call_target/1))
        |> assign(:nesting_pipelines, Enum.map(pipelines, &nesting_entry/1))
    end
  end

  defp read_tenant_pipelines(%{tenant_id: tenant_id, current_user: user} = assigns) do
    own_id = assigns.pipeline.id

    Pipelines.Pipeline
    |> Ash.Query.select(
      [:id, :name, :parameters, :context, :host_pattern, :priority, :enabled, :conditions] ++
        Flow.keys()
    )
    |> Ash.Query.sort(name: :asc)
    |> Ash.read(actor: user, tenant: tenant_id)
    |> case do
      {:ok, pipelines} ->
        Enum.reject(pipelines, &(&1.id == own_id))

      {:error, error} ->
        Logger.error(
          "PipelinesLive.Editor: failed to read the pipelines of tenant #{tenant_id} " <>
            "for the Call editor and the nesting lists: #{inspect(error)}"
        )

        []
    end
  end

  defp read_tenant_pipelines(_assigns), do: []

  @doc """
  What a Call step's editor (`Plugins.CallEditor`'s `pipelines`) needs of
  a pipeline it may call: its id and name, the pipelines it calls, the
  inputs it reads and its declared parameters.
  """
  @spec call_target(map()) :: map()
  def call_target(pipeline) do
    %{
      id: pipeline.id,
      name: pipeline.name,
      calls: stored_calls(pipeline),
      inputs: CallInputs.refs(pipeline),
      parameters: pipeline.parameters || []
    }
  end

  # What `Nesting.inner/2` and `Nesting.wrappers/2` read of another
  # pipeline, and the inner parameters it fills worked out once
  # (`Nesting.outer_fills/1`). Only the Implementation's first node is kept:
  # it is the pivot, all `Nesting.endpoint?/1` and `wrapper?/1` look at,
  # and the sections are not held for every pipeline of the tenant.
  defp nesting_entry(pipeline) do
    %{
      id: pipeline.id,
      name: pipeline.name,
      host_pattern: pipeline.host_pattern,
      priority: pipeline.priority,
      enabled: pipeline.enabled,
      conditions: pipeline.conditions || [],
      parameters: pipeline.parameters || [],
      # The context it declares (`Nesting.context_names/1`) and the names
      # it reads (`ContextRefs.reads/1`), for the nesting rows.
      context: pipeline.context || [],
      context_reads: ContextRefs.reads(pipeline),
      implementation: Enum.take(pipeline.implementation || [], 1),
      outer_fills: Nesting.outer_fills(pipeline)
    }
  end

  # The pipeline ids a stored pipeline's Call steps name.
  defp stored_calls(pipeline) do
    Flow.keys()
    |> Enum.flat_map(&Flow.get(pipeline, &1))
    |> Node.steps_in()
    |> Enum.flat_map(fn step ->
      case step do
        %{"plugin" => "call", "settings" => %{"pipeline_id" => id}} when is_binary(id) -> [id]
        _ -> []
      end
    end)
  end

  # The pipeline's last match, read once when the editor connects (a saved
  # pipeline only) and kept until Refresh re-reads it.
  defp assign_last_match(socket) do
    pipeline_id = socket.assigns.pipeline.id

    cond do
      Map.has_key?(socket.assigns, :last_match) -> socket
      is_nil(pipeline_id) or not connected?(socket) -> assign(socket, :last_match, nil)
      true -> assign(socket, :last_match, fetch_last_match(socket))
    end
  end

  @doc "The pipeline's last match (`LastMatch.fetch/3`), read for the viewer."
  def fetch_last_match(socket) do
    %{pipeline: pipeline, current_user: user, tenant_id: tenant_id} = socket.assigns
    LastMatch.fetch(pipeline.id, user, tenant_id)
  end

  # The exchange the editor was opened from (`opened_from_exchange_id`,
  # the page's `exchange=`), checked once the editor connects as Update
  # checks a pasted id, and again only when another one is given:
  # `:opened_exchange` is nil (none given), `:pending` (not connected yet),
  # `{:ok, id}`, or `:unavailable` (not an exchange the user can read in
  # the tenant: not offered, the Preview column says so).
  defp assign_opened_exchange(socket) do
    requested = socket.assigns.opened_from_exchange_id

    cond do
      Map.has_key?(socket.assigns, :opened_exchange) and
          Map.get(socket.assigns, :opened_exchange_for) == requested ->
        socket

      is_nil(requested) ->
        socket
        |> assign(:opened_exchange, nil)
        |> assign(:opened_exchange_for, nil)

      not connected?(socket) ->
        socket
        |> assign(:opened_exchange, :pending)
        |> assign(:opened_exchange_for, :pending)

      true ->
        socket
        |> assign(:opened_exchange, check_opened_exchange(socket, requested))
        |> assign(:opened_exchange_for, requested)
    end
  end

  defp check_opened_exchange(socket, requested) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    with {:ok, uuid} <- cast_exchange_id(requested),
         {:ok, _exchange} <- readable_exchange(uuid, user, tenant_id) do
      {:ok, uuid}
    else
      {:error, message} ->
        Logger.warning(
          "PipelinesLive.Editor does not offer the exchange #{pipeline_label(socket)} " <>
            "was opened from: #{message}"
        )

        :unavailable
    end
  end

  @doc "The exchange the editor was opened from, once it was checked readable; nil otherwise."
  def opened_exchange_id(%{opened_exchange: {:ok, id}}), do: id
  def opened_exchange_id(_assigns), do: nil

  # What the preview selector offers, in order: the exchange the editor was
  # opened from (unless it is the linked one), the linked exchange, then
  # the last match when it ran on a recorded exchange. Each with its time,
  # the opened and the linked exchange's from its UUIDv7 id. A saved
  # pipeline with no link still lists the linked exchange, `disabled: true`
  # (shown greyed as "Linked exchange · none", never chosen).
  defp preview_options(assigns) do
    opened =
      case opened_exchange_id(assigns) do
        nil -> []
        id when id == assigns.linked_exchange_id -> []
        id -> [%{kind: :opened, exchange_id: id, at: exchange_time(id)}]
      end

    linked =
      case {assigns.linked_exchange_id, assigns.pipeline.id} do
        {nil, nil} -> []
        {nil, _saved} -> [%{kind: :source, exchange_id: nil, at: nil, disabled: true}]
        {id, _} -> [%{kind: :source, exchange_id: id, at: exchange_time(id)}]
      end

    last =
      case assigns.last_match do
        {:ok, %{exchange_id: id, at: at}} when is_binary(id) ->
          [%{kind: :last, exchange_id: id, at: at}]

        _ ->
          []
      end

    opened ++ linked ++ last
  end

  defp exchange_time(exchange_id) do
    case UUIDv7.to_datetime(exchange_id) do
      {:ok, at} ->
        at

      {:error, reason} ->
        Logger.warning(
          "Pipeline preview: no time in exchange id #{exchange_id}: #{inspect(reason)}"
        )

        nil
    end
  end

  # The option the preview runs against: the one `preview_choice` names when it is
  # offered, else the first offered (the opened exchange, then the linked
  # exchange, then the last match), else none.
  defp chosen_option(options, requested) do
    kind =
      case requested do
        "opened" -> :opened
        "source" -> :source
        "last" -> :last
        _ -> nil
      end

    offered = Enum.reject(options, &Map.get(&1, :disabled, false))
    Enum.find(offered, &(&1.kind == kind)) || List.first(offered)
  end

  @doc """
  Settles which exchange the preview runs against. The exchange is read
  once per editor session (`:preview_exchange`, nil until the first run
  reads it) and kept; it is read again only for another exchange or on
  Refresh.
  """
  def assign_preview_target(socket) do
    options = preview_options(socket.assigns)
    chosen = chosen_option(options, socket.assigns.preview_choice)
    exchange_id = chosen && chosen.exchange_id

    socket =
      socket
      |> assign(:preview_options, options)
      |> assign(:preview_kind, chosen && chosen.kind)

    if Map.has_key?(socket.assigns, :preview_exchange_id) and
         socket.assigns.preview_exchange_id == exchange_id do
      socket
    else
      reset_preview_exchange(socket, exchange_id)
    end
  end

  defp reset_preview_exchange(socket, exchange_id) do
    socket
    |> assign(:preview_exchange_id, exchange_id)
    |> assign(:recorded_calls, read_recorded_calls(socket.assigns, exchange_id))
    |> assign(:preview_exchange, nil)
    |> assign(:preview_copy_at, nil)
    |> assign(:preview, nil)
    |> assign(:preview_inputs, PreviewInputs.none())
    |> assign(:preview_input_edits, @no_input_edits)
    |> assign(:preview_parameters, [])
    |> assign(:preview_parameters_for, nil)
    |> assign(:preview_parameter_edits, %{})
    |> assign(:preview_context, nil)
    |> assign(:json_paths, @no_json_paths)
    |> assign(:name_hints, NameHints.none())
  end

  # The JSON paths of the exchange's two bodies, offered as completions by
  # the step editors. Only a body stored inline as text is read; the paths
  # are key names and array positions, never values.
  defp json_paths({:ok, exchange}) do
    %{
      request: JsonPaths.paths(Map.get(exchange, :request_text_body)),
      response: JsonPaths.paths(Map.get(exchange, :response_text_body))
    }
  end

  defp json_paths(_state), do: @no_json_paths

  @doc """
  The step editors' JSON paths: the preview exchange's, the response's
  taken from a call from the preview when the pipeline keeps one, since
  the response side runs on that body (a recording cut short has none).
  While sampling, the response's paths come from the sample, as the
  steps see it in the preview.
  The response's paths are kept with the key they were computed under
  (`response_paths_key/1`): reading a kept body's file and decoding a
  large body twice is work worth doing once per call, not per change.
  """
  def assign_json_paths(socket) do
    exchange_state = Map.get(socket.assigns, :preview_exchange)
    key = response_paths_key(socket)

    {response_paths, cache} =
      case Map.get(socket.assigns, :response_paths_cache) do
        {^key, paths} -> {paths, {key, paths}}
        _other -> response_paths(socket, exchange_state, key)
      end

    paths =
      case response_paths do
        nil -> json_paths(exchange_state)
        paths -> Map.put(json_paths(exchange_state), :response, paths)
      end

    socket
    |> assign(:response_paths_cache, cache)
    |> assign(:json_paths, paths)
  end

  # What the response's paths depend on: the exchange, the kept call (its
  # `ran_at` changes with every call) and the sampling in force.
  defp response_paths_key(socket) do
    kept = Map.get(socket.assigns[:step_outputs] || %{}, PreviewUpstream.key())

    {Map.get(socket.assigns, :preview_exchange_id), kept && Map.get(kept, "ran_at"),
     sample_opts(socket)}
  end

  defp response_paths(socket, exchange_state, key) do
    response =
      case called_body(socket) do
        {:ok, body} -> body
        _none -> recorded_response_text(exchange_state)
      end

    paths =
      case response && sampled_for_steps(socket, response) do
        body when is_binary(body) -> JsonPaths.paths(body)
        _none -> nil
      end

    {paths, {key, paths}}
  end

  # The larger of the recorded size and the text the exchange holds: a
  # row written without a size (an import, a copy) has only the text.
  defp recorded_response_size(exchange) do
    text =
      case Map.get(exchange, :response_text_body) do
        text when is_binary(text) -> byte_size(text)
        _none -> 0
      end

    case Map.get(exchange, :response_body_size) do
      n when is_integer(n) -> max(n, text)
      _none -> text
    end
  end

  defp recorded_response_text({:ok, exchange}), do: Map.get(exchange, :response_text_body)
  defp recorded_response_text(_state), do: nil

  # The body as the step editors take it: its sample while sampling is on
  # and it is large enough, the body otherwise.
  defp sampled_for_steps(socket, body) when is_binary(body) do
    case Map.get(socket.assigns, :preview_sampling) && sample_opts(socket) do
      %{} = opts ->
        case BodySample.sample(body, opts) do
          {:sampled, sample, _cut} -> sample
          :as_is -> body
        end

      _off ->
        body
    end
  end

  defp called_body(socket) do
    %{pipeline: pipeline, tenant_id: tenant_id} = socket.assigns

    with %{} = entry <- Map.get(socket.assigns[:step_outputs] || %{}, PreviewUpstream.key()),
         %{body: body} <-
           PreviewUpstream.saved_response(
             entry,
             PreviewUpstream.body_file(tenant_id, pipeline.id)
           ) do
      body
    end
  end

  @doc """
  The Script starter for the step `key`: the shape of its side's body as
  the enabled steps the walk visits before it leave it, run on the
  preview exchange with the preview's own body phase
  (`Pipelines.Preview.step_input/4`), or `return req.body` / `return
  res.body` when that body is not JSON. Key names only, never values: the
  body itself goes nowhere else. `{:ok, %{source, mode}}`
  (`Starter.starter/2`) or `{:none, why}`.
  """
  def step_input_starter(socket, sections, key, mode \\ :full_body) do
    side = side_atom(EditorTree.side_of(sections, key))

    case step_input_pipeline(socket, sections, key) do
      {:ok, pipeline, exchange} ->
        with {:ok, body, _content_type} <-
               Pipelines.Preview.step_input(pipeline, exchange, side, sample: sample_opts(socket)),
             {:ok, starter} <- Starter.starter(body, side, mode) do
          {:ok, starter}
        else
          {:error, reason} -> {:none, reason}
          :error -> {:none, "the #{side} body is empty"}
        end

      {:none, why} ->
        {:none, why}
    end
  end

  @doc """
  The pipeline a step's input is run on: the editor's, cut to the
  enabled steps the walk visits before the step `key`, with the preview
  exchange. `{:none, why}` without an exchange.
  """
  def step_input_pipeline(socket, sections, key) do
    case socket.assigns.preview_exchange do
      {:ok, exchange} ->
        section = EditorTree.section_of(sections, key)
        before = EditorTree.steps_before(sections, section, key)

        {:ok, preview_pipeline(socket, truncated_sections(sections, section, before)), exchange}

      _no_exchange ->
        {:none, "no exchange to preview against"}
    end
  end

  # The sections a step of `section` sees run before it: the sections
  # above its own whole, its own cut to `before`, the ones below empty. A
  # Before step keeps the pivot, so the steps before it run on the request
  # as they do in the whole pipeline; an Implementation or After step has
  # what makes the response above it.
  defp truncated_sections(sections, section, before) do
    empty = Map.new(sections, fn {name, _list} -> {name, []} end)

    case section do
      "before" ->
        implementation =
          if EditorTree.pivot_index(sections),
            do: Map.get(sections, "implementation", []),
            else: []

        Map.merge(empty, %{"before" => before, "implementation" => implementation})

      "implementation" ->
        Map.merge(empty, %{
          "before" => Map.get(sections, "before", []),
          "implementation" => before
        })

      "after" ->
        Map.merge(empty, %{
          "before" => Map.get(sections, "before", []),
          "implementation" => Map.get(sections, "implementation", []),
          "after" => before
        })

      other ->
        Map.put(empty, other, before)
    end
  end

  # The direction a step on `side` (`EditorTree.side_of/2`) is prepared
  # with (`Runner.side_direction/2`): On error's take the phase of the
  # error, and their editors show the request's.
  defp side("response"), do: Runner.side_direction(:response, false)
  defp side("answer"), do: Runner.side_direction(:request, true)
  defp side(_request_or_on_error), do: Runner.side_direction(:request, false)

  @doc """
  The message a step on `side` works on: an `answer` step runs on the
  request (the Implementation makes the response before any upstream).
  """
  def side_atom("response"), do: :response
  def side_atom(_request_answer_or_on_error), do: :request

  @doc """
  The side `Plugins.allowed_in?/2` takes for a step on `side`.
  """
  def plugin_side("answer"), do: "request"
  def plugin_side(side), do: side

  # Whether a plugin's settings take a `direction` the section gives
  # (`directional: true`).
  defp directional?(plugin_id) do
    case Plugins.fetch(plugin_id) do
      {:ok, plugin} -> Map.get(plugin.__plugin__(), :directional, false) == true
      :error -> false
    end
  end

  @doc """
  The settings a step editor gets: a directional plugin's with its
  section's side in `direction`.
  """
  def editor_settings(plugin_id, settings, section) do
    settings = settings || %{}

    if directional?(plugin_id),
      do: Map.put(settings, "direction", side(section)),
      else: settings
  end

  # What the editor keeps and saves: the section is the phase, so a
  # directional plugin's settings carry no `direction`.
  defp strip_direction(plugin_id, settings) do
    if directional?(plugin_id), do: Map.delete(settings, "direction"), else: settings
  end

  # A stored step is loaded leniently for traffic (`ReactiveProxy.Plugin`'s
  # `load/1`): the entries its plugin cannot use are skipped. Kept with the
  # settings they were worked out for, so the note goes once the step is
  # edited.
  defp stored_skipped(plugin_id, settings, section) do
    with {:ok, plugin} <- Plugins.fetch(plugin_id),
         {:ok, _opts, skipped} <- plugin.load(editor_settings(plugin_id, settings, section)) do
      skipped
    else
      _unavailable_or_unusable -> []
    end
  rescue
    error ->
      Logger.warning(
        "PipelinesLive.Editor: the #{plugin_id} plugin could not load a stored step: " <>
          Exception.message(error)
      )

      []
  end

  # Where the pipeline's requests come in, for the mode control
  # (`SiteUpstream.site/3`): read when the editor opens and when the host
  # pattern changes.
  defp read_site(tenant_id, pipeline) do
    SiteUpstream.site(tenant_id, Map.get(pipeline, :host_pattern))
  end

  @doc """
  The tree as save writes it, without the ids save gives.
  """
  def stored_sections(sections), do: EditorTree.to_stored(sections, &strip_direction/2)

  @doc """
  Each node's step id (typed, or the one save gives it) and path.
  """
  def node_info(sections, previous),
    do: EditorTree.info(sections, stored_sections(sections), previous)

  # `streaming_cues/1` keyed by the step's effective id rather than its
  # node key, for the preview's step rows, which know a step by its id.
  defp step_streaming(sections, previous) do
    info = node_info(sections, previous)

    sections
    |> streaming_cues()
    |> Enum.reduce(%{}, fn {key, streams}, acc ->
      case Map.get(info, key) do
        %{id: id} when is_binary(id) -> Map.put_new(acc, id, streams)
        _without -> acc
      end
    end)
  end

  # Every event goes through here: the handler changes the editor's state
  # the way it always has, then the change goes to the editing session
  # (`sync_session/1`). Save syncs and commits itself.
  @impl true
  def handle_event(event, params, socket) do
    {:noreply, socket} = editor_event(event, params, socket)

    if event in @unsynced_events,
      do: {:noreply, socket},
      else: {:noreply, sync_session(socket)}
  end

  # A read-only editor (the member may not write pipelines) renders its fields
  # disabled and has no Save, so none of the editing events can come from the
  # page itself. One pushed by hand changes nothing, not even the form state.
  defp editor_event(event, _params, %{assigns: %{read_only: true}} = socket)
       when event not in @read_only_events do
    if socket.assigns.read_only_access do
      {:noreply, refuse_write(socket, event, read_only_access(socket))}
    else
      # Watching: someone else edits and the licence allows one editor.
      names = Enum.join(socket.assigns.editing_watching || [], ", ")
      Logger.warning("PipelinesLive.Editor refused #{event}: watching while #{names} edits")

      {:noreply,
       NotificationHelpers.notify_info(
         socket,
         "You are watching: #{names} is editing this pipeline."
       )}
    end
  end

  # Every other event, by its family (`Editor.Events`).
  defp editor_event(event, params, socket), do: Events.handle(event, params, socket)

  @doc "A typed exchange id as a UUID (`{:ok, uuid}`), else `{:error, message}`, logged."
  def cast_exchange_id(exchange_id) do
    case Ecto.UUID.cast(exchange_id) do
      {:ok, uuid} ->
        {:ok, uuid}

      :error ->
        Logger.warning("PipelinesLive.Editor: #{inspect(exchange_id)} is not an exchange id")
        {:error, "#{exchange_id} is not an exchange id"}
    end
  end

  @doc "The exchange `uuid` when `user` may read it in `tenant_id`, else `{:error, message}`, logged."
  def readable_exchange(uuid, user, tenant_id) do
    case Ash.get(HttpExchange, uuid, actor: user, tenant: tenant_id) do
      {:ok, exchange} ->
        {:ok, exchange}

      {:error, error} ->
        Logger.warning(
          "PipelinesLive.Editor: exchange #{uuid} not found or not readable in tenant " <>
            "#{tenant_id}: #{inspect(error)}"
        )

        {:error, "No exchange with id #{uuid} is recorded for this tenant"}
    end
  end

  @doc "The pipeline as a log line names it: its id, or \"(new)\"."
  def pipeline_label(socket), do: "pipeline #{socket.assigns.pipeline.id || "(new)"}"

  @doc """
  Re-runs the preview against the editor's current state, saved or not:
  on open and after every change to the fields, the conditions or the
  steps. The exchange is read on the first run only (`:preview_exchange`)
  and kept until another is chosen or Refresh; the result is masked on
  every run. Without an exchange to run against there is no preview.
  """
  def refresh_preview(socket, full? \\ false),
    do: socket |> run_preview(full?) |> tell_draft()

  defp run_preview(socket, full?) do
    case socket.assigns.preview_exchange_id do
      nil ->
        socket

      exchange_id ->
        %{current_user: user, tenant_id: tenant_id} = socket.assigns

        socket =
          case socket.assigns.preview_exchange do
            nil ->
              {exchange, copy_at} = load_preview_exchange(socket, exchange_id)

              socket
              |> assign(:preview_exchange, exchange)
              |> assign(:preview_copy_at, copy_at)
              |> assign(:preview_inputs, load_preview_inputs(socket, exchange_id, copy_at))
              |> assign(
                :preview_recorded_outputs,
                load_recorded_outputs(socket, exchange_id, copy_at)
              )
              |> assign_json_paths()
              |> assign(:name_hints, NameHints.of_exchange(exchange, user, tenant_id))

            _loaded ->
              socket
          end

        socket = sync_preview_parameters(socket, exchange_id)
        exchange = socket.assigns.preview_exchange
        socket = assign(socket, :preview_large, large_response?(socket))

        cond do
          # A run is in flight: this change only marks it stale, whatever
          # the size, and the re-run that follows is the one that lands.
          socket.assigns.preview_running ->
            assign(socket, preview_stale: true, preview_stale_full: full?)

          background_preview?(socket, exchange) ->
            start_background_preview(socket, exchange, full?)

          true ->
            # A change previews on a sample again after a full run.
            socket = assign(socket, :preview_full, full?)
            opts = preview_opts(socket)
            preview = PreviewPanel.run(preview_pipeline(socket), exchange, user, tenant_id, opts)
            assign(socket, :preview, preview)
        end
    end
  end

  # The inputs of the pipeline on the previewed exchange, read with it:
  # none for a pipeline not stored yet (no execution names it) or the copy
  # of a deleted exchange (its executions went with it).
  defp load_preview_inputs(_socket, _exchange_id, %DateTime{}), do: PreviewInputs.none()

  defp load_preview_inputs(socket, exchange_id, _copy_at) do
    %{pipeline: pipeline, form: form, current_user: user, tenant_id: tenant_id} = socket.assigns
    priority = Ecto.Changeset.get_field(form.source, :priority)
    PreviewSetup.load_inputs(exchange_id, pipeline.id, priority, user, tenant_id)
  end

  # The calls the steps that reach outside made on the exchange, theirs and
  # those of the pipelines they call (`ApiActions.recorded_outputs/4`): read
  # once with the exchange, they stand in for the steps with no saved
  # output. None for the copy of a deleted exchange: its executions went
  # with it.
  defp load_recorded_outputs(_socket, _exchange_id, %DateTime{}), do: %{}

  defp load_recorded_outputs(socket, exchange_id, _copy_at) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns
    PreviewSetup.load_recorded_outputs(preview_pipeline(socket), exchange_id, user, tenant_id)
  end

  # The fields of the preview of a pipeline another calls (spec 059
  # FR-009), read again when what they come from changed: the declaration
  # as the editor holds it, or, for a pipeline declaring nothing, the
  # inputs its steps read. The copy of a deleted exchange has no
  # executions: the declaration's defaults alone.
  defp sync_preview_parameters(socket, exchange_id) do
    pipeline = PreviewFields.call_preview_pipeline(socket.assigns)

    source =
      case pipeline.parameters do
        [] -> {:reads, pipeline |> Map.take(Flow.keys()) |> CallInputs.refs()}
        parameters -> {:declared, parameters}
      end

    if source == socket.assigns.preview_parameters_for do
      socket
    else
      %{current_user: user, tenant_id: tenant_id} = socket.assigns
      exchange_id = if socket.assigns.preview_copy_at, do: nil, else: exchange_id

      socket
      |> assign(
        :preview_parameters,
        PreviewInputs.load_parameters(exchange_id, pipeline, user, tenant_id)
      )
      |> assign(:preview_parameters_for, source)
    end
  end

  # The options a preview run takes (`PreviewSetup.opts/4`, the flow
  # view's too): the sample, the inputs as typed over, and the pipelines
  # outside this one with their recorded variables.
  defp preview_opts(socket) do
    socket.assigns.preview_inputs
    |> PreviewSetup.opts(
      preview_input_values(socket),
      Map.get(socket.assigns, :preview_recorded_outputs, %{}),
      sample_opts(socket)
    )
    |> Keyword.put(
      :called_drafts,
      Map.new(called_drafts(socket.assigns), fn {id, d} -> {id, d.pipeline} end)
    )
  end

  # The drafts the Workbench gave this preview (`called_drafts`, pipeline
  # id => `%{name, pipeline, role}`): of the pipelines it calls (`:call`)
  # and of those it runs inside (`:wrapper`); none on the Pipelines page.
  defp called_drafts(assigns), do: Map.get(assigns, :called_drafts) || %{}

  # Their names by role, for the preview's note.
  defp draft_names(assigns, role) do
    for(%{role: ^role, name: name} <- Map.values(called_drafts(assigns)), do: name)
    |> Enum.sort()
  end

  # What the preview runs with (`Preview`'s `:inputs`): the recorded values
  # with the ones typed over them that read back (`PreviewInputs.parse/2`),
  # and a caller's values for a pipeline previewed as a call.
  defp preview_input_values(socket) do
    values = recorded_input_values(socket)

    values =
      case PreviewFields.preview_context_values(socket.assigns) do
        context when map_size(context) == 0 -> values
        context -> Map.put(values, :context, context)
      end

    case PreviewFields.preview_call(socket.assigns) do
      nil -> values
      call -> Map.put(values, :call, call)
    end
  end

  defp recorded_input_values(socket) do
    %{preview_inputs: inputs, preview_input_edits: edits} = socket.assigns

    parsed =
      Map.new(edits, fn {group, typed} ->
        recorded = Map.new(Map.fetch!(inputs, group), &{&1.name, &1.value})

        values =
          for {name, text} <- typed,
              Map.has_key?(recorded, name),
              {:ok, value} <- [PreviewInputs.parse(text, Map.fetch!(recorded, name))],
              into: %{},
              do: {name, value}

        {group, values}
      end)

    PreviewInputs.values(inputs, parsed)
  end

  # What the preview samples (`Preview`'s `:sample`): the editor session's
  # sampling settings, none while they are off or for a full run.
  defp sample_opts(%{assigns: %{preview_full: true}}), do: nil
  defp sample_opts(%{assigns: %{preview_sampling: %{enabled: false}}}), do: nil

  defp sample_opts(%{assigns: %{preview_sampling: sampling}}),
    do: %{max_items: sampling.max_items, max_bytes: sampling.max_kb * 1024}

  defp sample_opts(_socket), do: nil

  defp default_sampling,
    do: %{
      enabled: true,
      max_items: BodySample.default_max_items(),
      max_kb: div(BodySample.default_max_bytes(), 1024)
    }

  # Whether the response the preview runs on is over the sampling size
  # (`BodySample.threshold_bytes/0`). The sampling control is shown only then.
  defp large_response?(socket),
    do: response_size(socket) > BodySample.threshold_bytes()

  # The size of the response the preview runs on: a call kept from the
  # preview when there is one, else the recorded one (`recorded_response_size/1`),
  # none for a recording that kept only part of the body: the preview runs
  # no body step on that (`Proxy.RecordedBody`'s `:truncated`), so there is
  # nothing to sample until Call upstream now gets the whole answer.
  defp response_size(socket) do
    case kept_response_size(socket) do
      n when is_integer(n) ->
        n

      _none ->
        case socket.assigns[:preview_exchange] do
          {:ok, %{response_is_truncated: true}} -> 0
          {:ok, exchange} -> recorded_response_size(exchange)
          _state -> 0
        end
    end
  end

  # The size of a called response's kept body, nil without one.
  defp kept_response_size(socket) do
    get_in(socket.assigns, [
      Access.key(:step_outputs, %{}),
      PreviewUpstream.key(),
      "record",
      "response",
      "body",
      "size"
    ])
  end

  # A preview against a body over `@background_preview_bytes` (the
  # exchange's request or response, or a call kept from the preview) runs
  # in the background (`start_async(:preview, …)`), so typing and the other
  # events never wait for it; `preview_running` shows the panel's
  # indicator. A change while one runs only marks the result stale
  # (`preview_stale`), and one more run with the editor as it then is
  # follows when it ends. A smaller one runs in the event, as before.
  defp background_preview?(socket, {:ok, exchange}) do
    [Map.get(exchange, :request_body_size), response_size(socket)]
    |> Enum.any?(&(is_integer(&1) and &1 > @background_preview_bytes))
  end

  defp background_preview?(_socket, _exchange), do: false

  # Each run carries the generation it started under; a result from an
  # older generation (a run that was in flight when the exchange or the
  # outputs changed) is dropped in `handle_async`.
  defp start_background_preview(socket, exchange, full?) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns
    socket = assign(socket, :preview_full, full?)
    opts = preview_opts(socket)
    pipeline = preview_pipeline(socket)
    generation = socket.assigns.preview_generation + 1

    socket
    |> assign(preview_running: true, preview_stale: false, preview_generation: generation)
    |> start_async(:preview, fn ->
      {generation, PreviewPanel.run(pipeline, exchange, user, tenant_id, opts)}
    end)
  end

  defp background_preview_done(socket) do
    socket = assign(socket, :preview_running, false)

    if socket.assigns.preview_stale,
      do: refresh_preview(socket, socket.assigns.preview_stale_full),
      else: socket
  end

  @impl true
  def handle_async(:preview, {:ok, {generation, preview}}, socket) do
    if generation == socket.assigns.preview_generation do
      {:noreply,
       socket |> assign(preview: preview, preview_failed: false) |> background_preview_done()}
    else
      Logger.info("PipelinesLive.Editor dropped a preview result from an earlier run")
      {:noreply, background_preview_done(socket)}
    end
  end

  def handle_async(:preview, {:exit, reason}, socket) do
    Logger.error(
      "PipelinesLive.Editor: the background preview of #{pipeline_label(socket)} exited: " <>
        inspect(reason)
    )

    # The last result stays, marked as from before the change.
    {:noreply, socket |> assign(:preview_failed, true) |> background_preview_done()}
  end

  def handle_async(:run_step, {:ok, {:ok, shown}}, socket) do
    step_id = socket.assigns.running

    # A failed upstream call saves nothing and answers the run that tried,
    # whose node carries the sender's error; the refreshed preview would
    # not, so it is kept for the node's error line.
    run_error =
      case shown do
        %{run: nil, upstream: %{play_error: message}} when is_binary(message) ->
          Logger.error(
            "PipelinesLive.Editor: running step #{step_id} of #{pipeline_label(socket)} " <>
              "failed: #{message}"
          )

          %{step_id: step_id, message: message}

        _ran ->
          nil
      end

    {:noreply,
     socket
     |> assign(:running, nil)
     |> assign(:run_error, run_error)
     |> reload_step_outputs()}
  end

  def handle_async(:call_upstream, {:ok, {:ok, %{entry: entry, play_error: play_error}}}, socket) do
    key = PreviewUpstream.key()

    run_error =
      if is_binary(play_error) do
        Logger.error(
          "PipelinesLive.Editor: calling the upstream of #{pipeline_label(socket)} " <>
            "failed: #{play_error}"
        )

        %{step_id: key, message: play_error}
      end

    unsaved =
      if entry,
        do: Map.put(socket.assigns.unsaved_outputs, key, entry),
        else: socket.assigns.unsaved_outputs

    {:noreply,
     socket
     |> assign(:running, nil)
     |> assign(:run_error, run_error)
     |> assign(:unsaved_outputs, unsaved)
     |> reload_step_outputs()}
  end

  def handle_async(:call_upstream, {:ok, {:error, error}}, socket) do
    {:noreply,
     socket
     |> assign(:running, nil)
     |> run_step_failed(PreviewUpstream.key(), "call the upstream of", error)}
  end

  def handle_async(:call_upstream, {:exit, reason}, socket) do
    Logger.error(
      "PipelinesLive.Editor: calling the upstream of #{pipeline_label(socket)} exited: " <>
        inspect(reason)
    )

    {:noreply,
     socket
     |> assign(:running, nil)
     |> assign(:run_error, %{
       step_id: PreviewUpstream.key(),
       message: "Calling the upstream failed."
     })}
  end

  def handle_async(:run_step, {:ok, {:error, error}}, socket) do
    step_id = socket.assigns.running

    {:noreply,
     socket
     |> assign(:running, nil)
     |> run_step_failed(step_id, "run", error)}
  end

  def handle_async(:run_step, {:exit, reason}, socket) do
    step_id = socket.assigns.running

    Logger.error(
      "PipelinesLive.Editor: running step #{step_id} of #{pipeline_label(socket)} exited: " <>
        inspect(reason)
    )

    {:noreply,
     socket
     |> assign(:running, nil)
     |> assign(:run_error, %{step_id: step_id, message: "Running the step failed."})}
  end

  @doc "A step's Run, Forget or Use the recorded call that failed: logged, and its message (`run_error`) on the step's card."
  def run_step_failed(socket, step_id, what, error) do
    Logger.error(
      "PipelinesLive.Editor: failed to #{what} step #{step_id} of #{pipeline_label(socket)}: " <>
        inspect(error)
    )

    assign(socket, :run_error, %{step_id: step_id, message: run_error_message(error)})
  end

  defp run_error_message(%Ash.Error.Forbidden{}),
    do: "Only someone who may edit this pipeline can run its steps or change their outputs."

  defp run_error_message(error), do: format_error(error)

  @doc "The steps' saved outputs read again, with the JSON paths and the preview that follow from them."
  def reload_step_outputs(socket) do
    socket
    |> assign(:step_outputs, read_step_outputs(socket.assigns.pipeline, %{}, socket))
    |> assign_json_paths()
    |> refresh_preview()
  end

  @doc """
  The outputs the pipeline saved of its steps' runs
  (`Pipelines.SavedStepOutputs`), a private attribute the page's read does not
  select. A new pipeline has none.
  """
  def read_step_outputs(%{id: id}, assigns, socket) when is_binary(id) do
    user = Map.get(assigns, :current_user) || socket.assigns[:current_user]
    tenant_id = Map.get(assigns, :tenant_id) || socket.assigns[:tenant_id]

    Pipelines.Pipeline
    |> Ash.Query.filter(id == ^id)
    |> Ash.Query.select([:step_outputs])
    |> Ash.read_one(actor: user, tenant: tenant_id)
    |> case do
      {:ok, %{step_outputs: %{} = outputs}} ->
        outputs

      {:ok, _none} ->
        %{}

      {:error, error} ->
        Logger.error(
          "PipelinesLive.Editor: failed to read the step outputs of pipeline #{id}: " <>
            inspect(error)
        )

        %{}
    end
  end

  # A new pipeline has only what the editor holds of an upstream call.
  def read_step_outputs(_pipeline, _assigns, socket),
    do: Map.get(socket.assigns, :unsaved_outputs) || %{}

  # The calls the pipeline's steps made when the preview's exchange went
  # through it on live traffic, for "Use the recorded call".
  defp read_recorded_calls(%{pipeline: %{id: id}} = assigns, exchange_id)
       when is_binary(id) and is_binary(exchange_id),
       do: ApiActions.recorded_calls(id, exchange_id, assigns.current_user, assigns.tenant_id)

  defp read_recorded_calls(_assigns, _exchange_id), do: %{}

  # The exchange the preview runs against, and the time of the copy when it
  # runs against the pipeline's copy of its linked exchange
  # (`linked_exchange_snapshot`): the linked exchange as saved, once it is
  # no longer stored. A link changed in the editor and not saved yet has no
  # copy.
  defp load_preview_exchange(socket, exchange_id) do
    %{current_user: user, tenant_id: tenant_id, given_pipeline: given} = socket.assigns

    case PreviewPanel.load_exchange(exchange_id, user, tenant_id) do
      :gone ->
        if socket.assigns.preview_kind == :source and not is_nil(Map.get(given, :id)) and
             Map.get(given, :source_exchange_id) == exchange_id do
          load_copy(given.id, exchange_id, user, tenant_id)
        else
          {:gone, nil}
        end

      state ->
        {state, nil}
    end
  end

  defp load_copy(pipeline_id, exchange_id, user, tenant_id) do
    Pipelines.Pipeline
    |> Ash.Query.filter(id == ^pipeline_id)
    |> Ash.Query.select([:linked_exchange_snapshot, :linked_exchange_snapshot_at])
    |> Ash.read_one(actor: user, tenant: tenant_id)
    |> case do
      {:ok,
       %{
         linked_exchange_snapshot: %{"exchange_id" => ^exchange_id} = copy,
         linked_exchange_snapshot_at: at
       }} ->
        Logger.info(
          "Pipeline preview: exchange #{exchange_id} is gone; pipeline #{pipeline_id} " <>
            "previews against its copy from #{inspect(at)}"
        )

        {{:ok, ExchangeSnapshot.as_exchange(copy, tenant_id)}, at}

      {:ok, _no_copy} ->
        {:gone, nil}

      {:error, error} ->
        Logger.error(
          "Pipeline preview: failed to read pipeline #{pipeline_id}'s copy of exchange " <>
            "#{exchange_id}: #{inspect(error)}"
        )

        {:gone, nil}
    end
  end

  @doc "The pipeline as the preview runs it: the form's fields and the conditions, with the sections (the editor's, or `sections`) as stored and with the ids save gives."
  def preview_pipeline(socket, sections \\ nil) do
    %{pipeline: pipeline, form: form, tenant_id: tenant_id} = socket.assigns
    params = prepare_params(%{"conditions" => pipeline.conditions}, tenant_id)

    stored =
      (sections || socket.assigns.sections)
      |> stored_sections()
      |> EditorTree.with_ids(previous_sections(socket.assigns))
      |> Map.new(fn {name, nodes} -> {name, drop_typed_timeouts(nodes)} end)

    %{
      id: pipeline.id,
      name: Ecto.Changeset.get_field(form.source, :name),
      tenant_id: tenant_id,
      host_pattern: Ecto.Changeset.get_field(form.source, :host_pattern),
      conditions: params["conditions"],
      before: Map.get(stored, "before", []),
      implementation: Map.get(stored, "implementation", []),
      after: Map.get(stored, "after", []),
      on_error: Map.get(stored, "on_error", []),
      deadline_ms: deadline(Ecto.Changeset.get_field(form.source, :deadline_ms)),
      body_max_bytes: body_limit(Ecto.Changeset.get_field(form.source, :body_max_bytes)),
      over_limit: over_limit(Ecto.Changeset.get_field(form.source, :over_limit)),
      step_outputs: Map.get(socket.assigns, :step_outputs) || %{},
      # A preview run as a call binds the caller's values by it.
      parameters: stored_parameters(Map.get(pipeline, :parameters)),
      # The context its steps write (spec 063).
      context: Map.get(pipeline, :context) || []
    }
  end

  defp drop_typed_timeouts(nodes) do
    Node.map_tree(nodes, "", fn
      %{"timeout_ms" => ms} = node, _path when not is_integer(ms) ->
        Map.delete(node, "timeout_ms")

      node, _path ->
        node
    end)
  end

  defp deadline(ms) when is_integer(ms) and ms >= 1 and ms <= 600_000, do: ms
  defp deadline(_ms), do: @default_deadline_ms

  # 0 is no limit; any other non-negative whole number is the limit.
  defp body_limit(bytes) when is_integer(bytes) and bytes >= 0, do: bytes

  defp body_limit(_bytes), do: nil

  defp over_limit(value) when value in @over_limit_values, do: value
  defp over_limit(_value), do: "refuse"

  # Why the editor is read-only, for the message: "not a tenant admin" and
  # "could not be determined" must not read the same.
  defp read_only_access(socket) do
    case PipelineWriteAccess.check(socket.assigns.current_user, socket.assigns.tenant_id) do
      :unknown -> :unknown
      _ -> :denied
    end
  end

  @doc """
  Logs the refusal and hands the message to the page, which owns the
  notification.
  """
  def refuse_write(socket, event, access) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns
    PipelineWriteAccess.log_refusal("PipelinesLive.Editor #{event}", user, tenant_id, access)
    message = PipelineWriteAccess.refusal_message(access, "change pipelines")
    notify_host(socket, {:pipeline_write_refused, message})
    assign(socket, :form_error, message)
  end

  @doc "Save outside an editing session: creates the pipeline (`nil`) or updates the given one from the form's params."
  def save_pipeline(socket, nil, pipeline_params) do
    params = prepare_params(pipeline_params, socket.assigns.tenant_id)
    sections = params["sections"] || %{}

    result =
      ReactiveProxy.Pipelines.Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: params["tenant_id"],
          name: params["name"],
          host_pattern: params["host_pattern"],
          description: params["description"],
          priority: params["priority"],
          enabled: params["enabled"],
          deadline_ms: params["deadline_ms"],
          body_max_bytes: params["body_max_bytes"],
          over_limit: params["over_limit"] || "refuse",
          failure_log_level: params["failure_log_level"] || "debug",
          conditions: params["conditions"] || [],
          before: Map.get(sections, "before", []),
          implementation: Map.get(sections, "implementation", []),
          after: Map.get(sections, "after", []),
          on_error: Map.get(sections, "on_error", []),
          labels: params["labels"] || %{},
          parameters: params["parameters"] || [],
          context: params["context"] || [],
          # The Linked Exchange box (a seed from an exchange starts
          # linked to it), never from the form.
          source_exchange_id: socket.assigns.linked_exchange_id
        },
        actor: socket.assigns.current_user
      )
      |> Ash.create()

    case result do
      {:ok, pipeline} ->
        keep_unsaved_outputs(socket, pipeline)
        # Clear the pipelines cache for this tenant so changes are reflected immediately
        Pipelines.clear_cache(params["tenant_id"])
        notify_host(socket, {:pipeline_saved, :created, record_warnings(pipeline)})
        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to create pipeline: #{inspect(error)}")
        {:noreply, assign_save_error(socket, error)}
    end
  end

  def save_pipeline(socket, _id, pipeline_params) do
    params = prepare_params(pipeline_params, socket.assigns.tenant_id)
    sections = params["sections"] || %{}

    update_attrs = %{
      name: params["name"],
      host_pattern: params["host_pattern"],
      description: params["description"],
      priority: params["priority"],
      enabled: params["enabled"],
      deadline_ms: params["deadline_ms"],
      # Always present: nil (the field cleared) unsets the limit.
      body_max_bytes: params["body_max_bytes"],
      over_limit: posted_or_stored(params, socket.assigns.given_pipeline, :over_limit, "refuse"),
      failure_log_level:
        posted_or_stored(params, socket.assigns.given_pipeline, :failure_log_level, "debug"),
      conditions: params["conditions"] || [],
      before: Map.get(sections, "before", []),
      implementation: Map.get(sections, "implementation", []),
      after: Map.get(sections, "after", []),
      on_error: Map.get(sections, "on_error", []),
      labels: params["labels"] || %{},
      parameters: params["parameters"] || [],
      context: params["context"] || [],
      # The Linked Exchange box; `ValidateSourceExchange` checks a new link.
      source_exchange_id: socket.assigns.linked_exchange_id
    }

    # The changeset starts from the pipeline as the page handed it in, not
    # from `@pipeline`: label and condition edits are made on `@pipeline`
    # in place, and Ash writes only what differs from the changeset's data,
    # so an edited `@pipeline` would make those edits look like no change.
    result =
      socket.assigns.given_pipeline
      |> Ash.Changeset.for_update(:update, update_attrs, actor: socket.assigns.current_user)
      |> Ash.update()

    case result do
      {:ok, updated_pipeline} ->
        # Clear the pipelines cache for this tenant so changes are reflected immediately
        Pipelines.clear_cache(params["tenant_id"])
        notify_host(socket, {:pipeline_saved, :updated, record_warnings(updated_pipeline)})
        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to update pipeline: #{inspect(error)}")
        {:noreply, assign_save_error(socket, error)}
    end
  end

  # A select the form always posts; a submit without it (an API-shaped
  # params map) keeps the stored value, else the default.
  defp posted_or_stored(params, stored, field, default),
    do: params[Atom.to_string(field)] || Map.get(stored, field) || default

  # An upstream call made before the pipeline existed goes onto it now. A
  # failure is logged and does not undo the create: the call can be made
  # again on the saved pipeline.
  defp keep_unsaved_outputs(socket, pipeline) do
    %{current_user: user, tenant_id: tenant_id, unsaved_outputs: outputs} = socket.assigns

    case Map.get(outputs, PreviewUpstream.key()) do
      nil ->
        :ok

      entry ->
        case ApiActions.keep_upstream_output(pipeline.id, entry, %{actor: user, tenant: tenant_id}) do
          {:ok, _pipeline} ->
            :ok

          {:error, error} ->
            Logger.error(
              "PipelinesLive.Editor: failed to keep the upstream call on new pipeline " <>
                "#{pipeline.id}: #{inspect(error)}"
            )

            :ok
        end
    end
  end

  # The sections that open folded: those with no steps, so an empty
  # On error does not take room from the ones that do something.
  # Implementation never folds by default: it says where the response
  # comes from, or warns that nothing does.
  defp empty_section_names(sections),
    do: MapSet.new(for {name, []} <- sections, name != "implementation", do: name)

  @doc "`section` unfolded (taken out of `collapsed_sections`), as adding a node to it does."
  def unfold_section(socket, section),
    do:
      assign(
        socket,
        :collapsed_sections,
        MapSet.delete(socket.assigns.collapsed_sections, section)
      )

  @doc """
  A Script starter goes into the step with the mode it is written for
  (a Stream starter names its array in its own `stream` line).
  """
  def with_starter_settings(settings, starter) do
    settings
    |> Map.put("source", starter.source)
    |> Map.put("mode", Atom.to_string(starter.mode))
  end

  # A refused save: a message that names a node ("<section> step <id or
  # path>: …", `Pipelines.FlowCheck`) goes to that node, everything
  # else to the message above the form.
  # The declared parameters as the panel edits them: the stored form
  # (`Declarations`), string keys, a default only where one is set.
  defp parameter_rows(parameters) when is_list(parameters) do
    for %{} = row <- parameters do
      row = Map.new(row, fn {key, value} -> {to_string(key), value} end)

      base = %{
        "name" => to_string(Map.get(row, "name") || ""),
        "required" => Map.get(row, "required") == true,
        "type" => Map.get(row, "type") || "text",
        "kind" => Map.get(row, "kind") || "input",
        "description" => to_string(Map.get(row, "description") || "")
      }

      if Map.has_key?(row, "default"),
        do: Map.put(base, "default", Map.get(row, "default")),
        else: base
    end
  end

  defp parameter_rows(_parameters), do: []

  @doc """
  The rows as they are saved: a required parameter has no default.
  """
  def stored_parameters(rows) when is_list(rows) do
    Enum.map(rows, fn
      %{"required" => true} = row -> Map.delete(row, "default")
      row -> row
    end)
  end

  def stored_parameters(_rows), do: []

  # The declared context as the panel edits it: the stored form
  # (`ContextDeclarations`), string keys, `type` and `description` set.
  defp context_rows(context) when is_list(context) do
    for %{} = row <- context do
      row = Map.new(row, fn {key, value} -> {to_string(key), value} end)

      %{
        "name" => to_string(Map.get(row, "name") || ""),
        "type" => Map.get(row, "type") || "text",
        "description" => to_string(Map.get(row, "description") || "")
      }
    end
  end

  defp context_rows(_context), do: []

  # The context names the steps write (`ContextRefs.write_sites/1`) the
  # rows do not declare, once each, in the steps' order.
  defp undeclared_context_writes(sections, rows) do
    declared = rows |> ContextDeclarations.names() |> Enum.reject(&(&1 in [nil, ""]))

    sections
    |> stored_sections()
    |> ContextRefs.write_sites()
    |> Enum.map(& &1.name)
    |> Enum.uniq()
    |> Enum.reject(&(&1 in declared))
  end

  @doc """
  The declared context names that can be one, once each, in order.
  """
  def context_names(rows) do
    rows
    |> ContextDeclarations.names()
    |> Enum.filter(&CallInputs.name?/1)
    |> Enum.uniq()
  end

  @doc """
  The inputs the steps read (`CallInputs.refs/1`) the declaration does
  not name, in the steps' order.
  """
  def undeclared_reads(sections, rows) do
    declared = rows |> Declarations.names() |> Enum.reject(&(&1 in [nil, ""]))
    sections |> stored_sections() |> CallInputs.refs() |> Enum.reject(&(&1 in declared))
  end

  @doc """
  Whether the Implementation, as edited, is a Continue: only then does
  the pipeline wrap the ones after it.
  """
  def continue?(sections), do: Flow.pivot_kind(stored_sections(sections)) == :continue

  @doc """
  The pipeline as edited, as `Pipelines.Nesting` reads it: the form's
  match fields, the condition editor's conditions and the sections.
  """
  def nesting_subject(pipeline, stored, form) do
    changeset = form.source

    %{
      id: pipeline.id,
      name: Ecto.Changeset.get_field(changeset, :name),
      host_pattern: Ecto.Changeset.get_field(changeset, :host_pattern),
      priority: Ecto.Changeset.get_field(changeset, :priority),
      enabled: Ecto.Changeset.get_field(changeset, :enabled),
      conditions: EditorTree.conditions_list(pipeline.conditions),
      parameters: stored_parameters(Map.get(pipeline, :parameters)),
      context: Map.get(pipeline, :context) || []
    }
    |> Map.merge(stored)
  end

  # A save without an editing session (`save_pipeline/3`): the warnings
  # `Pipelines.Changes.ValidateDeclarations` put on the stored record.
  defp record_warnings(record), do: Map.get(record.__metadata__ || %{}, :warnings, [])

  @doc "A refused or failed save on the socket: each refusal under the node or panel it names (`step_errors`, `parameter_errors`, `context_errors`), the rest as the form's error, the save's warnings cleared."
  def assign_save_error(socket, %Ash.Error.Invalid{errors: errors}) do
    info = node_info(socket.assigns.sections, previous_sections(socket.assigns))

    {step_errors, other} =
      Enum.reduce(errors, {%{}, []}, fn error, {by_node, rest} ->
        case node_error(error, info) do
          {key, message} -> {Map.update(by_node, key, [message], &(&1 ++ [message])), rest}
          nil -> {by_node, rest ++ [error]}
        end
      end)

    form_error =
      cond do
        other != [] -> format_error(%Ash.Error.Invalid{errors: other})
        step_errors != %{} -> "The pipeline was not saved: a step needs attention."
        true -> nil
      end

    parameter_errors =
      for %{field: :parameters, message: message} when is_binary(message) <- errors,
          do: message

    context_errors =
      for %{field: :context, message: message} when is_binary(message) <- errors,
          do: message

    socket
    |> assign(:step_errors, step_errors)
    |> assign(:form_error, form_error)
    |> assign(:parameter_errors, parameter_errors)
    |> assign(:context_errors, context_errors)
    |> clear_save_warnings()
  end

  def assign_save_error(socket, error) do
    socket
    |> clear_save_warnings()
    |> assign(:step_errors, %{})
    |> assign(:parameter_errors, [])
    |> assign(:context_errors, [])
    |> assign(:form_error, format_error(error))
  end

  @section_fields Flow.keys()

  defp node_error(%{field: field, message: message}, info)
       when field in @section_fields and is_binary(message) do
    with {_section, label, text} <- Pipelines.Validation.locate(message),
         {key, _info} <-
           Enum.find(info, fn {_key, %{id: id}} -> id == label end) ||
             Enum.find(info, fn {_key, %{path: path}} -> path == label end) do
      {key, text}
    else
      _ -> nil
    end
  end

  defp node_error(_error, _info), do: nil

  @doc "The schemaless changeset the editor's form is built from: the pipeline's match fields, cast and validated as Save validates them."
  def build_changeset(pipeline, params \\ %{}) do
    # Simple changeset for form validation
    types = %{
      name: :string,
      description: :string,
      host_pattern: :string,
      priority: :integer,
      deadline_ms: :integer,
      body_max_bytes: :integer,
      over_limit: :string,
      failure_log_level: :string,
      enabled: :boolean,
      conditions: :map
    }

    pipeline =
      pipeline
      |> Map.put(:deadline_ms, Map.get(pipeline, :deadline_ms) || @default_deadline_ms)
      |> Map.put(:body_max_bytes, Map.get(pipeline, :body_max_bytes))
      |> Map.put(:over_limit, Map.get(pipeline, :over_limit) || "refuse")
      |> Map.put(:failure_log_level, Map.get(pipeline, :failure_log_level) || "debug")

    {pipeline, types}
    |> Ecto.Changeset.cast(params, Map.keys(types))
    |> Ecto.Changeset.validate_required([:name, :host_pattern, :priority])
    |> Ecto.Changeset.validate_change(:host_pattern, fn :host_pattern, pattern ->
      case HostPattern.validate_match_host(pattern) do
        :ok -> []
        {:error, reason} -> [host_pattern: HostPattern.match_host_message(pattern, reason)]
      end
    end)
    |> Ecto.Changeset.validate_number(:priority, greater_than: 0, less_than_or_equal_to: 1000)
    |> Ecto.Changeset.validate_number(:deadline_ms,
      greater_than: 0,
      less_than_or_equal_to: 600_000
    )
    |> Ecto.Changeset.validate_number(:body_max_bytes, greater_than_or_equal_to: 0)
    |> Ecto.Changeset.validate_inclusion(:over_limit, @over_limit_values)
    |> Ecto.Changeset.validate_inclusion(:failure_log_level, @failure_log_level_values)
    |> validate_bypass_limit()
  end

  # Bypass sends the held body on untouched, so it is held in memory: a
  # limit above the in-memory hold must refuse.
  defp validate_bypass_limit(changeset) do
    limit = Ecto.Changeset.get_field(changeset, :body_max_bytes)

    if Ecto.Changeset.get_field(changeset, :over_limit) == "bypass" and is_integer(limit) and
         limit > in_memory_hold_max_bytes() do
      Ecto.Changeset.add_error(
        changeset,
        :over_limit,
        "must be refuse for a limit above 16 MiB"
      )
    else
      changeset
    end
  end

  # The largest body limit that may bypass: past it a body is spooled while
  # the steps run, and only refuse is accepted (the resource's rule, checked
  # here too so the select shows it before Save). A call, not a module
  # attribute, so an edit to `Settings.Defaults` does not recompile this file.
  defp in_memory_hold_max_bytes, do: Defaults.in_memory_hold_max_bytes()

  defp prepare_params(params, tenant_id) do
    # The checkbox sends "on" when checked, nothing when unchecked (but the form ensures it's always present)
    enabled_value = Map.get(params, "enabled") in ["on", "true", true]

    params
    |> Map.put("tenant_id", tenant_id)
    |> Map.put("enabled", enabled_value)
    |> Map.update("priority", 100, fn p ->
      case p do
        p when is_binary(p) -> String.to_integer(p)
        p when is_integer(p) -> p
        _ -> 100
      end
    end)
    |> Map.update("deadline_ms", @default_deadline_ms, &parse_deadline/1)
    |> Map.update("body_max_bytes", nil, &parse_body_limit/1)
    |> Map.update("conditions", %{}, &convert_map_to_list/1)
    |> Map.update("labels", %{}, &prepare_labels/1)
  end

  # The Deadline field as typed: a whole number, else as typed for the
  # resource to refuse by name; blank is the default.
  defp parse_deadline(value) when is_integer(value), do: value

  defp parse_deadline(value) when is_binary(value) do
    case String.trim(value) do
      "" ->
        @default_deadline_ms

      trimmed ->
        case Integer.parse(trimmed) do
          {ms, ""} -> ms
          _ -> value
        end
    end
  end

  defp parse_deadline(_value), do: @default_deadline_ms

  # The Body limit field as typed: a whole number, else as typed for the
  # resource to refuse by name; blank is no limit (nil, which unsets it).
  defp parse_body_limit(value) when is_integer(value), do: value

  defp parse_body_limit(value) when is_binary(value) do
    case String.trim(value) do
      "" ->
        nil

      trimmed ->
        case Integer.parse(trimmed) do
          {bytes, ""} -> bytes
          _ -> value
        end
    end
  end

  defp parse_body_limit(_value), do: nil

  defp prepare_labels(labels) when is_map(labels) do
    labels
    |> Enum.reject(fn {key, _value} -> is_nil(key) or key == "" end)
    |> Enum.map(fn {key, value} -> {to_string(key), to_string(value || "")} end)
    |> Map.new()
  end

  defp prepare_labels(_), do: %{}

  # The path label offered to a new pipeline (`PathLabel.suggest/2`), its
  # match conditions in the condition editor's row order.
  defp suggested_path_label(%{id: nil} = pipeline) do
    pipeline
    |> Map.get(:conditions)
    |> ordered_conditions()
    |> PathLabel.suggest(Map.get(pipeline, :labels))
  end

  defp suggested_path_label(_pipeline), do: nil

  defp ordered_conditions(conditions) when is_map(conditions) do
    conditions
    |> Enum.sort_by(fn {key, _condition} -> {ConditionEditor.key_number(key), key} end)
    |> Enum.map(&elem(&1, 1))
  end

  defp ordered_conditions(conditions), do: convert_map_to_list(conditions)

  defp convert_map_to_list(value) when is_map(value) do
    # Convert map to list of values for Ash
    Map.values(value)
  end

  defp convert_map_to_list(value) when is_list(value), do: value

  defp convert_map_to_list(value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, parsed} when is_map(parsed) -> Map.values(parsed)
      {:ok, parsed} when is_list(parsed) -> parsed
      _ -> []
    end
  end

  defp convert_map_to_list(_), do: []

  defp format_error(%Ash.Error.Invalid{errors: errors}) do
    Enum.map_join(errors, ", ", fn
      %{field: field, message: message} when not is_nil(field) ->
        "#{Phoenix.Naming.humanize(to_string(field))}: #{message}"

      %{message: message} ->
        message

      error ->
        inspect(error)
    end)
  end

  defp format_error(error) when is_binary(error), do: error
  defp format_error(error), do: inspect(error)

  @doc """
  Per enabled body step's node key, whether it streams for its settings
  (`true`) or holds its body (`{:holds, reason}`), judged per side (a
  side streams only when all its body steps do). A side without a
  streaming step gets no cues: holding is the norm, so it is only worth
  saying beside one that streams. Worked out once per render of the step
  list. A Script step gets its cue whatever its section does, since
  whether it streams is its mode, a choice the user makes; one that
  reads and writes no body runs on the head instead (`Script.requirements/1`),
  holding nothing, and its cue says that (`:head`).
  """
  def streaming_cues(sections) do
    Enum.reduce(side_groups(sections), %{}, fn {section, group}, acc ->
      cues =
        group
        |> EditorTree.walk()
        |> Enum.flat_map(fn {node, list, _index} ->
          side = node_side(sections, section, list)

          cond do
            node.kind != :step or not EditorTree.enabled?(node) ->
              []

            body_step?(node.plugin, node.settings, side) ->
              [{node.key, step_streams(node.plugin, node.settings, side)}]

            # A Script step always gets its cue: its mode says which it
            # does, or that it runs before the body.
            node.plugin == "script" ->
              [{node.key, :head}]

            true ->
              []
          end
        end)

      # A Script step always says which it does: its mode is the choice.
      cues =
        if Enum.any?(cues, fn {_key, streams} -> streams == true end),
          do: cues,
          else: Enum.filter(cues, fn {key, _streams} -> script_key?(sections, key) end)

      Map.merge(acc, Map.new(cues))
    end)
  end

  @doc """
  A node's side within its group: the request side's group holds Before
  (`request`) and the own Implementation steps (`answer`) together, as
  they share the request body.
  """
  def node_side(sections, "answer", list),
    do: EditorTree.side_of_list(sections, list) || "answer"

  def node_side(_sections, side, _list), do: side

  @doc """
  The steps by side, `{side, lists}` with `lists` as `EditorTree.walk/1`
  takes them: Before, Implementation (`answer`, or the pivot), After,
  then On error. A side's steps share its body, so the body cues are
  judged per side; the own Implementation steps run on the request body
  Before leaves.
  """
  def side_groups(sections) do
    before = Map.get(sections, "before", [])
    implementation = Map.get(sections, "implementation", [])

    request_groups =
      if EditorTree.pivot_index(sections),
        do: [{"request", %{"before" => before}}],
        else: [{"answer", %{"before" => before, "implementation" => implementation}}]

    request_groups ++
      [
        {"response", %{"after" => Map.get(sections, "after", [])}},
        {"on_error", %{"on_error" => Map.get(sections, "on_error", [])}}
      ]
  end

  defp script_key?(sections, key) do
    match?({:ok, %{plugin: "script"}, _list, _index}, EditorTree.find(sections, key))
  end

  # A step's `streams?/1` answer for its settings as they stand, prepared
  # as `StepBodies`' `stoppable?/3` prepares them.
  defp step_streams(plugin_id, settings, section) do
    case Plugins.fetch(plugin_id) do
      {:ok, plugin} ->
        opts =
          case plugin.init(editor_settings(plugin_id, settings, section)) do
            {:ok, opts} -> opts
            {:error, _messages} -> %{}
          end

        case ReactiveProxy.Plugin.streams(plugin, opts) do
          true -> true
          {:holds, reason} when is_binary(reason) -> {:holds, reason}
        end

      :error ->
        {:holds, "not streamable"}
    end
  rescue
    error ->
      Logger.warning(
        "PipelinesLive.Editor: #{plugin_id}'s streams?/1 raised: #{Exception.message(error)}"
      )

      {:holds, "not streamable"}
  end

  @doc """
  Whether a step of this plugin, with these settings in this section,
  asks for a body phase (`c:ReactiveProxy.Plugin.requirements/1`): a
  body step, which holds its side's body.
  """
  def body_step?(plugin_id, settings, section) do
    with {:ok, plugin} <- Plugins.fetch(plugin_id),
         {:ok, opts} <- plugin.init(editor_settings(plugin_id, settings, section)) do
      Enum.any?(
        plugin.requirements(opts),
        &(&1 in [:request_body, :response_body] and function_exported?(plugin, &1, 3))
      )
    else
      _ -> false
    end
  rescue
    error ->
      Logger.warning(
        "PipelinesLive.Editor: #{plugin_id}'s requirements/1 raised: #{Exception.message(error)}"
      )

      false
  end

  # The recorded response the upstream node says is in use: its status (the
  # response side's before) and when the exchange was recorded.
  defp recorded_status({:ok, %{response: %{before: %{status: status}}}}), do: status
  defp recorded_status(_preview), do: nil

  # A recorded response body the recording kept only part of, while On
  # send runs on the recording (`Preview`'s `cut_bodies`): the bytes kept,
  # the size it had, and the host and tenant for how to record it whole;
  # nil otherwise.
  defp recorded_cut({:ok, %{cut_bodies: %{response: cut}} = result}, {:ok, exchange}) do
    kept =
      case Map.get(exchange, :response_text_body) do
        text when is_binary(text) -> byte_size(text)
        _none -> 0
      end

    %{
      kept: kept,
      size: recorded_response_size(exchange),
      host: cut.host,
      tenant_id: Map.get(result, :tenant_id)
    }
  end

  defp recorded_cut(_preview, _exchange), do: nil

  defp recorded_at({:ok, exchange}),
    do: Map.get(exchange, :requested_at) || Map.get(exchange, :inserted_at)

  defp recorded_at(_exchange), do: nil

  # The preview's upstream node, nil before a preview has run.
  defp preview_upstream({:ok, %{upstream: %{} = upstream}}), do: upstream
  defp preview_upstream(_preview), do: nil

  # Each run step's saved output for its card, `step id => shown output`
  # (`SavedStepOutputs.shown/2`): as the last preview run judged it (stale or
  # not), across the request, response and body steps; a stored entry the
  # preview did not reach (or before it ran) without a stale verdict.
  defp card_outputs(preview, step_outputs) do
    stored =
      (step_outputs || %{})
      |> Map.delete(PreviewUpstream.key())
      |> Map.new(fn {step_id, entry} ->
        {step_id, entry |> SavedStepOutputs.shown(%{}) |> Map.put(:stale?, nil)}
      end)

    Map.merge(stored, previewed_outputs(preview))
  end

  defp previewed_outputs({:ok, result}) do
    [
      Map.get(result, :request_outcomes),
      result |> Map.get(:response) |> outcomes_of(),
      result |> Map.get(:bodies, %{}) |> Map.get(:request) |> outcomes_of(),
      result |> Map.get(:bodies, %{}) |> Map.get(:response) |> outcomes_of()
    ]
    |> Enum.flat_map(&List.wrap/1)
    |> Enum.reduce(%{}, fn
      %{id: id, summary: %{saved_output: %{} = saved}}, acc when is_binary(id) ->
        Map.put_new(acc, id, saved)

      _outcome, acc ->
        acc
    end)
  end

  defp previewed_outputs(_preview), do: %{}

  defp outcomes_of(%{outcomes: outcomes}) when is_list(outcomes), do: outcomes
  defp outcomes_of(_none), do: []

  # The time of the saved pipeline's copy of its linked exchange, while the
  # editor still links that exchange.
  defp linked_copy_at(given, linked_exchange_id) do
    if linked_exchange_id && Map.get(given, :source_exchange_id) == linked_exchange_id,
      do: Map.get(given, :linked_exchange_snapshot_at)
  end

  @doc "The exchange a last match ran on (`fetch_last_match/1`), nil without one."
  def last_match_exchange_id({:ok, %{exchange_id: id}}) when is_binary(id), do: id
  def last_match_exchange_id(_last_match), do: nil

  # The editor heading: stays at the top of the modal body while it scrolls.
  # The body has 1rem of top padding (`reactive_modal/1`) and a sticky
  # element stops below a scroll container's padding, so at `top-0` the
  # content scrolled past showed through that band above the heading. The
  # heading therefore sticks 1rem higher (`-top-4`), starts there in the
  # flow (`-mt-4`) and carries the padding itself (`pt-4`, h-10 of content),
  # on the line of the modal's controls, which float over its right end
  # (`float_header`). Its bottom edge turns amber while the Enabled switch
  # is off.
  defp heading_row_class,
    do:
      "sticky -top-4 -mt-4 pt-4 h-14 z-20 mb-2 pr-36 flex items-center gap-3 bg-white dark:bg-gray-800 " <>
        EnabledSwitch.heading_class()

  # What the editor shows of the editing session's other clients: built
  # once per render, handed to every card and field that shows who is in
  # it.
  defp collab(assigns) do
    EditingFeedback.collab(
      assigns[:editing],
      assigns[:editing_clients],
      assigns[:editing_changes],
      assigns[:editing_feedback],
      assigns[:myself],
      assigns[:editing_mark_open],
      (assigns[:dom_prefix] || "") <> "editing"
    )
  end

  @impl true
  def render(assigns) do
    assigns =
      assigns
      |> assign(:previous, previous_sections(assigns))
      |> assign(:collab, collab(assigns))

    ~H"""
    <%!-- The component's root carries the pipeline in its id. A live patch
         from one pipeline's editor to another's (PipelinesLive.Index keeps
         the page) would otherwise morph this editor's root into the next
         one's: the client never sees the old component leave, never has
         the server destroy it, and a patch back to it renders children the
         client has pruned ("no component for CID"). `#pipeline-editor`
         inside stays the stable id the page, the CSS and the hooks use. --%>
    <div id={"pipeline-editor-component-#{@id}"} class="contents">
      <div
        id={@dom_prefix <> "pipeline-editor"}
        data-pipeline-editor
        phx-hook="EditorColumns"
      >
        <Layout.editor_columns_style />
        <%!-- Keeps the step cards in view still when another member of the
           draft (the assistant, a colleague) changes something above them:
           assets/js/hooks/steps_scroll_anchor.js. --%>
        <div id={@dom_prefix <> "pipeline-editor-scroll-anchor"} phx-hook="StepsScrollAnchor" hidden>
        </div>
        <div id={@dom_prefix <> "pipeline-editor-heading"} class={heading_row_class()}>
          <h3 class="text-lg font-bold text-gray-900 dark:text-white">
            {cond do
              @read_only -> "Pipeline"
              @pipeline.id -> "Edit Pipeline"
              true -> "Create New Pipeline"
            end}
            <.help_link topic={:pipeline_editor} />
          </h3>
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
            :if={@pipeline.id}
            id={@dom_prefix <> "pipeline-editor-flow"}
            navigate={FlowComponents.flow_path(@pipeline.id, assigns[:preview_exchange_id])}
            data-workbench-open={
              FlowComponents.workbench_key(@pipeline.id, assigns[:preview_exchange_id])
            }
            class="rp-btn rp-btn-secondary rp-btn-xs"
            title="The saved pipeline as a flow diagram"
          >
            <.icon name="hero-rectangle-group" class="w-3.5 h-3.5 mr-1" /> Flow
          </.link>
          <%!-- With the Workbench on, the history opens as a tab after this
             one (`Workbench.PipelineHistoryItem`; the hook takes the click
             before `phx-click`); without it, the panel below the editor. --%>
          <%= if @pipeline.id && ReactiveProxy.Licensing.feature_enabled?(:version_history) do %>
            <button
              type="button"
              id={@dom_prefix <> "pipeline-editor-history"}
              phx-click="toggle_history"
              phx-target={@myself}
              data-workbench-open={"pipeline-history:#{@pipeline.id}"}
              class={[
                "rp-btn rp-btn-xs",
                if(@show_history, do: "rp-btn-primary", else: "rp-btn-secondary")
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
          <%!-- Who else is here, in the sticky heading so it stays in view
             while the editor scrolls: one row of a fixed height, cut off
             rather than wrapped, so a join or a leave never moves anything.
             The heading stops short of the modal's controls, which float
             over its right end (`reactive_modal`'s `float_header`). --%>
          <div
            :if={@editing}
            id={@dom_prefix <> "editing-presence-row"}
            class="flex h-6 min-w-0 shrink items-center gap-2 overflow-hidden"
          >
            <EditingPresence.header
              id_prefix={@dom_prefix <> "editing"}
              clients={@editing_clients}
              me={@editing.client_id}
              hide_me
            />
          </div>
        </div>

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
            class="rp-btn rp-btn-primary rp-btn-sm text-sm mt-2"
          >
            Start editing
          </button>
        </.callout>

        <p
          :if={@read_only_access}
          id={@dom_prefix <> "pipeline-editor-read-only-note"}
          class="text-sm text-gray-600 dark:text-gray-300 mb-4"
        >
          Read-only: changing pipelines needs the tenant admin role.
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
            {@editing_diverged[:by] || "Someone"} saved this pipeline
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
              class="rp-btn rp-btn-warning rp-btn-sm text-sm"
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
              class="rp-btn rp-btn-warning rp-btn-sm text-sm shrink-0"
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

        <%!-- The preview sits to the right of the form on wide screens, each
           column scrolling on its own so the preview stays in view while
           the form scrolls; below xl it stacks under the form. Without an
           exchange to preview against it holds an empty state. --%>
        <div
          id={@dom_prefix <> "pipeline-editor-with-preview"}
          data-editor-with-preview
          class="flex flex-col gap-6 xl:grid xl:grid-cols-[minmax(0,3fr)_minmax(0,2fr)] xl:items-start"
        >
          <div class="min-w-0 xl:max-h-[calc(100dvh-15rem)] xl:overflow-y-auto xl:pr-2">
            <%!-- The Linked Exchange box's own form, empty: its input sits in
            the pipeline form below and names this one, since forms cannot
            nest. --%>
            <form
              id={@dom_prefix <> "pipeline-linked-exchange-form"}
              phx-submit="update_exchange_link"
              phx-target={@myself}
              class="hidden"
            >
            </form>
            <form
              id={@dom_prefix <> "pipeline-editor-form"}
              phx-hook="EditingFocus"
              data-presence-id={@dom_prefix <> "editing-presence"}
              phx-target={@myself}
              phx-change="validate"
              phx-submit="save"
              class="relative space-y-4"
            >
              <%!-- Two-column layout on large screens, single column on mobile.
             A fieldset so that one attribute disables every field and button
             in it for a member who may only read the pipeline. --%>
              <fieldset
                id={@dom_prefix <> "pipeline-editor-fields"}
                data-editor-fields
                disabled={@read_only}
                class={[
                  "grid grid-cols-1 gap-6 min-w-0 border-0 p-0 m-0",
                  "lg:grid-cols-[minmax(0,2fr)_minmax(0,3fr)] xl:grid-cols-1 2xl:grid-cols-[minmax(0,2fr)_minmax(0,3fr)]"
                ]}
              >
                <%!-- Left Column: Basic Fields + Conditions. Each column opens
                    with a header row of one height
                    (`Layout.column_header_class/0`):
                    the source exchange and last match here, Steps beside
                    it, the preview selector in the third, so the boxes
                    under them start level. --%>
                <div
                  id={@dom_prefix <> "pipeline-editor-column-details"}
                  data-editor-column="details"
                  class="min-w-0"
                >
                  <Layout.column_strip
                    column="details"
                    label="Details"
                    icon="hero-chevron-double-right"
                    dom_prefix={@dom_prefix}
                  />
                  <div
                    id={@dom_prefix <> "pipeline-editor-details-content"}
                    data-editor-content="details"
                    class="min-w-0 space-y-4"
                  >
                    <div class={Layout.column_header_class()} data-editor-header>
                      <%!-- Read once the editor is connected. --%>
                      <.live_component
                        :if={@pipeline.id}
                        module={ReactiveProxyWeb.PipelinesLive.ActivityLinks}
                        id={"pipeline-editor-activity-#{@pipeline.id}"}
                        id_prefix={@dom_prefix <> "pipeline-editor-activity"}
                        pipeline_id={@pipeline.id}
                        source_exchange_id={@linked_exchange_id}
                        copy_at={linked_copy_at(@given_pipeline, @linked_exchange_id)}
                        tenant_id={@tenant_id}
                        current_user={@current_user}
                        editor_last_match={@last_match}
                        refresh_target={@myself}
                        dom_prefix={@dom_prefix}
                      />
                      <Layout.column_collapse
                        column="details"
                        class="ml-auto"
                        label="Details"
                        icon="hero-chevron-double-left"
                        dom_prefix={@dom_prefix}
                      />
                    </div>
                    <Layout.linked_exchange_box
                      linked_exchange_id={@linked_exchange_id}
                      exchange_id_input={@exchange_id_input}
                      saved?={not is_nil(@pipeline.id)}
                      last_match_exchange_id={last_match_exchange_id(@last_match)}
                      opened_exchange_id={opened_exchange_id(assigns)}
                      myself={@myself}
                      dom_prefix={@dom_prefix}
                    />
                    <div class="relative">
                      <label
                        for={@dom_prefix <> "pipeline_name"}
                        class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
                      >
                        Name
                      </label>
                      <input
                        type="text"
                        id={@dom_prefix <> "pipeline_name"}
                        name="pipeline[name]"
                        value={@form[:name].value}
                        data-editing-node="meta"
                        data-editing-field="name"
                        phx-debounce="300"
                        required
                        class="rp-input w-full"
                        placeholder="Enter pipeline name"
                      />
                      <EditingPresence.in_field collab={@collab} node="meta" field="name" />
                    </div>

                    <div class="relative">
                      <label
                        for={@dom_prefix <> "pipeline_description"}
                        class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
                      >
                        Description (Optional)
                      </label>
                      <textarea
                        id={@dom_prefix <> "pipeline_description"}
                        name="pipeline[description]"
                        rows="2"
                        data-editing-node="meta"
                        data-editing-field="description"
                        phx-debounce="300"
                        class="rp-input w-full"
                        placeholder="Enter pipeline description"
                      >{@form[:description].value}</textarea>
                      <EditingPresence.in_field collab={@collab} node="meta" field="description" />
                    </div>

                    <%!-- One row for the three numbers; each help sentence sits
                       behind the ⓘ next to its label (`Panels.field_hint/1`) and is
                       still read out through aria-describedby. --%>
                    <div class="grid grid-cols-[minmax(0,3fr)_minmax(0,4fr)_minmax(0,5fr)] gap-2">
                      <div class="relative min-w-0">
                        <div class="flex items-center gap-1 mb-1">
                          <label
                            for={@dom_prefix <> "pipeline_priority"}
                            class="text-sm font-medium text-gray-700 dark:text-gray-300 truncate"
                          >
                            Priority
                          </label>
                          <Panels.field_hint id={@dom_prefix <> "pipeline_priority-hint"}>
                            Lower runs first: a pipeline with a lower number is tried before one with a higher number.
                          </Panels.field_hint>
                        </div>
                        <input
                          type="number"
                          id={@dom_prefix <> "pipeline_priority"}
                          name="pipeline[priority]"
                          value={@form[:priority].value}
                          min="1"
                          max="1000"
                          data-editing-node="meta"
                          data-editing-field="priority"
                          phx-debounce="300"
                          required
                          aria-describedby={@dom_prefix <> "pipeline_priority-hint"}
                          class="rp-input-sm w-full"
                          placeholder="100"
                        />
                        <EditingPresence.in_field collab={@collab} node="meta" field="priority" />
                      </div>

                      <div class="relative min-w-0">
                        <div class="flex items-center gap-1 mb-1">
                          <label
                            for={@dom_prefix <> "pipeline_deadline_ms"}
                            class="text-sm font-medium text-gray-700 dark:text-gray-300 truncate"
                          >
                            Deadline (ms)
                          </label>
                          <Panels.field_hint
                            id={@dom_prefix <> "pipeline_deadline_ms-hint"}
                            align="center"
                          >
                            The steps' time budget per exchange, across the request and the response; the wait for the upstream does not count.
                          </Panels.field_hint>
                        </div>
                        <input
                          type="number"
                          id={@dom_prefix <> "pipeline_deadline_ms"}
                          name="pipeline[deadline_ms]"
                          value={@form[:deadline_ms].value}
                          min="1"
                          max="600000"
                          data-editing-node="meta"
                          data-editing-field="deadline_ms"
                          phx-debounce="300"
                          aria-describedby={@dom_prefix <> "pipeline_deadline_ms-hint"}
                          class="rp-input-sm w-full"
                          placeholder="10000"
                        />
                        <EditingPresence.in_field collab={@collab} node="meta" field="deadline_ms" />
                      </div>

                      <div class="relative min-w-0">
                        <div class="flex items-center gap-1 mb-1">
                          <label
                            for={@dom_prefix <> "pipeline_body_max_bytes"}
                            class="text-sm font-medium text-gray-700 dark:text-gray-300 truncate"
                          >
                            Body limit (bytes)
                          </label>
                          <Panels.field_hint
                            id={@dom_prefix <> "pipeline_body_max_bytes-hint"}
                            align="right"
                          >
                            The largest body this pipeline's body steps take; 0 for no limit, empty for the tenant's body inspection cap. A body past the tenant's spool threshold is written to disk while the steps run. A limit above 16 MiB must refuse.
                          </Panels.field_hint>
                        </div>
                        <input
                          type="number"
                          id={@dom_prefix <> "pipeline_body_max_bytes"}
                          name="pipeline[body_max_bytes]"
                          value={@form[:body_max_bytes].value}
                          min="0"
                          data-editing-node="meta"
                          data-editing-field="body_max_bytes"
                          phx-debounce="300"
                          aria-describedby={@dom_prefix <> "pipeline_body_max_bytes-hint"}
                          class="rp-input-sm w-full"
                          placeholder="Tenant cap"
                        />
                        <EditingPresence.in_field collab={@collab} node="meta" field="body_max_bytes" />
                      </div>
                    </div>

                    <%!-- Errors under the row: a column is too narrow to hold one. --%>
                    <div
                      :if={@form.errors[:deadline_ms] || @form.errors[:body_max_bytes]}
                      class="-mt-2 space-y-1"
                    >
                      <p
                        :for={{message, _opts} <- Keyword.get_values(@form.errors, :deadline_ms)}
                        id={@dom_prefix <> "pipeline_deadline_ms-error"}
                        class="text-xs text-red-600 dark:text-red-400"
                      >
                        Deadline {message}
                      </p>
                      <p
                        :for={{message, _opts} <- Keyword.get_values(@form.errors, :body_max_bytes)}
                        id={@dom_prefix <> "pipeline_body_max_bytes-error"}
                        class="text-xs text-red-600 dark:text-red-400"
                      >
                        Body limit {message}
                      </p>
                    </div>

                    <%!-- Shown with or without a limit: the policy also
                       decides a body the proxy cannot hold for other
                       reasons (the tenant's cap, transformations off, an
                       undecodable coding, an event stream, a 206). --%>
                    <div class="relative">
                      <div class="flex items-center gap-1 mb-1">
                        <label
                          for={@dom_prefix <> "pipeline_over_limit"}
                          class="text-sm font-medium text-gray-700 dark:text-gray-300"
                        >
                          Over the limit
                        </label>
                        <Panels.field_hint
                          id={@dom_prefix <> "pipeline_over_limit-hint"}
                          align="right"
                        >
                          What the body steps do with a body the proxy cannot hold: over this limit or the tenant's cap, body transformations off, a coding it cannot decode, an event stream or a 206.
                        </Panels.field_hint>
                      </div>
                      <select
                        id={@dom_prefix <> "pipeline_over_limit"}
                        name="pipeline[over_limit]"
                        data-editing-node="meta"
                        data-editing-field="over_limit"
                        aria-describedby={@dom_prefix <> "pipeline_over_limit-hint"}
                        class="rp-input w-full"
                      >
                        {Phoenix.HTML.Form.options_for_select(
                          [
                            {"Refuse — fail the body step", "refuse"},
                            {"Bypass — send the body on unchanged", "bypass"}
                          ],
                          @form[:over_limit].value || "refuse"
                        )}
                      </select>
                      <EditingPresence.in_field collab={@collab} node="meta" field="over_limit" />
                      <p
                        :for={{message, _opts} <- Keyword.get_values(@form.errors, :over_limit)}
                        id={@dom_prefix <> "pipeline_over_limit-error"}
                        class="mt-1 text-xs text-red-600 dark:text-red-400"
                      >
                        Over the limit {message}
                      </p>
                    </div>

                    <div class="relative">
                      <div class="flex items-center gap-1 mb-1">
                        <label
                          for={@dom_prefix <> "pipeline_failure_log_level"}
                          class="text-sm font-medium text-gray-700 dark:text-gray-300"
                        >
                          Log failures
                        </label>
                        <Panels.field_hint
                          id={@dom_prefix <> "pipeline_failure_log_level-hint"}
                          align="right"
                        >
                          The level the proxy's log records this pipeline's step failures at. Each failure is in the pipeline's execution either way; a step that crashed is always logged as an error.
                        </Panels.field_hint>
                      </div>
                      <select
                        id={@dom_prefix <> "pipeline_failure_log_level"}
                        name="pipeline[failure_log_level]"
                        data-editing-node="meta"
                        data-editing-field="failure_log_level"
                        aria-describedby={@dom_prefix <> "pipeline_failure_log_level-hint"}
                        class="rp-input w-full"
                      >
                        {Phoenix.HTML.Form.options_for_select(
                          [
                            {"Off", "off"},
                            {"Debug (default)", "debug"},
                            {"Info", "info"},
                            {"Warning", "warning"},
                            {"Error", "error"}
                          ],
                          @form[:failure_log_level].value || "debug"
                        )}
                      </select>
                      <EditingPresence.in_field
                        collab={@collab}
                        node="meta"
                        field="failure_log_level"
                      />
                      <p
                        :for={
                          {message, _opts} <- Keyword.get_values(@form.errors, :failure_log_level)
                        }
                        id={@dom_prefix <> "pipeline_failure_log_level-error"}
                        class="mt-1 text-xs text-red-600 dark:text-red-400"
                      >
                        Log failures {message}
                      </p>
                    </div>

                    <%!-- Labels Section --%>
                    <div class="border-t border-gray-200 dark:border-gray-700 pt-4">
                      <div class="flex items-center justify-between mb-3">
                        <h4 class="text-sm font-medium text-gray-700 dark:text-gray-300">
                          Labels
                        </h4>
                        <span class="text-xs text-gray-500 dark:text-gray-300">
                          Key-value pairs to organize and filter pipelines
                        </span>
                      </div>

                      <div class="space-y-2">
                        <div
                          :for={{key, value} <- Enum.sort(Map.get(@pipeline, :labels, %{}))}
                          class="relative flex items-center gap-2 p-2 bg-gray-50 dark:bg-gray-800 rounded"
                        >
                          <span class="text-sm font-medium text-gray-700 dark:text-gray-300 min-w-0 flex-shrink-0">
                            {key}:
                          </span>
                          <input
                            type="text"
                            name={"label_value_#{key}"}
                            value={value}
                            data-editing-node="labels"
                            data-editing-field={key}
                            phx-blur="update_label_value"
                            phx-value-key={key}
                            phx-target={@myself}
                            class="rp-input-sm flex-1"
                          />
                          <button
                            type="button"
                            phx-click="remove_label"
                            phx-value-key={key}
                            phx-target={@myself}
                            class="text-red-600 hover:text-red-700 dark:text-red-400 dark:hover:text-red-300 flex-shrink-0"
                            aria-label={"Remove label #{key}"}
                          >
                            <.icon name="hero-trash" class="h-3 w-3" />
                          </button>
                          <EditingPresence.in_field
                            collab={@collab}
                            node="labels"
                            field={key}
                            class="right-8 -top-2"
                          />
                        </div>

                        <%!-- A new pipeline without a path label is offered its path
                        condition's pattern (`PathLabel`); nothing is added unasked. The `:for`
                        binds the suggestion once (none or one). --%>
                        <div
                          :for={
                            path <-
                              if(@read_only, do: [], else: List.wrap(suggested_path_label(@pipeline)))
                          }
                          id={@dom_prefix <> "pipeline-path-label-suggestion"}
                          class="flex items-center gap-2 text-xs text-gray-500 dark:text-gray-300"
                        >
                          <span>Suggested:</span>
                          <button
                            type="button"
                            phx-click="add_path_label"
                            phx-value-path={path}
                            phx-target={@myself}
                            class="rp-btn rp-btn-outline rp-btn-xs min-w-0"
                            title={"Add the label #{PathLabel.key()}: #{path}"}
                          >
                            <.icon name="hero-plus" class="w-3 h-3 mr-1 flex-shrink-0" />
                            <span class="truncate font-mono">
                              {PathLabel.key()}: {path}
                            </span>
                          </button>
                        </div>

                        <%!-- Not a <form>: nesting forms is invalid HTML and would break
                      the parent pipeline form's submit. Track field values via phx-blur
                      and add the label with a phx-click button. --%>
                        <div class="flex items-center gap-2">
                          <input
                            type="text"
                            name="key"
                            value={@new_label_key}
                            phx-blur="update_new_label"
                            phx-value-field="key"
                            phx-target={@myself}
                            placeholder="Key (e.g., env)"
                            class="rp-input-sm flex-1 min-w-0"
                          />
                          <input
                            type="text"
                            name="value"
                            value={@new_label_value}
                            phx-blur="update_new_label"
                            phx-value-field="value"
                            phx-target={@myself}
                            placeholder="Value (e.g., prod)"
                            class="rp-input-sm flex-1 min-w-0"
                          />
                          <button
                            type="button"
                            phx-click="add_label"
                            phx-target={@myself}
                            class="rp-btn rp-btn-primary rp-btn-sm flex-shrink-0"
                          >
                            <.icon name="hero-plus" class="w-3 h-3 mr-1" /> Add
                          </button>
                        </div>
                      </div>
                    </div>

                    <Panels.parameters_panel
                      parameters={Map.get(@pipeline, :parameters) || []}
                      continue?={continue?(@sections)}
                      undeclared={undeclared_reads(@sections, Map.get(@pipeline, :parameters) || [])}
                      errors={@parameter_errors}
                      read_only={@read_only}
                      collab={@collab}
                      myself={@myself}
                      dom_prefix={@dom_prefix}
                    />

                    <Panels.context_panel
                      context={Map.get(@pipeline, :context) || []}
                      undeclared={
                        undeclared_context_writes(@sections, Map.get(@pipeline, :context) || [])
                      }
                      errors={@context_errors}
                      read_only={@read_only}
                      collab={@collab}
                      myself={@myself}
                      dom_prefix={@dom_prefix}
                    />

                    <Panels.nesting_section
                      pipeline={@pipeline}
                      sections={@sections}
                      form={@form}
                      nesting_pipelines={@nesting_pipelines}
                      exchange_id={@preview_exchange_id}
                      dom_prefix={@dom_prefix}
                    />

                    <%!-- Conditions Section: the host the pipeline matches,
                       then the condition editor (`Components.ConditionEditor`),
                       shared with the branches and catches. The tests editor
                       lays its Match Conditions out the same way. --%>
                    <div class="border-t border-gray-200 dark:border-gray-700 pt-4">
                      <div class="flex items-center justify-between mb-3">
                        <h4 class="text-sm font-medium text-gray-700 dark:text-gray-300">
                          Match Conditions
                        </h4>
                        <ConditionEditor.picker
                          id={@dom_prefix <> "pipeline-add-condition-picker"}
                          types={@condition_types}
                          target={@myself}
                          aria_label="Add match condition"
                        />
                      </div>

                      <%!-- The host pattern is one field: its two choices and
                         the pattern travel as one `set_meta`. --%>
                      <fieldset
                        id={@dom_prefix <> "pipeline-host-editing-field"}
                        data-editing-node="meta"
                        data-editing-field="host_pattern"
                        class="relative min-w-0 border-0 p-0 m-0"
                      >
                        <Panels.host_pattern_field
                          form={@form}
                          myself={@myself}
                          class="mb-4"
                          dom_prefix={@dom_prefix}
                        />
                        <%!-- Between the label and the host choices. --%>
                        <EditingPresence.in_field
                          collab={@collab}
                          node="meta"
                          field="host_pattern"
                          class="left-28 top-0.5"
                        />
                      </fieldset>

                      <ConditionEditor.rows
                        id_prefix={@dom_prefix <> "pipeline-condition-"}
                        conditions={Map.get(@pipeline, :conditions) || %{}}
                        target={@myself}
                        proxy_user_options={@proxy_user_options}
                        editing_field="condition"
                      >
                        <:presence :let={{_key, condition}}>
                          <StepFields.condition_presence collab={@collab} condition={condition} />
                        </:presence>
                      </ConditionEditor.rows>
                      <Panels.pipeline_body_matching_note
                        conditions={Map.get(@pipeline, :conditions, %{})}
                        enabled={@body_matching_enabled}
                        max_bytes={@body_match_max_bytes}
                        tenant_id={@tenant_id}
                        dom_prefix={@dom_prefix}
                      />
                    </div>
                  </div>
                </div>

                <%!-- Right Column: the steps --%>
                <div
                  id={@dom_prefix <> "pipeline-editor-column-pipeline"}
                  data-editor-column="pipeline"
                  class="min-w-0"
                >
                  <Layout.column_strip
                    column="pipeline"
                    label="Pipeline"
                    icon="hero-chevron-double-left"
                    dom_prefix={@dom_prefix}
                  />
                  <div
                    id={@dom_prefix <> "pipeline-editor-pipeline-content"}
                    data-editor-content="pipeline"
                    class="min-w-0 space-y-4"
                  >
                    <.callout
                      :if={@session_form_errors != []}
                      id={@dom_prefix <> "editing-session-errors"}
                      kind={:error}
                      size={:sm}
                    >
                      <p :for={message <- @session_form_errors}>{message}</p>
                    </.callout>
                    <Sections.pipeline_sections
                      sections={@sections}
                      previous={@previous}
                      step_errors={@step_errors}
                      live_errors={@session_errors}
                      collab={@collab}
                      notes={@editing_notes}
                      tenant_id={@tenant_id}
                      read_only={@read_only}
                      json_paths={@json_paths}
                      name_hints={with_path_hints(@name_hints, @pipeline)}
                      step_input?={not is_nil(@preview_exchange_id)}
                      exchange_id={@preview_exchange_id}
                      proxy_user_options={@proxy_user_options}
                      call_targets={@call_targets}
                      granted_proxy_users={@granted_proxy_users}
                      pipeline_id={@pipeline.id}
                      over_limit={@form[:over_limit].value}
                      collapsed_sections={@collapsed_sections}
                      variables_licensed?={@variables_licensed?}
                      site={@site}
                      myself={@myself}
                      var_refs={PreviewFields.var_refs(assigns)}
                      step_refs={VarRefs.step_reads(stored_sections(@sections))}
                      run={
                        %{
                          read_only: @read_only,
                          can_run: is_binary(@pipeline.id) and is_binary(@preview_exchange_id),
                          can_call: is_binary(@preview_exchange_id),
                          running: @running,
                          run_error: @run_error,
                          recorded_calls: @recorded_calls,
                          outputs: card_outputs(@preview, @step_outputs),
                          upstream: preview_upstream(@preview),
                          recorded: %{
                            status: recorded_status(@preview),
                            at: recorded_at(@preview_exchange),
                            by: PreviewPanel.recorded_by(@preview_exchange),
                            cut: recorded_cut(@preview, @preview_exchange),
                            exchange_id: if(is_nil(@preview_copy_at), do: @preview_exchange_id)
                          },
                          current_user: @current_user
                        }
                      }
                      dom_prefix={@dom_prefix}
                    />
                  </div>
                </div>
              </fieldset>
              <%!-- The others' mouse pointers and text carets, drawn by the
                 EditingFocus hook over the form (relative to this layer). It
                 takes no clicks and patches leave it alone. Last child, so
                 the form's space-y leaves it no margin. --%>
              <div
                id={@dom_prefix <> "editing-cursors"}
                data-editing-cursors
                phx-update="ignore"
                aria-hidden="true"
                class="pointer-events-none absolute inset-0 z-30 overflow-hidden"
                style="margin: 0"
              >
              </div>
            </form>
          </div>

          <aside
            id={@dom_prefix <> "pipeline-editor-preview-column"}
            data-editor-column="preview"
            class="min-w-0 xl:max-h-[calc(100dvh-15rem)] xl:overflow-y-auto"
          >
            <Layout.column_strip
              column="preview"
              label="Preview"
              icon="hero-chevron-double-left"
              dom_prefix={@dom_prefix}
            />
            <div
              id={@dom_prefix <> "pipeline-editor-preview-content"}
              data-editor-content="preview"
              class="min-w-0"
            >
              <div class={[Layout.column_header_class(), "mb-4"]} data-editor-header>
                <PreviewPanel.selector
                  :if={@pipeline.id && @preview_exchange_id}
                  options={@preview_options}
                  selected={@preview_kind}
                  copy_at={@preview_copy_at}
                  current_user={@current_user}
                  target={@myself}
                  dom_prefix={@dom_prefix}
                />
                <Layout.column_collapse
                  column="preview"
                  class="ml-auto"
                  label="Preview"
                  icon="hero-chevron-double-right"
                  dom_prefix={@dom_prefix}
                />
              </div>
              <p
                :if={@opened_exchange == :unavailable}
                id={@dom_prefix <> "pipeline-preview-opened-unavailable"}
                class="mb-3 text-xs text-gray-600 dark:text-gray-300"
              >
                <.icon name="hero-information-circle" class="w-4 h-4 align-text-bottom" />
                The exchange you opened the editor from is not available: it is not recorded for this tenant, or you cannot read it.
              </p>
              <ReactiveDetailsView.details_empty
                :if={is_nil(@preview_exchange_id)}
                id={@dom_prefix <> "pipeline-preview-empty"}
                icon="hero-eye-slash"
                message={
                  if @pipeline.id,
                    do:
                      "No exchange to preview against. Link an exchange in Details, or send a request this pipeline matches; a match from the last hour is used automatically.",
                    else: "Link an exchange in Details to preview the pipeline against it."
                }
                class="rounded-md border border-dashed border-gray-300 dark:border-gray-600 px-4"
              />
              <PreviewPanel.panel
                :if={@preview_exchange_id}
                exchange_id={@preview_exchange_id}
                preview={@preview}
                copy_at={@preview_copy_at}
                current_user={@current_user}
                descriptions={PreviewFields.preview_descriptions(assigns)}
                streaming={step_streaming(@sections, @previous)}
                proxy_user_names={Map.new(@granted_proxy_users, &{&1.id, &1.display_name})}
                target={@myself}
                recorded_at={recorded_at(@preview_exchange)}
                recorded_by={PreviewPanel.recorded_by(@preview_exchange)}
                updating={@preview_running}
                failed={@preview_failed}
                sampling={if @preview_large, do: @preview_sampling}
                full_body={@preview_full}
                inputs={PreviewFields.preview_input_rows(assigns)}
                called_drafts={draft_names(assigns, :call)}
                wrapper_drafts={draft_names(assigns, :wrapper)}
                dom_prefix={@dom_prefix}
              />
            </div>
          </aside>
        </div>

        <EditingPanels.changes
          :if={@editing}
          id_prefix={@dom_prefix <> "editing"}
          items={@editing_changes}
          clients={@editing_clients}
          open={@editing_change_open}
          target={@myself}
        />

        <EditingPanels.activity
          :if={@editing}
          id_prefix={@dom_prefix <> "editing"}
          activity={@editing_activity}
          clients={@editing_clients}
          all?={@editing_activity_all}
          target={@myself}
        />

        <%!-- Version History Panel --%>
        <%= if @show_history && Map.get(@pipeline, :id) && ReactiveProxy.Licensing.feature_enabled?(:version_history) do %>
          <div class="mt-6 border-t border-gray-200 dark:border-gray-700 pt-6">
            <.live_component
              module={ReactiveProxyWeb.Components.VersionHistory}
              id={"pipeline-history-#{Map.get(@pipeline, :id)}"}
              version_module={ReactiveProxy.Pipelines.Pipeline.Version}
              resource_id={Map.get(@pipeline, :id)}
              tenant_id={@tenant_id}
              resource_label="Pipeline"
              current_user={@current_user}
              can_restore={not @read_only}
            />
          </div>
        <% end %>
      </div>
    </div>
    """
  end
end
