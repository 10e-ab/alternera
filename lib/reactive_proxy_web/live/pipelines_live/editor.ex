defmodule ReactiveProxyWeb.PipelinesLive.Editor do
  @moduledoc """
  The pipeline editor: the match fields (name, description, host pattern,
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
  section has no picker then (`add_container/3` refuses a container
  there too). Inside a Try that is Implementation's only node, the Try's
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
  typed (`follow_host_default/3`).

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
  Under it, behind an "Id & description" toggle (`step_meta/1`), the
  node's Id and optional Description, checked as they are typed (`set_step_id`,
  `set_step_description`): an id that is not a slug, or that another node
  has anywhere in the pipeline, is flagged under the field.

  A plugin step has, under its plugin's editor and behind an "Advanced"
  toggle (`disclosure/1`, shown when the timeout has an error), an
  **On failure** select
  (`set_step_on_error`: **Fail**, the default, or **on failure: go on**,
  worded apart from the Continue step) and, when
  its plugin's `stoppable?/1` says a timeout interrupts it (Script, Call),
  **Timeout (ms)** (`set_step_timeout`); the card's header badge says
  "Goes on after a failure" whatever the toggle shows. Its plugin's editor (`plugin.editor/0`
  names it, `step_editor/1` maps the name to the module) is a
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
  alias ReactiveProxy.MaskingAccess
  alias ReactiveProxy.Partition.UUIDv7
  alias ReactiveProxy.Pipelines
  alias ReactiveProxy.Pipelines.ApiActions
  alias ReactiveProxy.Pipelines.BodySample
  alias ReactiveProxy.Pipelines.CallInputs
  alias ReactiveProxy.Pipelines.Catalogue
  alias ReactiveProxy.Pipelines.ContextDeclarations
  alias ReactiveProxy.Pipelines.ContextRefs
  alias ReactiveProxy.Pipelines.Declarations
  alias ReactiveProxy.Pipelines.Flow
  alias ReactiveProxy.Pipelines.JsonPaths
  alias ReactiveProxy.Pipelines.Nesting
  alias ReactiveProxy.Pipelines.Node
  alias ReactiveProxy.Pipelines.PathParams
  alias ReactiveProxy.Pipelines.PreviewInputs
  alias ReactiveProxy.Pipelines.PreviewUpstream
  alias ReactiveProxy.Pipelines.Runner
  alias ReactiveProxy.Pipelines.SavedStepOutputs
  alias ReactiveProxy.Pipelines.SiteUpstream
  alias ReactiveProxy.Pipelines.StepVars
  alias ReactiveProxy.Pipelines.Store.CacheKey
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
  alias ReactiveProxyWeb.Components.HostPatternField
  alias ReactiveProxyWeb.Components.PipelineExecutionComponents
  alias ReactiveProxyWeb.Components.ProxyUserCondition
  alias ReactiveProxyWeb.Components.ReactiveDetailsView
  alias ReactiveProxyWeb.EditingFeedback
  alias ReactiveProxyWeb.EditingPostedFields
  alias ReactiveProxyWeb.NotificationHelpers
  alias ReactiveProxyWeb.PipelinesLive.EditingInside
  alias ReactiveProxyWeb.PipelinesLive.EditingPanels
  alias ReactiveProxyWeb.PipelinesLive.EditingPresence
  alias ReactiveProxyWeb.PipelinesLive.EditorSync
  alias ReactiveProxyWeb.PipelinesLive.EditorTree
  alias ReactiveProxyWeb.PipelinesLive.LastMatch
  alias ReactiveProxyWeb.PipelinesLive.NameHints
  alias ReactiveProxyWeb.PipelinesLive.Plugins.AuthorizeEditor
  alias ReactiveProxyWeb.PipelinesLive.Plugins.CallEditor
  alias ReactiveProxyWeb.PipelinesLive.Plugins.ConfigurationEditor
  alias ReactiveProxyWeb.PipelinesLive.Plugins.FailEditor
  alias ReactiveProxyWeb.PipelinesLive.Plugins.LocationPicker
  alias ReactiveProxyWeb.PipelinesLive.Plugins.MapEditor
  alias ReactiveProxyWeb.PipelinesLive.Plugins.PivotEditor
  alias ReactiveProxyWeb.PipelinesLive.Plugins.RequestEditor
  alias ReactiveProxyWeb.PipelinesLive.Plugins.RespondEditor
  alias ReactiveProxyWeb.PipelinesLive.Plugins.ReturnEditor
  alias ReactiveProxyWeb.PipelinesLive.Plugins.ScriptEditor
  alias ReactiveProxyWeb.PipelinesLive.Plugins.StoreEditor
  alias ReactiveProxyWeb.PipelinesLive.Plugins.TransformEditor
  alias ReactiveProxyWeb.PipelinesLive.Plugins.ValidateEditor
  alias ReactiveProxyWeb.PipelinesLive.PreviewPanel
  alias ReactiveProxyWeb.PipelineWriteAccess

  # What a read-only editor still answers: the history panel and the
  # preview are reads (the preview sends and writes nothing), and so are
  # where this client is in the editing session, and *Start editing*
  # (which checks for itself that it may). A watcher points and has a
  # caret too.
  @read_only_events ~w(toggle_history run_preview set_preview_source refresh_last_match
    preview_sampling
    preview_full_body preview_inputs_change preview_inputs_reset preview_context_add
    preview_context_remove editing_focus editing_blur
    editing_cursor editing_start_editing toggle_change_diff toggle_activity_all
    editing_mark_seen editing_mark_open)

  # Events that change nothing the editing session holds: reads, the
  # page's own folding, buffers that are not the pipeline yet, the step
  # outputs (written on the stored pipeline, not the draft), and Save and
  # the session's own buttons, which talk to the session themselves.
  @unsynced_events @read_only_events ++
                     ~w(save toggle_section_collapsed toggle_step_collapsed
                        toggle_part_collapsed update_new_label set_exchange_id_input
                        run_step forget_step_output use_recorded_call
                        editing_confirm_resolve editing_take_theirs editing_overwrite
                        editing_discard_ask editing_discard_cancel editing_discard
                        editing_discard_close)

  @no_json_paths %{request: [], response: []}

  # No value typed over a recorded input (`Pipelines.PreviewInputs`).
  @no_input_edits %{start: %{}, inner: %{}}

  # The Activity panel keeps as many entries as the session's snapshot
  # carries.
  @activity_kept 50

  # How long a folded section's or card's header shows what another
  # client just did inside it.
  @note_ms 5_000

  # Above this body size the preview runs in the background
  # (`background_preview?/2`).
  @background_preview_bytes 262_144

  @section_titles %{
    "before" => "Before",
    "implementation" => "Implementation",
    "after" => "After",
    "on_error" => "On error"
  }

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
      head: "bg-sky-50 dark:bg-gray-800 border-sky-200 dark:border-sky-900",
      title: "text-sky-900 dark:text-sky-300",
      dot: "bg-sky-500"
    },
    "implementation" => %{
      rail: "border-violet-400 dark:border-violet-600",
      head: "bg-violet-50 dark:bg-gray-800 border-violet-200 dark:border-violet-900",
      title: "text-violet-900 dark:text-violet-300",
      dot: "bg-violet-500"
    },
    "after" => %{
      rail: "border-emerald-400 dark:border-emerald-600",
      head: "bg-emerald-50 dark:bg-gray-800 border-emerald-200 dark:border-emerald-900",
      title: "text-emerald-900 dark:text-emerald-300",
      dot: "bg-emerald-500"
    },
    "on_error" => %{
      rail: "border-amber-400 dark:border-amber-600",
      head: "bg-amber-50 dark:bg-gray-800 border-amber-200 dark:border-amber-900",
      title: "text-amber-900 dark:text-amber-300",
      dot: "bg-amber-500"
    }
  }

  @default_deadline_ms 10_000
  @over_limit_values ["refuse", "bypass"]
  # The containers an Add step... picker adds (`container:<type>`).
  @container_types ["choice", "try", "cache"]
  # A cache's settings its panel edits, as `set_cache_field` names them.
  # (`EditorTree.cache_limits/0` names the three limits.)
  # `statuses` is a response cache's rule, its text kept in `response`.
  @cache_fields ~w(key ttl store wait_ms max_entries max_value_bytes max_bytes statuses)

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

  # Convert list to map for UI editing
  defp list_to_map_for_ui(nil), do: %{}
  defp list_to_map_for_ui([]), do: %{}

  defp list_to_map_for_ui(list) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.into(%{}, fn {item, idx} -> {"item_#{idx}", item} end)
  end

  defp list_to_map_for_ui(map) when is_map(map), do: map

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

  # A message of the editing session, forwarded by the page
  # (`PipelinesLive.Index`): the session sends to the page's process.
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

  # A change to the tree: the save's errors were about the tree as it was.
  defp put_sections(socket, sections) do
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

    key =
      if given.id,
        do: Sessions.key(tenant_id, :pipeline, given.id),
        else: Sessions.new_key(tenant_id, :pipeline)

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

  # The editor is read-only for a member who may not write pipelines (the
  # page's `read_only`, kept as `read_only_access`) and while it watches
  # someone else edit. The page, whose Update buttons sit outside the
  # component, hears when watching starts or ends.
  defp put_read_only(socket) do
    watching? = not is_nil(socket.assigns[:editing_watching])

    if socket.assigns[:editing_watching_told] != watching?,
      do: send(self(), {:pipeline_editor_watching, watching?})

    socket
    |> assign(:read_only, socket.assigns.read_only_access or watching?)
    |> assign(:editing_watching_told, watching?)
  end

  # A new pipeline has no id until it is saved; its draft's "new:<uuid>" is
  # what the page tells the assistant, so the agent can join the same draft.
  defp tell_new_draft(socket, {_tenant_id, :pipeline, "new:" <> _ = document_id}) do
    send(self(), {:pipeline_editor_new_draft, document_id})
    socket
  end

  defp tell_new_draft(socket, _key), do: socket

  # Whether the draft has unsaved changes. The page, whose Close sits
  # outside the component and asks first while it has, hears when it
  # changes.
  defp put_dirty(socket, dirty?) do
    if socket.assigns[:editing_dirty_told] != dirty?,
      do: send(self(), {:pipeline_editor_dirty, dirty?})

    socket
    |> assign(:editing_dirty, dirty?)
    |> assign(:editing_dirty_told, dirty?)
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

  defp assign_snapshot_state(socket, snapshot) do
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

  # The editor's state from the session's document: the tree (keeping the
  # keys and folding of what it already showed), the match conditions,
  # labels, form fields and linked exchange.
  defp show_document(socket, doc) do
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

  # Sends the editor's changes to the session.
  defp sync_session(%{assigns: %{editing: %{} = editing, read_only: false}} = socket) do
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

  defp sync_session(socket), do: socket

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

  # A change the session would refuse (a taken or malformed step id, a
  # plugin moved where it may not run) stays on the page, with the reason
  # on its node, until it is put right.
  defp show_refusals(socket, []), do: socket

  defp show_refusals(socket, refused) do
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

  defp push_field_values(socket, values),
    do: push_event(socket, "editing:field-value", %{values: values})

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
    |> push_event("editing:clients", %{
      ids: Enum.map(clients, & &1.id),
      typing: for(client <- clients, client[:typing], do: client.id)
    })
    |> EditingFeedback.after_presence(clients, socket.assigns.editing.doc)
  end

  # Another client's pointer or caret: straight on to the EditingFocus
  # hook, which draws it. No assign, no render.
  defp on_session_message(socket, {:cursor, info}) do
    push_event(socket, "editing:cursor", %{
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
    created(socket, id, false)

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

  # The save's refusals and the session's live check, per node: the card's
  # error box shows both.
  defp node_errors(step_errors, session_errors) do
    Map.merge(session_errors, step_errors, fn _key, live, saved -> Enum.uniq(saved ++ live) end)
  end

  # ── where this client is ────────────────────────────────────────────────
  #
  # The `EditingFocus` hook reports the node this client is in, and the
  # field in it (or none); the session shows it to the others. Nothing is
  # held: the others' fields stay enabled and the last change wins.

  defp move_focus(%{assigns: %{editing: nil}} = socket, _node, _field),
    do: assign(socket, :editing_focus, nil)

  defp move_focus(socket, node, field) do
    %{editing: editing, editing_focus: old} = socket.assigns
    new = if node, do: {node, field}

    if new == old do
      socket
    else
      Session.focus(editing.pid, editing.client_id, node, field)
      assign(socket, :editing_focus, new)
    end
  end

  defp session_call(fun) do
    fun.()
  catch
    :exit, reason ->
      Logger.error("PipelinesLive.Editor: the editing session did not answer: #{inspect(reason)}")
      {:error, {:session_down, reason}}
  end

  defp field_param(field) when is_binary(field) and field != "", do: field
  defp field_param(_field), do: nil

  # An `editing_cursor` event's kind and position, with only the keys the
  # session protocol names: a pointer's `rx`/`ry` clamped to 0..1, a
  # caret's `offset` (and `input`, the text input's index in its field) a
  # non-negative integer. nil is no pointer or caret.
  @cursor_name_max 200

  defp cursor_params(%{"kind" => kind} = params) when kind in ["pointer", "caret"] do
    kind = String.to_existing_atom(kind)

    case cursor_position(kind, Map.get(params, "position")) do
      {:ok, position} -> {:ok, kind, position}
      :error -> {:error, "bad #{kind} position"}
    end
  end

  defp cursor_params(_params), do: {:error, "bad kind"}

  defp cursor_position(_kind, nil), do: {:ok, nil}

  defp cursor_position(:pointer, %{"node" => node, "rx" => rx, "ry" => ry} = position)
       when is_number(rx) and is_number(ry) do
    with {:ok, node, field} <- cursor_place(node, Map.get(position, "field")) do
      {:ok, %{"node" => node, "field" => field, "rx" => unit(rx), "ry" => unit(ry)}}
    end
  end

  defp cursor_position(:caret, %{"node" => node, "offset" => offset} = position)
       when is_integer(offset) and offset >= 0 do
    input = Map.get(position, "input", 0)

    with true <- is_integer(input) and input >= 0,
         {:ok, node, field} <- cursor_place(node, Map.get(position, "field")) do
      {:ok, %{"node" => node, "field" => field, "offset" => offset, "input" => input}}
    else
      _bad -> :error
    end
  end

  defp cursor_position(_kind, _position), do: :error

  defp cursor_place(node, field)
       when is_binary(node) and node != "" and byte_size(node) <= @cursor_name_max and
              (is_nil(field) or (is_binary(field) and byte_size(field) <= @cursor_name_max)),
       do: {:ok, node, field_param(field)}

  defp cursor_place(_node, _field), do: :error

  defp unit(value), do: value |> max(0) |> min(1) |> Kernel.*(1.0)

  # Save, through the session: the editor's last changes first (a field
  # typed just before Save), then the session stores the working copy.
  defp session_save(socket, close?) do
    socket = sync_session(socket)

    if socket.assigns.editing_refused == [] do
      commit(socket, close?)
    else
      # A change the session refused (a malformed or taken step id) is
      # still on the page: saving now would store something else than
      # what the page shows.
      Logger.warning(
        "PipelinesLive.Editor: save refused, the editor holds changes the session refused: " <>
          inspect(socket.assigns.editing_refused)
      )

      {:noreply,
       socket
       |> assign(:step_errors, refusal_errors(socket))
       |> assign(:form_error, "The pipeline was not saved: a step needs attention.")}
    end
  end

  defp refusal_errors(socket) do
    socket
    |> assign(:step_errors, %{})
    |> show_refusals(socket.assigns.editing_refused)
    |> Map.get(:assigns)
    |> Map.fetch!(:step_errors)
  end

  defp commit(socket, close?) do
    editing = socket.assigns.editing

    case Session.commit(editing.pid, editing.client_id, close: close?) do
      {:ok, %{created: true, pipeline_id: id}} ->
        created(socket, id, close?)
        {:noreply, assign(socket, :editing, nil)}

      {:ok, %{pipeline_id: id}} ->
        saved(socket, id, close?)

      {:error, {:base_moved, info}} ->
        {:noreply,
         socket
         |> assign(:editing_diverged, info)
         |> assign(:editing_confirm, nil)
         |> assign(:form_error, nil)}

      {:error, access} when access in [:denied, :unknown] ->
        {:noreply, refuse_write(socket, "save", access)}

      {:error, error} ->
        if editing.key |> elem(2) |> String.starts_with?("new:"),
          do: Logger.error("Failed to create pipeline: #{inspect(error)}"),
          else: Logger.error("Failed to update pipeline: #{inspect(error)}")

        {:noreply, assign_save_error(socket, error)}
    end
  catch
    :exit, reason ->
      Logger.error(
        "PipelinesLive.Editor: the editing session did not answer Save: #{inspect(reason)}"
      )

      {:noreply, assign(socket, :form_error, "The pipeline was not saved: try again.")}
  end

  # Created: a new pipeline's session ends with its create. Kept open, the
  # page opens the editor again on the stored pipeline (its own session);
  # unread back, it closes as on Save and close.
  defp created(socket, id, close?) do
    case Ash.get(ReactiveProxy.Pipelines.Pipeline, id, actor: socket.assigns.current_user) do
      {:ok, pipeline} ->
        keep_unsaved_outputs(socket, pipeline)

        send(
          self(),
          {:pipeline_saved, if(close?, do: :created, else: {:created_open, pipeline})}
        )

      {:error, error} ->
        Logger.error(
          "PipelinesLive.Editor: created pipeline #{id} could not be read back: #{inspect(error)}"
        )

        send(self(), {:pipeline_saved, :created})
    end
  end

  # Saved and staying open (D1): the page shows the stored pipeline as the
  # one the editor opened on, so a re-render keeps the editor as it is.
  defp saved(socket, id, close?) do
    case Ash.get(ReactiveProxy.Pipelines.Pipeline, id, actor: socket.assigns.current_user) do
      {:ok, pipeline} ->
        send(self(), {:pipeline_saved, if(close?, do: :updated, else: {:kept_open, pipeline})})

        {:noreply,
         socket
         |> assign(:given_pipeline, pipeline)
         |> assign(:step_outputs, read_step_outputs(pipeline, socket.assigns, socket))
         |> assign(:step_errors, %{})
         |> assign(:form_error, nil)
         |> assign(:editing_diverged, nil)
         |> assign(:editing_confirm, nil)}

      {:error, error} ->
        Logger.error(
          "PipelinesLive.Editor: saved pipeline #{id} could not be read back: #{inspect(error)}"
        )

        send(self(), {:pipeline_saved, :updated})
        {:noreply, socket}
    end
  end

  # The tenant variables the sections and the match conditions reference
  # that the tenant does not define (`TenantVars.warnings/3`). Recomputed
  # only where the sections or the match conditions change; a save does
  # not refuse them, so they are a note, not an error.
  defp assign_variable_warnings(socket) do
    %{sections: sections, pipeline: pipeline} = socket.assigns

    warnings =
      TenantVars.warnings(
        stored_sections(sections),
        convert_map_to_list(Map.get(pipeline, :conditions)),
        socket.assigns[:tenant_id]
      )

    assign(socket, :variable_warnings, warnings)
  end

  # The pipeline's stored sections and On error, for the step ids save gives
  # and the exemptions of stored steps.
  defp previous_sections(socket_or_assigns) do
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

  defp call_target(pipeline) do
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

  defp fetch_last_match(socket) do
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

  defp opened_exchange_id(%{opened_exchange: {:ok, id}}), do: id
  defp opened_exchange_id(_assigns), do: nil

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

  # Settles which exchange the preview runs against. The exchange is read
  # once per editor session (`:preview_exchange`, nil until the first run
  # reads it) and kept; it is read again only for another exchange or on
  # Refresh.
  defp assign_preview_target(socket) do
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

  # The step editors' JSON paths: the preview exchange's, the response's
  # taken from a call from the preview when the pipeline keeps one, since
  # the response side runs on that body (a recording cut short has none).
  # While sampling, the response's paths come from the sample, as the
  # steps see it in the preview.
  # The response's paths are kept with the key they were computed under
  # (`response_paths_key/1`): reading a kept body's file and decoding a
  # large body twice is work worth doing once per call, not per change.
  defp assign_json_paths(socket) do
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

  # The Script starter for the step `key`: the shape of its side's body as
  # the enabled steps the walk visits before it leave it, run on the
  # preview exchange with the preview's own body phase
  # (`Pipelines.Preview.step_input/4`), or `return req.body` / `return
  # res.body` when that body is not JSON. Key names only, never values: the
  # body itself goes nowhere else. `{:ok, %{source, mode}}`
  # (`Starter.starter/2`) or `{:none, why}`.
  defp step_input_starter(socket, sections, key, mode \\ :full_body) do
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

  # The content type a new step's field starts with: the one the step
  # would see at its place on `side` of the preview exchange, as the
  # enabled steps before it leave it (`Pipelines.Preview.step_content_type/4`).
  # nil without an exchange or a content type.
  defp step_content_type(socket, sections, key, side) do
    case step_input_pipeline(socket, sections, key) do
      {:ok, pipeline, exchange} ->
        Pipelines.Preview.step_content_type(pipeline, exchange, side)

      {:none, why} ->
        Logger.info("PipelinesLive.Editor: no content type for step #{key}: #{why}")
        nil
    end
  end

  # The pipeline a step's input is run on: the editor's, cut to the
  # enabled steps the walk visits before the step `key`, with the preview
  # exchange. `{:none, why}` without an exchange.
  defp step_input_pipeline(socket, sections, key) do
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

  # The message a step on `side` works on: an `answer` step runs on the
  # request (the Implementation makes the response before any upstream).
  defp side_atom("response"), do: :response
  defp side_atom(_request_answer_or_on_error), do: :request

  # The side `Plugins.allowed_in?/2` takes for a step on `side`.
  defp plugin_side("answer"), do: "request"
  defp plugin_side(side), do: side

  # Whether a plugin's settings take a `direction` the section gives
  # (`directional: true`).
  defp directional?(plugin_id) do
    case Plugins.fetch(plugin_id) do
      {:ok, plugin} -> Map.get(plugin.__plugin__(), :directional, false) == true
      :error -> false
    end
  end

  # The settings a step editor gets: a directional plugin's with its
  # section's side in `direction`.
  defp editor_settings(plugin_id, settings, section) do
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

  defp step_skipped(%{stored: %{settings: settings, skipped: skipped}, settings: settings}),
    do: skipped

  defp step_skipped(_step), do: []

  # The settings a step added from a picker starts with. A Script starts
  # with a script that returns its side's body as it is; the starter of its
  # input replaces it when there is one.
  defp initial_settings("request", _section, granted),
    do: RequestEditor.initial_settings(granted)

  defp initial_settings(id, section, _granted), do: initial_settings(id, section)

  defp initial_settings("rewrite", _section), do: %{"rewrites" => []}
  defp initial_settings("transform", _section), do: %{"actions" => []}
  defp initial_settings("map", _section), do: %{"fields" => []}

  defp initial_settings("script", section) do
    %{
      "language" => "lua",
      "mode" => "full_body",
      "source" => Starter.default_source(side_atom(section))
    }
  end

  defp initial_settings("respond", _section), do: %{"status" => 200}
  defp initial_settings("return", _section), do: %{"value" => ""}
  defp initial_settings("validate", _section), do: %{"schema" => %{"type" => "object"}}

  # A Store step starts as a get that works as it stands: a missing key
  # gives the empty default instead of failing the request.
  defp initial_settings("store", _section),
    do: %{"operation" => "get", "store" => "default", "key" => "${path}", "default" => ""}

  defp initial_settings(_id, _section), do: %{}

  # Whether a timeout interrupts a step of this plugin (`stoppable?/1`):
  # only then does the step show its Timeout field.
  defp stoppable?(plugin_id, settings, section) do
    with {:ok, plugin} <- Plugins.fetch(plugin_id),
         true <- Code.ensure_loaded?(plugin),
         true <- function_exported?(plugin, :stoppable?, 1) do
      opts =
        case plugin.init(editor_settings(plugin_id, settings, section)) do
          {:ok, opts} -> opts
          {:error, _messages} -> %{}
        end

      plugin.stoppable?(opts) == true
    else
      _ -> false
    end
  rescue
    error ->
      Logger.warning(
        "PipelinesLive.Editor: #{plugin_id}'s stoppable?/1 raised: #{Exception.message(error)}"
      )

      false
  end

  # A new pipeline's sections follow its host pattern while they are still
  # the default for the host before (`Flow.default_sections/1`):
  # `[Upstream]` on the forward proxy, `[Continue]` on a reverse site with
  # an upstream, an empty Implementation on an answer-only one
  # (`SiteUpstream.site/3`). Sections the user edited, or a saved
  # pipeline's, stay as they are. A pivot the user chose counts as edited
  # even though it is another host's default: a Continue put in place of the
  # forward proxy's Upstream is kept when the host is typed after it, not
  # swapped back. The site is kept either way, for the mode control's
  # Upstream.
  defp follow_host_default(socket, previous, changeset) do
    host = Ecto.Changeset.get_field(changeset, :host_pattern)

    if host == Ecto.Changeset.get_field(previous, :host_pattern) do
      socket
    else
      previous_site = socket.assigns.site
      site = SiteUpstream.site(socket.assigns.tenant_id, host)
      socket = assign(socket, :site, site)
      stored = stored_sections(socket.assigns.sections)

      if is_nil(socket.assigns.pipeline.id) and Flow.default?(stored) and
           stored == Flow.default_sections(previous_site) do
        defaults = Flow.default_sections(site)

        if defaults == stored,
          do: socket,
          else: put_sections(socket, EditorTree.from_pipeline(defaults))
      else
        socket
      end
    end
  end

  # Where the pipeline's requests come in, for the mode control
  # (`SiteUpstream.site/3`): read when the editor opens and when the host
  # pattern changes.
  defp read_site(tenant_id, pipeline) do
    SiteUpstream.site(tenant_id, Map.get(pipeline, :host_pattern))
  end

  # The tree as save writes it, without the ids save gives.
  defp stored_sections(sections), do: EditorTree.to_stored(sections, &strip_direction/2)

  # Each node's step id (typed, or the one save gives it) and path.
  defp node_info(sections, previous),
    do: EditorTree.info(sections, stored_sections(sections), previous)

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

  # The description of each step by its effective step id, for the
  # preview's step lists (`PipelineExecutionComponents.step_outcomes/1`).
  defp step_descriptions(sections, previous) do
    info = node_info(sections, previous)

    sections
    |> EditorTree.walk()
    |> Enum.reduce(%{}, fn {node, _list, _index}, acc ->
      description = String.trim(Map.get(node, :description) || "")

      case Map.get(info, node.key) do
        %{id: id} when is_binary(id) and description != "" -> Map.put_new(acc, id, description)
        _without -> acc
      end
    end)
  end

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

  # Where this client is: the field (or node) with the focus.
  # The page's user has seen what an agent changed there
  # (`EditingFeedback.collab/6`): the mark goes until a newer change. The
  # keys come joined by "|" from the mark's Seen, as a list from the
  # EditingFocus hook (the ones this browser saw on an earlier visit).
  defp editor_event("editing_mark_seen", %{"keys" => keys}, socket) when is_binary(keys),
    do: {:noreply, EditingFeedback.seen(socket, String.split(keys, "|", trim: true))}

  defp editor_event("editing_mark_seen", %{"keys" => keys}, socket) when is_list(keys),
    do: {:noreply, EditingFeedback.seen(socket, keys)}

  defp editor_event("editing_mark_seen", params, socket) do
    Logger.warning("Editor ignored a malformed editing_mark_seen: #{inspect(params)}")
    {:noreply, socket}
  end

  # A mark's before and after, open or closed (one at a time).
  defp editor_event("editing_mark_open", %{"key" => key}, socket) when is_binary(key) do
    open = if socket.assigns[:editing_mark_open] == key, do: nil, else: key
    {:noreply, assign(socket, :editing_mark_open, open)}
  end

  defp editor_event("editing_focus", %{"node" => node} = params, socket) when is_binary(node),
    do: {:noreply, move_focus(socket, node, field_param(params["field"]))}

  defp editor_event("editing_focus", params, socket) do
    Logger.warning("PipelinesLive.Editor ignored editing_focus: #{inspect(params)}")
    {:noreply, socket}
  end

  defp editor_event("editing_blur", _params, socket), do: {:noreply, move_focus(socket, nil, nil)}

  # This client's mouse pointer or text caret, for the others to see.
  defp editor_event("editing_cursor", params, socket) do
    with %{editing: %{pid: pid, client_id: client_id}} <- socket.assigns,
         {:ok, kind, position} <- cursor_params(params) do
      Session.cursor(pid, client_id, kind, position)
    else
      {:error, reason} ->
        Logger.warning(
          "PipelinesLive.Editor ignored editing_cursor (#{reason}): #{inspect(params, limit: 20)}"
        )

      # Not in a session (it could not be joined): nobody to tell.
      _no_session ->
        :ok
    end

    {:noreply, socket}
  end

  # *Start editing*, once nobody else edits: the watcher joins as an
  # editor, then leaves as a watcher.
  defp editor_event(
         "editing_start_editing",
         _params,
         %{assigns: %{editing: %{} = editing, editing_watching: [_ | _], read_only_access: false}} =
           socket
       ) do
    user = socket.assigns.current_user

    case session_call(fn -> Session.join(editing.pid, user, mode: :edit) end) do
      {:ok, client_id, snapshot} ->
        session_call(fn -> Session.leave(editing.pid, editing.client_id) end)

        {:noreply,
         socket
         |> assign(:editing, %{
           editing
           | client_id: client_id,
             doc: snapshot.document,
             rev: snapshot.rev
         })
         |> assign(:editing_watching, nil)
         |> assign(:editing_focus, nil)
         |> put_read_only()
         |> assign_snapshot_state(snapshot)
         |> show_document(snapshot.document)}

      {:error, {:editor_cap, names}} ->
        Logger.warning(
          "PipelinesLive.Editor: start editing refused, #{Enum.join(names, ", ")} edits"
        )

        {:noreply,
         socket
         |> assign(:editing_watching, names)
         |> assign(:editing_can_start, false)}

      {:error, reason} ->
        Logger.warning("PipelinesLive.Editor: start editing refused: #{inspect(reason)}")
        {:noreply, socket}
    end
  end

  defp editor_event("editing_start_editing", _params, socket) do
    Logger.warning("PipelinesLive.Editor ignored editing_start_editing: not watching")
    {:noreply, socket}
  end

  # The first click on *Take theirs* or *Overwrite* only asks: the
  # callout's button row turns into a sentence and a Yes/Cancel pair. An
  # in-page question, not `data-confirm`: a browser that suppresses
  # dialogs answers `window.confirm` with false at once, and every click
  # would be cancelled.
  defp editor_event("editing_confirm_resolve", %{"choice" => choice}, socket)
       when choice in ["take_theirs", "overwrite"] do
    {:noreply, assign(socket, :editing_confirm, String.to_existing_atom(choice))}
  end

  defp editor_event("editing_confirm_resolve", %{"choice" => "cancel"}, socket),
    do: {:noreply, assign(socket, :editing_confirm, nil)}

  defp editor_event("editing_confirm_resolve", params, socket) do
    Logger.warning("PipelinesLive.Editor ignored editing_confirm_resolve: #{inspect(params)}")
    {:noreply, socket}
  end

  # *Discard draft*: the first click asks on the draft note's own line,
  # in the page (not `data-confirm`, which a browser that suppresses
  # dialogs cancels at once).
  defp editor_event("editing_discard_ask", _params, socket),
    do: {:noreply, assign(socket, :editing_discard_confirm, true)}

  defp editor_event("editing_discard_cancel", _params, socket),
    do: {:noreply, assign(socket, :editing_discard_confirm, false)}

  # A saved pipeline's draft goes back to the stored pipeline: every client
  # gets `{:resync, snapshot}`, this one too. A new pipeline's draft is
  # deleted and its session stops: the editor closes. *Discard and close*,
  # in the page's close warning (which is its confirmation), discards the
  # same way and closes either way.
  defp editor_event(event, _params, %{assigns: %{editing: %{} = editing}} = socket)
       when event in ["editing_discard", "editing_discard_close"] do
    new? = editing.key |> elem(2) |> String.starts_with?("new:")
    close? = event == "editing_discard_close"
    socket = assign(socket, :editing_discard_confirm, false)

    case session_call(fn -> Session.discard(editing.pid, editing.client_id) end) do
      :ok when close? ->
        send(self(), {:pipeline_draft_discarded, "Unsaved changes discarded"})
        {:noreply, assign(socket, :editing, nil)}

      :ok when new? ->
        send(self(), {:pipeline_draft_discarded, "Draft discarded"})
        {:noreply, assign(socket, :editing, nil)}

      :ok ->
        {:noreply,
         socket
         |> assign(:step_errors, %{})
         |> assign(:form_error, nil)
         |> NotificationHelpers.notify_info("Unsaved changes discarded")}

      {:error, access} when access in [:denied, :unknown] ->
        {:noreply, refuse_write(socket, event, access)}

      {:error, reason} ->
        Logger.error("PipelinesLive.Editor: discarding the draft failed: #{inspect(reason)}")

        {:noreply,
         socket
         |> assign(:form_error, "The draft was not discarded: try again.")
         |> NotificationHelpers.notify_error("The draft was not discarded")}
    end
  end

  defp editor_event(event, _params, socket)
       when event in ["editing_discard", "editing_discard_close"] do
    Logger.warning("PipelinesLive.Editor ignored #{event}: not in an editing session")
    {:noreply, socket}
  end

  # The stored pipeline changed outside the session: *Take theirs* drops
  # the unsaved edits for it, *Overwrite* saves them over it.
  defp editor_event(
         "editing_take_theirs",
         _params,
         %{assigns: %{editing: %{} = editing}} = socket
       ) do
    case Session.resolve_divergence(editing.pid, editing.client_id, :take_theirs) do
      {:ok, snapshot} ->
        {:noreply,
         socket
         |> assign(:editing, %{editing | doc: snapshot.document, rev: snapshot.rev})
         |> assign_snapshot_state(snapshot)
         |> show_document(snapshot.document)
         |> assign(:step_errors, %{})
         |> refresh_preview()}

      {:error, reason} ->
        Logger.error("PipelinesLive.Editor: take theirs failed: #{inspect(reason)}")

        {:noreply,
         assign(socket, :form_error, "The stored pipeline could not be loaded: try again.")}
    end
  end

  defp editor_event("editing_overwrite", _params, %{assigns: %{editing: %{} = editing}} = socket) do
    socket = sync_session(socket)

    case Session.resolve_divergence(editing.pid, editing.client_id, :overwrite) do
      {:ok, %{pipeline_id: id}} ->
        saved(socket, id, false)

      {:error, %Ash.Error.Invalid{} = error} ->
        Logger.error("Failed to save pipeline over the stored one: #{inspect(error)}")
        {:noreply, assign_save_error(socket, error)}

      {:error, reason} ->
        Logger.error("PipelinesLive.Editor: overwrite failed: #{inspect(reason)}")
        {:noreply, assign(socket, :form_error, "The pipeline was not saved: #{inspect(reason)}")}
    end
  end

  defp editor_event("update_new_label", %{"field" => "key", "value" => value}, socket) do
    {:noreply, assign(socket, :new_label_key, value)}
  end

  defp editor_event("update_new_label", %{"field" => "value", "value" => value}, socket) do
    {:noreply, assign(socket, :new_label_value, value)}
  end

  defp editor_event("add_label", params, socket) do
    # Accept both the phx-click path (values tracked in assigns via
    # update_new_label) and a legacy form-submit payload, if any.
    key = params["key"] || socket.assigns.new_label_key || ""
    value = params["value"] || socket.assigns.new_label_value || ""
    trimmed_key = String.trim(key)

    if trimmed_key == "" do
      {:noreply, socket}
    else
      pipeline = socket.assigns.pipeline
      updated_labels = Map.put(pipeline.labels || %{}, trimmed_key, value)
      updated_pipeline = Map.put(pipeline, :labels, updated_labels)

      {:noreply,
       socket
       |> assign(:pipeline, updated_pipeline)
       |> assign(:new_label_key, "")
       |> assign(:new_label_value, "")}
    end
  end

  defp editor_event("remove_label", %{"key" => key}, socket) do
    pipeline = socket.assigns.pipeline
    updated_labels = Map.delete(pipeline.labels || %{}, key)
    updated_pipeline = Map.put(pipeline, :labels, updated_labels)

    {:noreply, assign(socket, :pipeline, updated_pipeline)}
  end

  defp editor_event("update_label_value", %{"key" => key, "value" => value}, socket) do
    pipeline = socket.assigns.pipeline
    updated_labels = Map.put(pipeline.labels || %{}, key, value)
    updated_pipeline = Map.put(pipeline, :labels, updated_labels)
    {:noreply, assign(socket, :pipeline, updated_pipeline)}
  end

  # ── declared parameters (spec 059 FR-008) ──────────────────────────────

  defp editor_event("add_parameter", _params, socket) do
    rows = Map.get(socket.assigns.pipeline, :parameters) || []

    if length(rows) >= Declarations.max() do
      Logger.warning(
        "PipelinesLive.Editor ignored add_parameter: #{Declarations.max()} declared already"
      )

      {:noreply, socket}
    else
      {:noreply, put_parameters(socket, rows ++ [new_parameter("")])}
    end
  end

  defp editor_event("remove_parameter", %{"index" => index}, socket) do
    rows = Map.get(socket.assigns.pipeline, :parameters) || []

    case parameter_index(index, rows) do
      {:ok, at} ->
        {:noreply, put_parameters(socket, List.delete_at(rows, at))}

      :error ->
        Logger.warning("PipelinesLive.Editor ignored remove_parameter #{inspect(index)}")
        {:noreply, socket}
    end
  end

  # "Declare from the steps": every input the steps read and the
  # declaration lacks, as an optional text parameter, to be completed.
  defp editor_event("declare_parameters", _params, socket) do
    sections = socket.assigns.sections
    rows = Map.get(socket.assigns.pipeline, :parameters) || []

    # On a wrapper, a name read only once the pipelines inside have
    # answered is one they fill: an inner parameter.
    wrapper =
      if continue?(sections),
        do: sections |> stored_sections() |> CallInputs.read_after_continue_only(),
        else: []

    added =
      for name <- undeclared_reads(sections, rows) do
        if name in wrapper,
          do: Map.put(new_parameter(name), "kind", "inner"),
          else: new_parameter(name)
      end

    rows = Enum.take(rows ++ added, Declarations.max())
    {:noreply, put_parameters(socket, rows)}
  end

  defp editor_event("parameter_change", %{"parameters" => submitted}, socket)
       when is_map(submitted) do
    pipeline = socket.assigns.pipeline
    {:noreply, put_parameters(socket, put_submitted_parameters(pipeline, submitted).parameters)}
  end

  defp editor_event("parameter_change", params, socket) do
    Logger.warning(
      "PipelinesLive.Editor ignored a parameter change: #{inspect(Map.keys(params))}"
    )

    {:noreply, socket}
  end

  # ── declared context (spec 063 FR-020) ─────────────────────────────────

  defp editor_event("add_context", _params, socket) do
    rows = Map.get(socket.assigns.pipeline, :context) || []

    if length(rows) >= ContextDeclarations.max() do
      Logger.warning(
        "PipelinesLive.Editor ignored add_context: #{ContextDeclarations.max()} declared already"
      )

      {:noreply, socket}
    else
      {:noreply, put_context(socket, rows ++ [new_context("")])}
    end
  end

  defp editor_event("remove_context", %{"index" => index}, socket) do
    rows = Map.get(socket.assigns.pipeline, :context) || []

    case parameter_index(index, rows) do
      {:ok, at} ->
        {:noreply, put_context(socket, List.delete_at(rows, at))}

      :error ->
        Logger.warning("PipelinesLive.Editor ignored remove_context #{inspect(index)}")
        {:noreply, socket}
    end
  end

  defp editor_event("context_change", %{"context" => submitted}, socket)
       when is_map(submitted) do
    pipeline = socket.assigns.pipeline
    {:noreply, put_context(socket, put_submitted_context(pipeline, submitted).context)}
  end

  defp editor_event("context_change", params, socket) do
    Logger.warning("PipelinesLive.Editor ignored a context change: #{inspect(Map.keys(params))}")
    {:noreply, socket}
  end

  defp editor_event("validate", %{"pipeline" => pipeline_params} = params, socket) do
    # Merge the current conditions with params
    pipeline = socket.assigns.pipeline

    # Only the field the user changed, on top of the ones typed before: the
    # form posts every field, and one another client changed while it had
    # the focus here still holds the old text (`EditingPostedFields`).
    typed =
      socket.assigns.form_params
      |> Map.merge(EditingPostedFields.take(pipeline_params, :change, target: params["_target"]))
      |> Map.delete("conditions")

    updated_params = Map.put(typed, "conditions", pipeline.conditions)

    changeset =
      pipeline
      |> build_changeset(updated_params)
      |> Map.put(:action, :validate)

    # DON'T update the pipeline in the socket - this causes Ash to not see changes
    # Only update the form to show validation errors. The typed params are
    # kept so a condition or label edit rebuilds the form with them
    # (`rebuild_form/2`) instead of the values the editor opened with.
    #
    # Of this form, the preview's result depends on the host pattern and the
    # deadline (`preview_form_fields/1`; the name it also takes only labels
    # the step contexts), so only a change to one of those re-runs it: a
    # keystroke in Name, Description or Priority ran the whole pipeline
    # against the exchange for a result that could not differ.
    previous = socket.assigns.form.source

    socket =
      socket
      |> assign(:form, to_form(changeset))
      |> assign(:form_params, typed)
      |> follow_host_default(previous, changeset)

    socket =
      if preview_form_fields(changeset) == preview_form_fields(previous),
        do: socket,
        else: refresh_preview(socket)

    {:noreply, socket}
  end

  # Fallback for validate events that don't have pipeline params
  # (e.g., when a condition dropdown changes)
  defp editor_event("validate", _params, socket) do
    {:noreply, socket}
  end

  # The host field's two choices. "Any host" stores `*`, which
  # `HostPattern` reads as any host, and keeps what was typed so
  # "Specific hosts" can put it back; the field never shows the `*`.
  defp editor_event("set_host_mode", %{"mode" => mode}, socket) when mode in ["any", "pattern"] do
    current = Ecto.Changeset.get_field(socket.assigns.form.source, :host_pattern)

    {host_pattern, socket} =
      case mode do
        "any" ->
          draft = if any_host_pattern?(current), do: nil, else: current
          {"*", assign(socket, :host_pattern_draft, draft)}

        "pattern" ->
          draft =
            if any_host_pattern?(current), do: socket.assigns[:host_pattern_draft], else: current

          {draft || "", socket}
      end

    form_params = Map.put(socket.assigns.form_params, "host_pattern", host_pattern)
    previous = socket.assigns.form.source

    changeset =
      socket.assigns.pipeline
      |> build_changeset(form_params)
      |> Map.put(:action, :validate)

    {:noreply,
     socket
     |> assign(form: to_form(changeset), form_params: form_params)
     |> follow_host_default(previous, changeset)
     |> refresh_preview()}
  end

  defp editor_event("save", %{"pipeline" => pipeline_params} = params, socket) do
    # The role is read again: the editor can have been open since before the
    # user's role changed.
    case PipelineWriteAccess.check(socket.assigns.current_user, socket.assigns.tenant_id) do
      :granted ->
        # A parameter typed just before Save may not have arrived as its
        # own change yet; the submitted form carries it.
        pipeline =
          socket.assigns.pipeline
          |> put_submitted_parameters(Map.get(params, "parameters"))
          |> put_submitted_context(Map.get(params, "context"))

        socket = assign(socket, :pipeline, pipeline)

        # A step id, description or timeout typed just before Save may not
        # have arrived as its own change yet; the submitted form carries it.
        sections =
          socket.assigns.sections
          |> with_typed(:step_id, submitted(params, "step_id"))
          |> with_typed(:description, submitted(params, "step_description"))
          |> with_typed(:timeout_ms, submitted(params, "step_timeout"))
          |> with_typed_parts(:errors, submitted(params, "catch_errors"))
          |> with_typed_cache(submitted(params, "cache_field"))

        stored =
          sections
          |> stored_sections()
          |> EditorTree.with_ids(previous_sections(socket.assigns))

        complete_params =
          pipeline_params
          |> Map.put("conditions", pipeline.conditions)
          |> Map.put("sections", stored)
          |> Map.put("labels", pipeline.labels || %{})
          |> Map.put("parameters", stored_parameters(Map.get(pipeline, :parameters)))
          |> Map.put("context", Map.get(pipeline, :context) || [])

        socket = assign(socket, :sections, sections)

        if socket.assigns.editing do
          # The submitted form is the last word on its fields: one typed
          # without a change event of its own is in it. Not on a field
          # another client set after this page last changed it, unless it
          # has the focus here (`EditingPostedFields`).
          posted =
            pipeline_params
            |> Map.delete("conditions")
            |> EditingPostedFields.take(:save,
              stale: socket.assigns[:editing_stale],
              focus: socket.assigns[:editing_focus]
            )

          form_params =
            socket.assigns.form_params
            |> Map.merge(posted)
            |> Map.update("enabled", nil, &checkbox/1)
            |> Map.update("continue", nil, &checkbox/1)
            |> Map.reject(fn {_key, value} -> is_nil(value) end)

          socket
          |> assign(:form, to_form(build_changeset(pipeline, form_params)))
          |> assign(:form_params, form_params)
          |> session_save(Map.get(params, "close") == "true")
        else
          save_pipeline(socket, pipeline.id, complete_params)
        end

      access ->
        {:noreply, refuse_write(socket, "save", access)}
    end
  end

  # An "Add step..." picker, named after its list (`add_step[<list key>]`):
  # a change event carries only the input's name and value. Only an
  # installed plugin this installation may use is added: the picker offers
  # no other, so anything else came from outside the page. Its last two
  # entries, `container:choice`, `container:try` and `container:cache`,
  # add a container.
  defp editor_event(
         "add_step",
         %{"_target" => ["add_step", list_key], "add_step" => picked},
         socket
       )
       when is_map(picked) do
    case Map.get(picked, list_key) do
      "container:" <> type when type in @container_types -> add_container(socket, list_key, type)
      id when is_binary(id) and id != "" -> add_step(socket, list_key, id)
      _none -> {:noreply, socket}
    end
  end

  defp editor_event("add_step", params, socket) do
    Logger.warning("PipelinesLive.Editor ignored add_step: #{inspect(params)}")
    {:noreply, socket}
  end

  # A container at the end of the list `list`; the picker's container
  # entries arrive as `add_step` above, this event stays for a caller that
  # names the type outright.
  defp editor_event("add_container", %{"type" => type, "list" => list_key}, socket)
       when type in @container_types,
       do: add_container(socket, list_key, type)

  defp editor_event("add_container", params, socket) do
    Logger.warning("PipelinesLive.Editor ignored add_container: #{inspect(params)}")
    {:noreply, socket}
  end

  # A section folds to its header (its count in place of its list); adding
  # a node to a folded section unfolds it, so the node is seen.
  # The Changes panel's *Show diff* of one item.
  defp editor_event("toggle_change_diff", %{"key" => key}, socket) when is_binary(key) do
    open = socket.assigns.editing_change_open

    open =
      if MapSet.member?(open, key), do: MapSet.delete(open, key), else: MapSet.put(open, key)

    {:noreply, assign(socket, :editing_change_open, open)}
  end

  defp editor_event("toggle_change_diff", params, socket) do
    Logger.warning("PipelinesLive.Editor ignored toggle_change_diff: #{inspect(params)}")
    {:noreply, socket}
  end

  # The Activity panel's *Show all* / *Show fewer*.
  defp editor_event("toggle_activity_all", _params, socket),
    do: {:noreply, update(socket, :editing_activity_all, &(not &1))}

  defp editor_event("toggle_section_collapsed", %{"name" => name}, socket)
       when name in ["before", "implementation", "after", "on_error"] do
    collapsed = socket.assigns.collapsed_sections

    collapsed =
      if MapSet.member?(collapsed, name),
        do: MapSet.delete(collapsed, name),
        else: MapSet.put(collapsed, name)

    {:noreply, assign(socket, :collapsed_sections, collapsed)}
  end

  defp editor_event("toggle_section_collapsed", params, socket) do
    Logger.warning("PipelinesLive.Editor ignored toggle_section_collapsed: #{inspect(params)}")
    {:noreply, socket}
  end

  # A node's Id, Description, On failure or Timeout field: the form's
  # change, `_target` naming the field (`step_id[<key>]`, …). Kept as
  # typed; save trims the id and description.
  defp editor_event("set_step_id", params, socket),
    do: set_node_field(socket, params, "step_id", :step_id)

  defp editor_event("set_step_description", params, socket),
    do: set_node_field(socket, params, "step_description", :description)

  defp editor_event("set_step_timeout", params, socket),
    do: set_node_field(socket, params, "step_timeout", :timeout_ms)

  defp editor_event("set_step_on_error", %{"_target" => ["step_on_error", key]} = params, socket) do
    case get_in(params, ["step_on_error", key]) do
      policy when policy in ["fail", "continue"] ->
        change_node(socket, key, "set_step_on_error", &Map.put(&1, :on_error, policy))

      other ->
        Logger.warning("PipelinesLive.Editor ignored an On failure of #{inspect(other)}")
        {:noreply, socket}
    end
  end

  defp editor_event("set_step_on_error", params, socket) do
    Logger.warning("PipelinesLive.Editor ignored set_step_on_error: #{inspect(params)}")
    {:noreply, socket}
  end

  # A node's Enabled switch, by the node's key (it stays with the node when
  # it moves).
  defp editor_event("toggle_step_enabled", %{"key" => key}, socket) do
    change_node(socket, key, "toggle_step_enabled", fn node ->
      Map.put(node, :enabled, Map.get(node, :enabled, true) == false)
    end)
  end

  # Collapsing is the editor's own state, on the node (`:collapsed`), so it
  # moves with the node; save never stores it.
  defp editor_event("toggle_step_collapsed", %{"key" => key}, socket) do
    case EditorTree.find(socket.assigns.sections, key) do
      {:ok, _node, _list, _index} ->
        sections =
          EditorTree.update_node(socket.assigns.sections, key, fn node ->
            Map.put(node, :collapsed, not Map.get(node, :collapsed, false))
          end)

        {:noreply, assign(socket, :sections, sections)}

      :error ->
        Logger.warning("PipelinesLive.Editor ignored toggle_step_collapsed #{inspect(key)}")
        {:noreply, socket}
    end
  end

  # Move up / move down, within the node's list.
  defp editor_event("move_node", %{"key" => key, "direction" => direction}, socket) do
    case EditorTree.shift(socket.assigns.sections, key, direction) do
      {:ok, sections} ->
        {:noreply, socket |> put_sections(sections) |> refresh_preview()}

      :error ->
        Logger.warning("PipelinesLive.Editor ignored move_node #{inspect(key)} #{direction}")
        {:noreply, socket}
    end
  end

  # A drop from the `SortableNodes` hook: the node `key` to `index` of the
  # list `list`, which may be another list, at any depth.
  defp editor_event("drop_node", %{"key" => key, "list" => list_key, "index" => index}, socket) do
    with {at, ""} <- Integer.parse(to_string(index)),
         {:ok, sections} <- EditorTree.move(socket.assigns.sections, key, list_key, at) do
      {:noreply, socket |> put_sections(sections) |> refresh_preview()}
    else
      {:error, reason} ->
        Logger.warning("PipelinesLive.Editor ignored drop_node #{inspect(key)}: #{reason}")
        {:noreply, socket}

      _not_a_number ->
        Logger.warning("PipelinesLive.Editor ignored drop_node at #{inspect(index)}")
        {:noreply, socket}
    end
  end

  defp editor_event("remove_node", %{"key" => key}, socket) do
    case EditorTree.find(socket.assigns.sections, key) do
      {:ok, _node, _list, _index} ->
        sections = EditorTree.remove(socket.assigns.sections, key)
        {:noreply, socket |> put_sections(sections) |> refresh_preview()}

      :error ->
        Logger.warning("PipelinesLive.Editor ignored remove_node #{inspect(key)}")
        {:noreply, socket}
    end
  end

  # The Upstream card's "Cache its response": the pivot Upstream wrapped
  # in a new cache, the response cache, where it stands (Implementation or
  # the Try around it). The generic picker still refuses a container next
  # to the pivot (`add_container/3`).
  defp editor_event("cache_upstream", _params, socket) do
    case EditorTree.cache_pivot_upstream(socket.assigns.sections) do
      {:ok, sections, cache} ->
        {:noreply,
         socket
         |> put_sections(sections)
         |> unfold_section("implementation")
         |> scroll_to_node(cache)
         |> refresh_preview()}

      :error ->
        Logger.warning(
          "PipelinesLive.Editor ignored cache_upstream: the pivot is not a bare Upstream step"
        )

        {:noreply, socket}
    end
  end

  # The response cache's "Remove the cache": the bare Upstream again.
  defp editor_event("uncache_upstream", %{"key" => key}, socket) do
    case EditorTree.uncache_pivot_upstream(socket.assigns.sections, key) do
      {:ok, sections, upstream} ->
        {:noreply,
         socket
         |> put_sections(sections)
         |> scroll_to_node(upstream)
         |> refresh_preview()}

      :error ->
        Logger.warning(
          "PipelinesLive.Editor ignored uncache_upstream #{inspect(key)}: not the response cache"
        )

        {:noreply, socket}
    end
  end

  # A choice's branches and otherwise.
  defp editor_event("add_branch", %{"key" => key}, socket) do
    change_container(socket, key, :choice, "add_branch", fn choice ->
      %{choice | branches: choice.branches ++ [EditorTree.new_branch(nil)]}
    end)
  end

  # A branch's Id and Description fields (`branch_id[<branch key>]`,
  # `branch_description[<branch key>]`), kept as typed; save trims them.
  defp editor_event("set_branch_id", %{"_target" => ["branch_id", key]} = params, socket) do
    set_branch_field(socket, key, get_in(params, ["branch_id", key]), :step_id, "set_branch_id")
  end

  defp editor_event(
         "set_branch_description",
         %{"_target" => ["branch_description", key]} = params,
         socket
       ) do
    set_branch_field(
      socket,
      key,
      get_in(params, ["branch_description", key]),
      :description,
      "set_branch_description"
    )
  end

  defp editor_event("set_branch_id", params, socket),
    do: ignore_part(socket, "set_branch_id", params)

  defp editor_event("set_branch_description", params, socket),
    do: ignore_part(socket, "set_branch_description", params)

  # A branch or catch folds to its header row (editor state on the part,
  # `:collapsed`, never saved).
  defp editor_event("toggle_part_collapsed", %{"key" => key}, socket) do
    change_part(socket, key, "toggle_part_collapsed", fn part ->
      Map.put(part, :collapsed, not Map.get(part, :collapsed, false))
    end)
  end

  defp editor_event("remove_branch", %{"key" => key, "branch" => branch_key}, socket) do
    change_container(socket, key, :choice, "remove_branch", fn choice ->
      %{choice | branches: Enum.reject(choice.branches, &(&1.key == branch_key))}
    end)
  end

  defp editor_event("add_otherwise", %{"key" => key}, socket) do
    change_container(socket, key, :choice, "add_otherwise", fn choice ->
      %{choice | otherwise: choice.otherwise || []}
    end)
  end

  defp editor_event("remove_otherwise", %{"key" => key}, socket) do
    change_container(socket, key, :choice, "remove_otherwise", &%{&1 | otherwise: nil})
  end

  # A try's catches.
  defp editor_event("add_catch", %{"key" => key}, socket) do
    change_container(socket, key, :try, "add_catch", fn node ->
      %{node | catches: node.catches ++ [EditorTree.new_catch()]}
    end)
  end

  defp editor_event("remove_catch", %{"key" => key, "catch" => catch_key}, socket) do
    change_container(socket, key, :try, "remove_catch", fn node ->
      %{node | catches: Enum.reject(node.catches, &(&1.key == catch_key))}
    end)
  end

  # A catch's Errors (`catch_errors[<catch key>]`, as typed) and Then
  # (`catch_then[<catch key>]`).
  defp editor_event("set_catch_errors", %{"_target" => ["catch_errors", key]} = params, socket) do
    case get_in(params, ["catch_errors", key]) do
      text when is_binary(text) ->
        change_part(socket, key, "set_catch_errors", &%{&1 | errors: text})

      _ ->
        ignore_part(socket, "set_catch_errors", params)
    end
  end

  defp editor_event("set_catch_then", %{"_target" => ["catch_then", key]} = params, socket) do
    case get_in(params, ["catch_then", key]) do
      then when then in ["continue", "propagate"] ->
        change_part(socket, key, "set_catch_then", &%{&1 | then: then})

      _ ->
        ignore_part(socket, "set_catch_then", params)
    end
  end

  defp editor_event(event, params, socket) when event in ["set_catch_errors", "set_catch_then"],
    do: ignore_part(socket, event, params)

  # A cache's settings (`cache_field[<cache key>][<field>]`), kept as
  # typed; `EditorTree` stores them as `set_cache` keeps them.
  defp editor_event(
         "set_cache_field",
         %{"_target" => ["cache_field", key, field]} = params,
         socket
       )
       when field in @cache_fields do
    case get_in(params, ["cache_field", key, field]) do
      text when is_binary(text) ->
        change_container(
          socket,
          key,
          :cache,
          "set_cache_field",
          &put_cache_field(&1, field, text)
        )

      _ ->
        ignore_part(socket, "set_cache_field", params)
    end
  end

  defp editor_event("set_cache_field", params, socket),
    do: ignore_part(socket, "set_cache_field", params)

  # A response cache's yes/no rule (`cache_rule[<cache key>][<rule>]`,
  # a hidden "false" before the checkbox's "true").
  defp editor_event("set_cache_rule", %{"_target" => ["cache_rule", key, rule]} = params, socket) do
    case get_in(params, ["cache_rule", key, rule]) do
      value when value in ["true", "false"] ->
        if rule in EditorTree.cache_rules(),
          do:
            change_container(
              socket,
              key,
              :cache,
              "set_cache_rule",
              &%{&1 | response: Map.put(&1.response, rule, value == "true")}
            ),
          else: ignore_part(socket, "set_cache_rule", params)

      _ ->
        ignore_part(socket, "set_cache_rule", params)
    end
  end

  defp editor_event("set_cache_rule", params, socket),
    do: ignore_part(socket, "set_cache_rule", params)

  # The match's condition picker.
  defp editor_event("add_condition", %{"condition_type" => condition_type}, socket)
       when condition_type != "" do
    pipeline = socket.assigns.pipeline
    conditions = list_to_map_for_ui(Map.get(pipeline, :conditions))
    new_key = EditorTree.new_key("cond_")

    new_conditions =
      Map.put(conditions, new_key, ConditionEditor.default_condition(condition_type))

    {:noreply, put_match_conditions(socket, new_conditions)}
  end

  defp editor_event("add_condition", _params, socket) do
    # Ignore when no selection
    {:noreply, socket}
  end

  # A branch's or catch's condition picker (`node_condition_type[<owner>]`).
  defp editor_event(
         "add_node_condition",
         %{"_target" => ["node_condition_type", owner], "node_condition_type" => picked},
         socket
       )
       when is_map(picked) do
    sections = socket.assigns.sections
    type = Map.get(picked, owner)
    allowed = ConditionEditor.node_types(side_of_part(sections, owner))

    cond do
      type in [nil, ""] ->
        {:noreply, socket}

      not Enum.any?(allowed, &(elem(&1, 1) == type)) ->
        Logger.warning("PipelinesLive.Editor refused a #{inspect(type)} condition here")
        {:noreply, socket}

      true ->
        condition = ConditionEditor.default_condition(type)

        change_part(socket, owner, "add_node_condition", fn part ->
          %{part | conditions: Map.put(part.conditions, EditorTree.new_key("cond_"), condition)}
        end)
    end
  end

  defp editor_event("add_node_condition", params, socket) do
    Logger.warning("PipelinesLive.Editor ignored add_node_condition: #{inspect(params)}")
    {:noreply, socket}
  end

  defp editor_event("remove_condition", %{"key" => key}, socket) do
    {:noreply, change_condition(socket, key, :remove)}
  end

  # The proxy user select names itself after its condition: a change event
  # carries the input's own name and value, not its phx-value-* attributes.
  defp editor_event("update_condition", %{"proxy_user_condition" => _} = params, socket) do
    {key, value} = ProxyUserCondition.changed(params)
    {:noreply, change_condition(socket, key, &Map.put(&1, "value", value))}
  end

  defp editor_event(
         "update_condition",
         %{"key" => key, "field" => field, "value" => value},
         socket
       ) do
    {:noreply, change_condition(socket, key, &Map.put(&1, field, value))}
  end

  defp editor_event("update_condition", params, socket) do
    Logger.debug("Ignoring update_condition event: #{inspect(params)}")
    {:noreply, socket}
  end

  defp editor_event("update_condition_operator", params, socket) do
    case extract_operator_key_value(params) do
      {key, value} when is_binary(key) and is_binary(value) ->
        {:noreply, change_condition(socket, key, &Map.put(&1, "operator", value))}

      _ ->
        {:noreply, socket}
    end
  end

  # A field of a variable, response status, response header or error condition
  # (`condition[<key>][<field>]`).
  defp editor_event(
         "update_condition_field",
         %{"_target" => ["condition", key, field]} = params,
         socket
       )
       when field in ["name", "path", "operator", "value", "key", "id", "output"] do
    case get_in(params, ["condition", key, field]) do
      # A `step` condition's step picked anew: its output and key were the
      # old step's, so they are picked again; a new output drops the key.
      value when is_binary(value) and field in ["id", "output"] ->
        {:noreply,
         change_condition(socket, key, fn condition ->
           cond do
             Map.get(condition, field) == value ->
               condition

             field == "id" ->
               condition |> Map.merge(%{"id" => value, "output" => ""}) |> Map.delete("key")

             true ->
               condition |> Map.put("output", value) |> Map.delete("key")
           end
         end)}

      value when is_binary(value) ->
        {:noreply, change_condition(socket, key, &Map.put(&1, field, value))}

      _ ->
        Logger.warning("PipelinesLive.Editor ignored update_condition_field: #{inspect(params)}")
        {:noreply, socket}
    end
  end

  defp editor_event("update_condition_field", params, socket) do
    Logger.warning("PipelinesLive.Editor ignored update_condition_field: #{inspect(params)}")
    {:noreply, socket}
  end

  # Run: sends the step's call for real and keeps its output on the saved
  # pipeline (`ApiActions.run_step/2`, which refuses a user who may not
  # edit the pipeline before anything is sent). The call can take up to
  # the step's timeout, so it runs in a task; the button shows it running.
  defp editor_event("run_step", %{"step-id" => step_id}, socket) when is_binary(step_id) do
    cond do
      socket.assigns.running ->
        Logger.info(
          "PipelinesLive.Editor ignored run_step #{step_id}: step " <>
            "#{socket.assigns.running} of #{pipeline_label(socket)} is running"
        )

        {:noreply, socket}

      unsaved_call?(socket.assigns, step_id) ->
        %{current_user: user, tenant_id: tenant_id} = socket.assigns

        arguments = %{
          exchange_id: socket.assigns.preview_exchange_id,
          pipeline: preview_pipeline(socket)
        }

        {:noreply,
         socket
         |> assign(:running, step_id)
         |> assign(:run_error, nil)
         |> start_async(:call_upstream, fn ->
           ApiActions.call_upstream(arguments, %{actor: user, tenant: tenant_id})
         end)}

      not can_run?(socket.assigns) ->
        Logger.warning(
          "PipelinesLive.Editor refused run_step #{step_id} of #{pipeline_label(socket)}: " <>
            "the pipeline is not saved or has no exchange to preview against"
        )

        {:noreply, assign(socket, :run_error, %{step_id: step_id, message: run_needs()})}

      true ->
        %{current_user: user, tenant_id: tenant_id} = socket.assigns
        arguments = run_arguments(socket, step_id)

        {:noreply,
         socket
         |> assign(:running, step_id)
         |> assign(:run_error, nil)
         |> start_async(:run_step, fn ->
           ApiActions.run_step(arguments, %{actor: user, tenant: tenant_id})
         end)}
    end
  end

  # An unsaved pipeline's call is only held here: forgetting drops it.
  defp editor_event("forget_step_output", %{"step-id" => step_id}, socket)
       when is_binary(step_id) and is_nil(socket.assigns.pipeline.id) do
    {:noreply,
     socket
     |> assign(:run_error, nil)
     |> assign(:unsaved_outputs, Map.delete(socket.assigns.unsaved_outputs, step_id))
     |> reload_step_outputs()}
  end

  defp editor_event("forget_step_output", %{"step-id" => step_id}, socket)
       when is_binary(step_id) do
    %{current_user: user, tenant_id: tenant_id, pipeline: pipeline} = socket.assigns

    case ApiActions.forget_step_output(
           %{pipeline_id: pipeline.id, step_id: step_id},
           %{actor: user, tenant: tenant_id}
         ) do
      {:ok, _forgotten} ->
        {:noreply, socket |> assign(:run_error, nil) |> reload_step_outputs()}

      {:error, error} ->
        {:noreply, run_step_failed(socket, step_id, "forget the output of", error)}
    end
  end

  defp editor_event("use_recorded_call", %{"step-id" => step_id}, socket)
       when is_binary(step_id) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    case ApiActions.use_recorded_call(run_arguments(socket, step_id), %{
           actor: user,
           tenant: tenant_id
         }) do
      {:ok, _shown} ->
        {:noreply, socket |> assign(:run_error, nil) |> reload_step_outputs()}

      {:error, error} ->
        {:noreply, run_step_failed(socket, step_id, "use the recorded call of", error)}
    end
  end

  defp editor_event(event, params, socket)
       when event in ["run_step", "forget_step_output", "use_recorded_call"] do
    Logger.warning("PipelinesLive.Editor ignored #{event}: #{inspect(params)}")
    {:noreply, socket}
  end

  defp editor_event("toggle_history", _params, socket) do
    {:noreply, assign(socket, :show_history, !socket.assigns.show_history)}
  end

  # Refresh: reads the exchange again (it may have been deleted since the
  # editor opened) and re-runs the preview. With "Last match" selected it
  # first looks for the last match again, so the preview moves to a newer
  # one.
  # The preview's sampling controls (`PreviewPanel.sampling_controls/1`):
  # this editor session's, read-only editors included, since nothing is
  # written.
  defp editor_event("preview_sampling", %{"sampling" => params}, socket) when is_map(params) do
    sampling = put_sampling(socket.assigns.preview_sampling, params)

    {:noreply,
     socket
     |> assign(:preview_sampling, sampling)
     |> assign_json_paths()
     |> refresh_preview()}
  end

  # One run on the whole response body; the next change samples again.
  defp editor_event("preview_full_body", _params, socket) do
    {:noreply, refresh_preview(socket, true)}
  end

  # A value typed over a recorded input (`PreviewPanel.inputs/1`): kept
  # when it differs from the recorded text, and the preview runs again.
  defp editor_event("preview_inputs_change", %{"inputs" => params}, socket) do
    inputs = socket.assigns.preview_inputs

    edits =
      Map.new([:start, :inner], fn group ->
        recorded = Map.new(Map.fetch!(inputs, group), &{&1.name, PreviewInputs.text(&1.value)})
        typed = Map.get(params, Atom.to_string(group), %{})

        kept =
          for {name, text} <- typed,
              Map.has_key?(recorded, name),
              text != Map.fetch!(recorded, name),
              into: %{},
              do: {name, text}

        {group, kept}
      end)

    {:noreply,
     socket
     |> assign(:preview_input_edits, edits)
     |> put_parameter_edits(params)
     |> put_preview_context(params)
     |> refresh_preview()}
  end

  defp editor_event("preview_inputs_change", _params, socket), do: {:noreply, socket}

  defp editor_event("preview_inputs_reset", _params, socket) do
    {:noreply,
     socket
     |> assign(:preview_input_edits, @no_input_edits)
     |> assign(:preview_parameter_edits, %{})
     |> assign(:preview_context, nil)
     |> refresh_preview()}
  end

  # The preview's Context group (spec 063): a row more, or one less.
  defp editor_event("preview_context_add", _params, socket) do
    rows = preview_context_rows(socket.assigns) ++ [%{"name" => "", "value" => ""}]
    {:noreply, socket |> assign(:preview_context, rows) |> refresh_preview()}
  end

  defp editor_event("preview_context_remove", %{"index" => index}, socket) do
    rows = preview_context_rows(socket.assigns)

    case parameter_index(index, rows) do
      {:ok, at} ->
        {:noreply,
         socket |> assign(:preview_context, List.delete_at(rows, at)) |> refresh_preview()}

      :error ->
        Logger.warning("PipelinesLive.Editor ignored preview_context_remove #{inspect(index)}")
        {:noreply, socket}
    end
  end

  defp editor_event("run_preview", _params, socket) do
    case socket.assigns.preview_kind do
      nil ->
        Logger.warning("PipelinesLive.Editor ignored run_preview: no exchange to preview against")
        {:noreply, socket}

      kind ->
        socket =
          if kind == :last,
            do: assign(socket, :last_match, fetch_last_match(socket)),
            else: socket

        {:noreply,
         socket
         |> assign_preview_target()
         |> assign(:preview_exchange, nil)
         |> refresh_preview()}
    end
  end

  # The preview selector. The choice goes into the URL through the page,
  # which hands it back as `preview_choice`.
  defp editor_event("set_preview_source", %{"source" => choice}, socket)
       when choice in ["opened", "source", "last"] do
    send(self(), {:pipeline_editor_preview, choice})
    {:noreply, socket}
  end

  defp editor_event("set_preview_source", params, socket) do
    Logger.warning("PipelinesLive.Editor ignored a preview choice: #{inspect(params)}")
    {:noreply, socket}
  end

  # The Linked Exchange box, as the Mock/Spy editor's: the pasted id, then
  # Update links it once it names an exchange the user can read in the
  # tenant; Clear removes the link. Both change the editor's state; Save
  # writes it.
  defp editor_event("set_exchange_id_input", %{"exchange_id" => exchange_id}, socket) do
    {:noreply, assign(socket, :exchange_id_input, exchange_id)}
  end

  # Update, or Enter in the box (its own form's submit, which carries the
  # input's value).
  defp editor_event("update_exchange_link", params, socket) do
    typed = Map.get(params, "exchange_id", socket.assigns.exchange_id_input)

    case String.trim(typed || "") do
      "" -> {:noreply, socket}
      exchange_id -> {:noreply, link_exchange(socket, exchange_id)}
    end
  end

  # The refresh button after "Last matched …" in the header: reads the last
  # match again. The header, the selector's Last match and Link to last
  # match follow; a preview on the last match runs again against it (as
  # Refresh does), any other preview stays where it is.
  defp editor_event("refresh_last_match", _params, %{assigns: %{pipeline: %{id: nil}}} = socket) do
    Logger.warning("PipelinesLive.Editor ignored refresh_last_match: the pipeline is not saved")
    {:noreply, socket}
  end

  defp editor_event("refresh_last_match", _params, socket) do
    before = last_match_exchange_id(socket.assigns.last_match)
    last_match = fetch_last_match(socket)

    Logger.info(
      "PipelinesLive.Editor refreshed the last match of #{pipeline_label(socket)}: " <>
        "exchange #{inspect(before)} -> #{inspect(last_match_exchange_id(last_match))}"
    )

    socket =
      socket
      |> assign(:last_match, last_match)
      |> assign_preview_target()

    socket =
      if socket.assigns.preview_kind == :last,
        do: socket |> assign(:preview_exchange, nil) |> refresh_preview(),
        else: socket

    {:noreply, socket}
  end

  defp editor_event("link_last_match", _params, socket) do
    case socket.assigns.last_match do
      {:ok, %{exchange_id: exchange_id}} when is_binary(exchange_id) ->
        {:noreply, link_exchange(socket, exchange_id)}

      other ->
        Logger.warning(
          "PipelinesLive.Editor ignored link_last_match: no last match (#{inspect(other)})"
        )

        {:noreply, socket}
    end
  end

  # "Link it" under the Linked Exchange box: links the exchange the editor
  # was opened from, as Update links a pasted id.
  defp editor_event("link_opened_exchange", _params, socket) do
    case opened_exchange_id(socket.assigns) do
      nil ->
        Logger.warning(
          "PipelinesLive.Editor ignored link_opened_exchange: no opened exchange " <>
            "(#{inspect(socket.assigns.opened_exchange)})"
        )

        {:noreply, socket}

      exchange_id ->
        {:noreply, link_exchange(socket, exchange_id)}
    end
  end

  defp editor_event("clear_exchange_link", _params, socket) do
    Logger.info("PipelinesLive.Editor cleared the linked exchange of #{pipeline_label(socket)}")

    {:noreply,
     socket
     |> assign(:linked_exchange_id, nil)
     |> assign_preview_target()
     |> refresh_preview()}
  end

  defp link_exchange(socket, exchange_id) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    with {:ok, uuid} <- cast_exchange_id(exchange_id),
         {:ok, _exchange} <- readable_exchange(uuid, user, tenant_id) do
      Logger.info("PipelinesLive.Editor linked #{pipeline_label(socket)} to exchange #{uuid}")

      socket
      |> assign(:linked_exchange_id, uuid)
      |> assign(:exchange_id_input, "")
      |> assign_preview_target()
      |> refresh_preview()
    else
      {:error, message} ->
        push_event(socket, "notification", %{type: "error", message: message})
    end
  end

  defp cast_exchange_id(exchange_id) do
    case Ecto.UUID.cast(exchange_id) do
      {:ok, uuid} ->
        {:ok, uuid}

      :error ->
        Logger.warning("PipelinesLive.Editor: #{inspect(exchange_id)} is not an exchange id")
        {:error, "#{exchange_id} is not an exchange id"}
    end
  end

  defp readable_exchange(uuid, user, tenant_id) do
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

  defp pipeline_label(socket), do: "pipeline #{socket.assigns.pipeline.id || "(new)"}"

  # Re-runs the preview against the editor's current state, saved or not:
  # on open and after every change to the fields, the conditions or the
  # steps. The exchange is read on the first run only (`:preview_exchange`)
  # and kept until another is chosen or Refresh; the result is masked on
  # every run. Without an exchange to run against there is no preview.
  defp refresh_preview(socket, full? \\ false) do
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

  # The variables the steps read (`VarRefs.reads/1`), and those of them no
  # step of this pipeline (as the editor holds it) writes: a pipeline's
  # variables are its own (spec 063 S3, E8), so nothing else sets them.
  defp var_refs(assigns) do
    stored = stored_sections(assigns.sections)
    reads = VarRefs.reads(stored)
    known = stored |> VarRefs.writes() |> MapSet.new()

    %{reads: reads, unknown: Enum.reject(reads, &MapSet.member?(known, &1))}
  end

  # The inputs of the pipeline on the previewed exchange, read with it:
  # none for a pipeline not stored yet (no execution names it) or the copy
  # of a deleted exchange (its executions went with it).
  defp load_preview_inputs(_socket, _exchange_id, %DateTime{}), do: PreviewInputs.none()

  defp load_preview_inputs(socket, exchange_id, _copy_at) do
    %{pipeline: pipeline, form: form, current_user: user, tenant_id: tenant_id} = socket.assigns
    priority = Ecto.Changeset.get_field(form.source, :priority)
    PreviewInputs.load(exchange_id, pipeline.id, priority, user, tenant_id)
  end

  # The Parameters group's fields (`PreviewPanel.inputs/1`): a value kept
  # when it differs from the one the field started from, and "Run as a
  # call" as switched.
  defp put_parameter_edits(socket, params) do
    socket =
      case Map.get(params, "call") do
        %{} = typed ->
          started = Map.new(socket.assigns.preview_parameters, &{&1.name, field_text(&1)})

          edits =
            for {name, text} <- typed,
                is_binary(text),
                Map.has_key?(started, name),
                text != Map.fetch!(started, name),
                into: %{},
                do: {name, text}

          assign(socket, :preview_parameter_edits, edits)

        _none ->
          socket
      end

    case Map.get(params, "as_call") do
      nil -> socket
      value -> assign(socket, :preview_as_call, value == "true")
    end
  end

  # The fields of the preview of a pipeline another calls (spec 059
  # FR-009), read again when what they come from changed: the declaration
  # as the editor holds it, or, for a pipeline declaring nothing, the
  # inputs its steps read. The copy of a deleted exchange has no
  # executions: the declaration's defaults alone.
  defp sync_preview_parameters(socket, exchange_id) do
    pipeline = call_preview_pipeline(socket.assigns)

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

  # The pipeline as `PreviewInputs.load_parameters/4` reads it: its id, the
  # declaration as saved and the steps as stored.
  defp call_preview_pipeline(assigns) do
    stored = stored_sections(assigns.sections)

    Flow.keys()
    |> Map.new(&{&1, Map.get(stored, Atom.to_string(&1), [])})
    |> Map.put(:id, assigns.pipeline.id)
    |> Map.put(:parameters, stored_parameters(Map.get(assigns.pipeline, :parameters)))
  end

  # "Run as a call": as the user set it, else on when the pipeline
  # declares parameters (off when it only reads inputs).
  defp preview_as_call?(assigns) do
    case assigns.preview_as_call do
      nil -> (Map.get(assigns.pipeline, :parameters) || []) != []
      set -> set
    end
  end

  # The parameters' text as the fields show it: typed, else the value
  # they started from (`PreviewInputs.text/1`), "" for none.
  defp parameter_text(field, edits) do
    Map.get_lazy(edits, field.name, fn -> field_text(field) end)
  end

  defp field_text(%{value: nil}), do: ""
  defp field_text(%{value: value}), do: PreviewInputs.text(value)

  # What a caller passes (`Preview`'s `:inputs` `call`): the fields that
  # have a value, as the text typed; binding converts them. None while
  # "Run as a call" is off or the pipeline cannot be called.
  defp preview_call(assigns) do
    fields = assigns.preview_parameters

    if fields != [] and preview_as_call?(assigns) do
      fields
      |> Enum.map(&{&1.name, parameter_text(&1, assigns.preview_parameter_edits)})
      |> Enum.reject(fn {_name, text} -> text == "" end)
      |> Map.new()
    end
  end

  # The options a preview run takes: the sample, the inputs and the
  # pipelines outside this one, whose response side runs after its own
  # (`Preview`'s `:outer`, `PreviewInputs`' `outer`).
  defp preview_opts(socket) do
    [
      sample: sample_opts(socket),
      inputs: preview_input_values(socket),
      outer: Map.get(socket.assigns.preview_inputs, :outer, []),
      marks: Map.get(socket.assigns.preview_inputs, :marks, %{})
    ]
  end

  # What the preview runs with (`Preview`'s `:inputs`): the recorded values
  # with the ones typed over them that read back (`PreviewInputs.parse/2`),
  # and a caller's values for a pipeline previewed as a call.
  defp preview_input_values(socket) do
    values = recorded_input_values(socket)

    values =
      case preview_context_values(socket.assigns) do
        context when map_size(context) == 0 -> values
        context -> Map.put(values, :context, context)
      end

    case preview_call(socket.assigns) do
      nil -> values
      call -> Map.put(values, :call, call)
    end
  end

  # The Context group's rows as posted (`inputs[context][<index>][name |
  # value]`), in their order; the group's fields are all in the form, so
  # a change event carries every row.
  defp put_preview_context(socket, %{"context" => %{} = submitted}) do
    rows =
      submitted
      |> Enum.flat_map(fn {index, fields} ->
        case {Integer.parse(to_string(index)), fields} do
          {{at, ""}, %{} = fields} ->
            row = %{
              "name" => posted_text(fields["name"]),
              "value" => posted_text(fields["value"])
            }

            [{at, row}]

          _other ->
            Logger.warning(
              "PipelinesLive.Editor ignored preview context fields #{inspect(index)}"
            )

            []
        end
      end)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(&elem(&1, 1))

    assign(socket, :preview_context, rows)
  end

  defp put_preview_context(socket, _params), do: socket

  defp posted_text(value) when is_binary(value), do: value
  defp posted_text(_value), do: ""

  # The Context group's rows: as the user left them, else the names the
  # wrappers around this pipeline declare and the names its steps read,
  # less those it declares itself, each with its recorded value.
  defp preview_context_rows(%{preview_context: rows}) when is_list(rows), do: rows

  defp preview_context_rows(assigns) do
    recorded = recorded_context(assigns)

    for name <- preview_context_names(assigns),
        do: %{"name" => name, "value" => Map.get(recorded, name, "")}
  end

  defp preview_context_names(assigns) do
    stored = stored_sections(assigns.sections)
    own = context_names(Map.get(assigns.pipeline, :context) || [])

    wrapper_names =
      assigns
      |> preview_context_wrappers(stored)
      |> Enum.flat_map(& &1.context)

    (wrapper_names ++ ContextRefs.reads(stored))
    |> Enum.uniq()
    |> Enum.reject(&(&1 in own))
  end

  defp preview_context_wrappers(assigns, stored) do
    subject = nesting_subject(assigns.pipeline, stored, assigns.form)
    Nesting.wrappers(subject, Map.get(assigns, :nesting_pipelines) || [])
  end

  # The context the outer pipelines wrote on the previewed exchange, as
  # recorded (`PreviewInputs`' `way_in`, each step's `context`): a value
  # recorded whole, not redacted and shown to the viewer unmasked, as
  # text; any other is left out (its row starts empty).
  defp recorded_context(assigns) do
    way_in = Map.get(assigns.preview_inputs, :way_in, [])

    written =
      for pipeline <- way_in,
          step <- Map.get(pipeline, :steps, []),
          is_map(step),
          context = Map.get(step, :context) || Map.get(step, "context"),
          is_map(context),
          {name, value} <- context,
          into: %{},
          do: {to_string(name), value}

    if written == %{} do
      %{}
    else
      scope = MaskingAccess.scope(assigns.current_user, assigns.tenant_id)
      shown = StepVars.shown(written, assigns.tenant_id, scope)

      for {name, value} <- written,
          not match?(%{"$cut" => true}, value),
          not redacted_name?(name, assigns.tenant_id),
          text = PreviewInputs.text(value),
          Map.get(shown, name) == text,
          into: %{},
          do: {name, text}
    end
  end

  defp redacted_name?(name, tenant_id) do
    probe = %{name => "probe"}
    ReactiveProxy.DataRedactor.redact_headers(probe, tenant_id) != probe
  end

  # What the preview runs with as `inputs.context` (name => value): the
  # rows with a valid name and a value, each converted to the type the
  # wrapper declaring it gives it (as typed when it does not convert).
  defp preview_context_values(assigns) do
    rows = preview_context_rows(assigns)

    if rows == [] do
      %{}
    else
      stored = stored_sections(assigns.sections)

      declared =
        assigns
        |> preview_context_wrappers(stored)
        |> Enum.flat_map(&(Map.get(&1.pipeline, :context) || []))

      for %{"name" => name, "value" => value} <- rows,
          name = String.trim(name),
          CallInputs.name?(name),
          value != "",
          into: %{},
          do: {name, preview_context_value(value, ContextDeclarations.type_of(declared, name))}
    end
  end

  defp preview_context_value(text, nil), do: text

  defp preview_context_value(text, type) do
    case ContextDeclarations.convert(text, type) do
      {:ok, value} -> value
      :error -> text
    end
  end

  # The Context group as the preview panel lists it (`PreviewPanel.inputs/1`):
  # nil while there is nothing to fill (no row, and no wrapper declares a
  # name nor do the steps read one).
  defp preview_context_group(assigns) do
    rows = preview_context_rows(assigns)

    if rows == [] and (is_nil(assigns.preview_context) or preview_context_names(assigns) == []),
      do: nil,
      else: %{
        rows: Enum.map(rows, &%{name: &1["name"], value: &1["value"]}),
        edited?: not is_nil(assigns.preview_context)
      }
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

  # The inputs as the preview panel lists them (`PreviewPanel.inputs/1`):
  # each with its text masked for the viewer, whether it can be typed over
  # (recorded whole and shown unmasked), the text typed and whether it
  # reads back.
  defp preview_input_rows(assigns) do
    %{preview_inputs: inputs, preview_input_edits: edits} = assigns
    scope = MaskingAccess.scope(assigns.current_user, assigns.tenant_id)
    # A recorded variable written from a response header is masked as that
    # header (`PreviewInputs`' `marks`), and so cannot be typed over.
    marks = Map.get(inputs, :marks, %{})

    rows =
      for group <- [:start, :inner], input <- Map.fetch!(inputs, group) do
        recorded_text = PreviewInputs.text(input.value)

        shown =
          input.name
          |> then(&StepVars.shown(%{&1 => input.value}, assigns.tenant_id, scope, marks))
          |> Map.fetch!(input.name)

        editable? = input.state == :ok and shown == recorded_text
        typed = get_in(edits, [group, input.name])

        %{
          group: group,
          name: input.name,
          state: input.state,
          editable?: editable?,
          masked?: input.state == :ok and not editable?,
          by: Map.get(input, :by),
          text: if(editable?, do: typed || recorded_text, else: shown),
          edited?: editable? and typed != nil,
          invalid?:
            editable? and typed != nil and PreviewInputs.parse(typed, input.value) == :error
        }
      end

    %{
      rows: rows,
      ran?: inputs.ran?,
      parameters: preview_parameter_rows(assigns),
      context: preview_context_group(assigns),
      recorded: recorded_output_rows(inputs, assigns.tenant_id, scope, marks),
      # The outer pipelines' recorded request side, and the scope its
      # variables and URLs are masked under (`step_outcomes/1`).
      way_in: Map.get(inputs, :way_in, []),
      scope: scope
    }
  end

  # What the exchange ended with on the recording (`PreviewInputs`'
  # `final`), as the Outputs block sets it beside the preview's: an inner
  # parameter's value by its own name, masked as a variable of that name
  # is (as `Preview.mask/2` masks the preview's).
  defp recorded_output_rows(inputs, tenant_id, scope, marks) do
    for input <- Map.get(inputs, :final, []) do
      outer? = Map.has_key?(input, :outer)
      name = if outer?, do: input.outer, else: input.name

      text =
        if name,
          do:
            %{name => input.value}
            |> StepVars.shown(tenant_id, scope, if(outer?, do: %{}, else: marks))
            |> Map.fetch!(name)

      %{kind: if(outer?, do: :outer, else: :var), name: name, state: input.state, text: text}
    end
  end

  # The Parameters group (`PreviewPanel.inputs/1`): nil for a pipeline
  # nothing can call (it declares nothing and its steps read no input).
  defp preview_parameter_rows(%{preview_parameters: []}), do: nil

  defp preview_parameter_rows(assigns) do
    edits = assigns.preview_parameter_edits

    rows =
      for field <- assigns.preview_parameters do
        field
        |> Map.take([:name, :required?, :type, :description, :source])
        |> Map.merge(%{
          text: parameter_text(field, edits),
          edited?: Map.has_key?(edits, field.name)
        })
      end

    %{as_call?: preview_as_call?(assigns), rows: rows}
  end

  # The step descriptions the preview shows.
  defp preview_descriptions(assigns), do: step_descriptions(assigns.sections, assigns.previous)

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

  # The sampling control as typed: a count or a size that is not a whole
  # one in range keeps the value before it. The size goes up to the
  # 16 MiB a call from the preview keeps.
  defp put_sampling(sampling, params) do
    %{
      enabled: Map.get(params, "enabled") == "true",
      max_items: whole(params["max_items"], 1, 10_000, sampling.max_items),
      max_kb: whole(params["max_kb"], 1, 16_384, sampling.max_kb)
    }
  end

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

  defp whole(value, min, max, fallback) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {n, ""} when n >= min and n <= max -> n
      _other -> fallback
    end
  end

  defp whole(_value, _min, _max, fallback), do: fallback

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

  # What the three run-step events hand `ApiActions`: the pipeline as
  # the editor holds it, so the step runs as it stands, saved or not, and
  # the preview's exchange. Against the copy of a linked exchange no longer
  # stored, no exchange id: `ApiActions` then takes the pipeline's linked
  # exchange, and its copy.
  defp run_arguments(socket, step_id) do
    %{
      pipeline_id: socket.assigns.pipeline.id,
      step_id: step_id,
      exchange_id:
        if(socket.assigns.preview_copy_at, do: nil, else: socket.assigns.preview_exchange_id),
      pipeline: preview_pipeline(socket)
    }
  end

  defp can_run?(assigns),
    do: is_binary(assigns.pipeline.id) and is_binary(assigns.preview_exchange_id)

  # The upstream of a pipeline not stored yet: called and held in the
  # editor until Create saves it. Other steps still need a saved pipeline.
  defp unsaved_call?(assigns, step_id),
    do:
      step_id == PreviewUpstream.key() and is_nil(assigns.pipeline.id) and
        is_binary(assigns.preview_exchange_id)

  defp run_needs,
    do:
      "Save the pipeline first: a step's run output is kept on the saved pipeline, " <>
        "and it needs an exchange to preview against."

  defp run_step_failed(socket, step_id, what, error) do
    Logger.error(
      "PipelinesLive.Editor: failed to #{what} step #{step_id} of #{pipeline_label(socket)}: " <>
        inspect(error)
    )

    assign(socket, :run_error, %{step_id: step_id, message: run_error_message(error)})
  end

  defp run_error_message(%Ash.Error.Forbidden{}),
    do: "Only someone who may edit this pipeline can run its steps or change their outputs."

  defp run_error_message(error), do: format_error(error)

  defp reload_step_outputs(socket) do
    socket
    |> assign(:step_outputs, read_step_outputs(socket.assigns.pipeline, %{}, socket))
    |> assign_json_paths()
    |> refresh_preview()
  end

  # The outputs the pipeline saved of its steps' runs
  # (`Pipelines.SavedStepOutputs`), a private attribute the page's read does not
  # select. A new pipeline has none.
  defp read_step_outputs(%{id: id}, assigns, socket) when is_binary(id) do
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
  defp read_step_outputs(_pipeline, _assigns, socket),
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

  # The pipeline `Preview.run/3` takes, from the editor's current state:
  # the host pattern and name as the form holds them (the last change
  # event), the conditions converted to the stored list as save converts
  # them, the sections in their stored form (`sections`, the editor's by
  # default) and the deadline. A timeout that is not a whole number yet is
  # left out (save refuses it by name).
  # The form fields the preview's result depends on; `validate` re-runs the
  # preview only when one of them changed.
  defp preview_form_fields(%Ecto.Changeset{} = changeset) do
    {Ecto.Changeset.get_field(changeset, :host_pattern),
     Ecto.Changeset.get_field(changeset, :deadline_ms),
     Ecto.Changeset.get_field(changeset, :body_max_bytes),
     Ecto.Changeset.get_field(changeset, :over_limit)}
  end

  defp preview_pipeline(socket, sections \\ nil) do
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

  # Logs the refusal and hands the message to the page, which owns the
  # notification.
  defp refuse_write(socket, event, access) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns
    PipelineWriteAccess.log_refusal("PipelinesLive.Editor #{event}", user, tenant_id, access)
    message = PipelineWriteAccess.refusal_message(access, "change pipelines")
    send(self(), {:pipeline_write_refused, message})
    assign(socket, :form_error, message)
  end

  # The change event carries every `operator_<key>` select of the form (path
  # and body conditions both have one), so `_target` names the one that
  # changed; the first `operator_` key is the fallback when it is absent.
  defp extract_operator_key_value(%{"_target" => ["operator_" <> _ = field_name]} = params)
       when is_map_key(params, field_name) do
    {String.replace_prefix(field_name, "operator_", ""), Map.fetch!(params, field_name)}
  end

  defp extract_operator_key_value(params) do
    case Enum.find(params, fn {k, _v} -> String.starts_with?(k, "operator_") end) do
      {field_name, val} ->
        key = String.replace_prefix(field_name, "operator_", "")
        {key, val}

      nil ->
        {nil, nil}
    end
  end

  defp save_pipeline(socket, nil, pipeline_params) do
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
        send(self(), {:pipeline_saved, :created})
        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to create pipeline: #{inspect(error)}")
        {:noreply, assign_save_error(socket, error)}
    end
  end

  defp save_pipeline(socket, _id, pipeline_params) do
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
      # The select is always posted; a submit without it (an API-shaped
      # params map) keeps the stored policy.
      over_limit: params["over_limit"] || socket.assigns.given_pipeline.over_limit || "refuse",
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
      {:ok, _updated_pipeline} ->
        # Clear the pipelines cache for this tenant so changes are reflected immediately
        Pipelines.clear_cache(params["tenant_id"])
        send(self(), {:pipeline_saved, :updated})
        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to update pipeline: #{inspect(error)}")
        {:noreply, assign_save_error(socket, error)}
    end
  end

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

  # A container from a picker, at the end of its list. Implementation
  # takes none while it holds the pivot.
  defp add_container(socket, list_key, type) do
    sections = socket.assigns.sections

    cond do
      list_key not in EditorTree.list_keys(sections) ->
        Logger.warning("PipelinesLive.Editor ignored add_container: no list #{inspect(list_key)}")
        {:noreply, socket}

      pivot_list?(sections, list_key) ->
        Logger.warning(
          "PipelinesLive.Editor ignored add_container to #{list_key}: it holds the Continue or Upstream step"
        )

        {:noreply, socket}

      true ->
        kind = String.to_existing_atom(type)
        index = length(EditorTree.list_nodes(sections, list_key))
        section = EditorTree.section_of_list(sections, list_key)
        # A new choice's branch starts with no condition: the user picks one.
        node = EditorTree.new_container(kind, "", nil)
        sections = EditorTree.insert(sections, list_key, index, node)

        {:noreply,
         socket
         |> put_sections(sections)
         |> unfold_section(section)
         |> scroll_to_node(node)
         |> refresh_preview()}
    end
  end

  # The lists that hold the pivot alone, where no picker adds: an
  # Implementation with a pivot and the body of the Try or cache around it.
  defp pivot_list?(sections, list_key), do: list_key in EditorTree.pivot_lists(sections)

  # The sections that open folded: those with no steps, so an empty
  # On error does not take room from the ones that do something.
  # Implementation never folds by default: it says where the response
  # comes from, or warns that nothing does.
  defp empty_section_names(sections),
    do: MapSet.new(for {name, []} <- sections, name != "implementation", do: name)

  # The browser brings the new node's card into view once it is drawn
  # (`phx:pipeline_scroll_to_node` in app.js, by the card's data-node-key).
  defp scroll_to_node(socket, node),
    do: push_event(socket, "pipeline_scroll_to_node", %{key: node.key})

  defp unfold_section(socket, section),
    do:
      assign(
        socket,
        :collapsed_sections,
        MapSet.delete(socket.assigns.collapsed_sections, section)
      )

  # Whether a plugin (module) is a pivot, Continue or Upstream.
  defp pivot_plugin?(plugin), do: :pivot in plugin.sides()

  # A pivot's default id: the plugin's own (`continue`, `upstream`), or
  # the next free one when another node has it.
  defp pivot_id(plugin, taken),
    do: if(plugin in taken, do: Pipelines.Step.default_id(plugin, taken), else: plugin)

  # A step from a picker, at the end of its list: a plugin allowed on the
  # list's side, never into a list that holds the pivot; a pivot only
  # where a picker offers one (`pivot_place?/3`).
  defp add_step(socket, list_key, id) do
    sections = socket.assigns.sections
    known? = list_key in EditorTree.list_keys(sections)

    with {:list, true} <- {:list, known?},
         {:plugin, {:ok, plugin}} <- {:plugin, Plugins.fetch(id)},
         {:licensed, true} <- {:licensed, Plugins.licensed?(plugin)},
         place_list = list_key,
         index = length(EditorTree.list_nodes(sections, list_key)),
         side = EditorTree.side_of_list(sections, list_key),
         {:section, true} <-
           {:section, step_allowed?(socket, sections, list_key, plugin, side)} do
      section = EditorTree.section_of_list(sections, place_list)

      taken =
        sections
        |> node_info(previous_sections(socket.assigns))
        |> Map.values()
        |> Enum.map(& &1.id)
        |> Enum.reject(&is_nil/1)

      step =
        if pivot_plugin?(plugin),
          do: EditorTree.new_step(id, %{}, pivot_id(id, taken)),
          else:
            EditorTree.new_step(
              id,
              initial_settings(id, side, socket.assigns.granted_proxy_users),
              Pipelines.Step.default_id(id, taken)
            )

      sections = EditorTree.insert(sections, place_list, index, step)
      sections = with_starter(socket, sections, step)

      {:noreply,
       socket
       |> put_sections(sections)
       |> unfold_section(section)
       |> scroll_to_node(step)
       |> refresh_preview()}
    else
      {:list, false} ->
        Logger.warning("PipelinesLive.Editor refused to add a step: no list #{inspect(list_key)}")
        {:noreply, socket}

      {:plugin, :error} ->
        Logger.warning("PipelinesLive.Editor refused to add a step: no plugin #{inspect(id)}")
        {:noreply, socket}

      {:licensed, false} ->
        Logger.warning("PipelinesLive.Editor refused to add a #{id} step: not licensed")
        {:noreply, socket}

      {:section, false} ->
        Logger.warning(
          "PipelinesLive.Editor refused to add a #{id} step to #{list_key}: not allowed on that side, " <>
            "a pivot where none may stand, or a list that holds the pivot"
        )

        {:noreply, socket}
    end
  end

  # Whether a picker on `list_key` may add `plugin`: a pivot only where
  # one may stand alone (Upstream not on an answer-only site), any other
  # plugin of the list's side unless the list holds the pivot.
  defp step_allowed?(socket, sections, list_key, plugin, side) do
    if pivot_plugin?(plugin),
      do: pivot_offered?(plugin, socket.assigns.site, sections, list_key),
      else: not pivot_list?(sections, list_key) and Plugins.allowed_in?(plugin, plugin_side(side))
  end

  defp pivot_offered?(plugin, site, sections, list_key),
    do:
      pivot_place?(sections, list_key) and
        pivot_fits?(plugin.__plugin__().id, site, list_key)

  # Whether a pivot plugin (by id) may stand at a pivot place: Upstream
  # not on an answer-only site, Continue not in a cache.
  defp pivot_fits?("upstream", site, _list_key), do: site != :answer_only
  defp pivot_fits?(_continue, _site, list_key), do: not cache_place?(list_key)

  # The lists where a pivot may be added: an empty Implementation, and the
  # empty steps of a Try that is Implementation's only node. A pivot
  # cannot stand beside other nodes (`Pipelines.FlowCheck`).
  defp pivot_place?(sections, list_key), do: pivot_place(sections) == list_key

  # A Script step just added gets the Full body starter of its input in
  # its source when there is one (Stream is the user's switch); the
  # default script stays otherwise.
  defp with_starter(socket, sections, %{plugin: "script", key: key} = step) do
    case step_input_starter(socket, sections, key) do
      {:ok, starter} ->
        EditorTree.update_node(sections, key, fn node ->
          node
          |> Map.put(:settings, with_starter_settings(step.settings, starter))
          |> Map.put(:generated, starter.source)
        end)

      {:none, why} ->
        Logger.info("PipelinesLive.Editor: no Script starter for step #{key}: #{why}")
        sections
    end
  end

  # A Transform or Respond step just added starts with the content type
  # its place on the exchange carries, when there is one: a Transform's
  # its side's, a Respond's the response's, which its answer replaces.
  defp with_starter(socket, sections, %{plugin: plugin, key: key} = step)
       when plugin in ["transform", "respond"] do
    side =
      if plugin == "respond" or EditorTree.side_of(sections, key) == "response",
        do: :response,
        else: :request

    case step_content_type(socket, sections, key, side) do
      type when is_binary(type) ->
        EditorTree.update_node(sections, key, fn node ->
          Map.put(node, :settings, Map.put(step.settings, "content_type", type))
        end)

      nil ->
        sections
    end
  end

  defp with_starter(_socket, sections, _step), do: sections

  # A Script starter goes into the step with the mode it is written for
  # (a Stream starter names its array in its own `stream` line).
  defp with_starter_settings(settings, starter) do
    settings
    |> Map.put("source", starter.source)
    |> Map.put("mode", Atom.to_string(starter.mode))
  end

  # The side a branch or catch lies on (`EditorTree.side_of/2` of its
  # container).
  defp side_of_part(sections, part_key) do
    case Enum.find(EditorTree.walk(sections), fn {node, _list, _index} ->
           Enum.any?(EditorTree.condition_parts(node), &(&1.key == part_key))
         end) do
      {node, _list, _index} -> EditorTree.side_of(sections, node.key)
      nil -> nil
    end
  end

  defp change_node(socket, key, event, fun) do
    case EditorTree.find(socket.assigns.sections, key) do
      {:ok, _node, _list, _index} ->
        sections = EditorTree.update_node(socket.assigns.sections, key, fun)
        {:noreply, socket |> put_sections(sections) |> refresh_preview()}

      :error ->
        Logger.warning("PipelinesLive.Editor ignored #{event} for #{inspect(key)}: no such node")
        {:noreply, socket}
    end
  end

  defp change_container(socket, key, kind, event, fun) do
    case EditorTree.find(socket.assigns.sections, key) do
      {:ok, %{kind: ^kind}, _list, _index} -> change_node(socket, key, event, fun)
      _other -> change_node(socket, nil, event, fun)
    end
  end

  defp set_branch_field(socket, key, value, field, event) when is_binary(value),
    do: change_part(socket, key, event, &Map.put(&1, field, value))

  defp set_branch_field(socket, _key, value, _field, event),
    do: ignore_part(socket, event, %{"value" => value})

  defp change_part(socket, key, event, fun) do
    if EditorTree.part?(socket.assigns.sections, key) do
      sections = EditorTree.update_part(socket.assigns.sections, key, fun)
      {:noreply, socket |> put_sections(sections) |> refresh_preview()}
    else
      Logger.warning("PipelinesLive.Editor ignored #{event} for #{inspect(key)}: no such part")
      {:noreply, socket}
    end
  end

  defp ignore_part(socket, event, params) do
    Logger.warning("PipelinesLive.Editor ignored #{event}: #{inspect(params)}")
    {:noreply, socket}
  end

  # The match conditions changed: the form is rebuilt with the typed
  # params, and the preview runs again.
  defp put_match_conditions(socket, conditions) do
    pipeline = Map.put(socket.assigns.pipeline, :conditions, conditions)
    changeset = build_changeset(pipeline, socket.assigns.form_params)

    socket
    |> assign(form: to_form(changeset), pipeline: pipeline)
    |> assign_variable_warnings()
    |> refresh_preview()
  end

  # A condition by its key, wherever it sits: the match's, or a branch's
  # or catch's. `change` is a function of the condition, or `:remove`.
  defp change_condition(socket, key, change) do
    match_conditions = list_to_map_for_ui(Map.get(socket.assigns.pipeline, :conditions))

    if Map.has_key?(match_conditions, key) do
      put_match_conditions(socket, apply_condition_change(match_conditions, key, change))
    else
      owner = condition_owner(socket.assigns.sections, key)

      if owner do
        sections =
          EditorTree.update_part(socket.assigns.sections, owner, fn part ->
            %{part | conditions: apply_condition_change(part.conditions, key, change)}
          end)

        socket |> put_sections(sections) |> refresh_preview()
      else
        Logger.warning("PipelinesLive.Editor ignored a change to condition #{inspect(key)}")
        socket
      end
    end
  end

  defp apply_condition_change(conditions, key, :remove), do: Map.delete(conditions, key)

  defp apply_condition_change(conditions, key, fun),
    do: Map.put(conditions, key, fun.(Map.get(conditions, key, %{})))

  defp condition_owner(sections, key) do
    sections
    |> EditorTree.walk()
    |> Enum.flat_map(fn {node, _list, _index} -> EditorTree.condition_parts(node) end)
    |> Enum.find_value(fn part -> if Map.has_key?(part.conditions, key), do: part.key end)
  end

  defp set_node_field(socket, %{"_target" => [param, key]} = params, param, field) do
    value = get_in(params, [param, key])

    if is_binary(value) and match?({:ok, _, _, _}, EditorTree.find(socket.assigns.sections, key)) do
      sections = with_typed(socket.assigns.sections, field, %{key => value})
      {:noreply, socket |> put_sections(sections) |> refresh_preview()}
    else
      Logger.warning("PipelinesLive.Editor ignored a #{param} change for #{inspect(key)}")
      {:noreply, socket}
    end
  end

  defp set_node_field(socket, params, param, _field) do
    Logger.warning(
      "PipelinesLive.Editor ignored a #{param} change: #{inspect(params["_target"])}"
    )

    {:noreply, socket}
  end

  # The nodes with `field` set to the values typed into their fields, by
  # node key.
  defp with_typed(sections, _field, values) when map_size(values) == 0, do: sections

  defp with_typed(sections, field, values) do
    EditorTree.map_lists(sections, fn _list, nodes ->
      Enum.map(nodes, fn node ->
        case Map.fetch(values, node.key) do
          {:ok, value} when is_binary(value) -> Map.put(node, field, value)
          _not_typed -> node
        end
      end)
    end)
  end

  # The catches with `field` set to the values typed into their fields, by
  # catch key.
  defp with_typed_parts(sections, field, values) do
    Enum.reduce(values, sections, fn
      {key, value}, acc when is_binary(value) ->
        if EditorTree.part?(acc, key),
          do: EditorTree.update_part(acc, key, &Map.put(&1, field, value)),
          else: acc

      _other, acc ->
        acc
    end)
  end

  # The caches with the settings typed into their fields, by cache key.
  defp with_typed_cache(sections, values) do
    Enum.reduce(values, sections, fn
      {key, %{} = fields}, acc ->
        EditorTree.update_node(acc, key, fn
          %{kind: :cache} = node -> Enum.reduce(fields, node, &put_typed_cache_field/2)
          node -> node
        end)

      _other, acc ->
        acc
    end)
  end

  defp put_typed_cache_field({field, text}, node)
       when field in @cache_fields and is_binary(text),
       do: put_cache_field(node, field, text)

  defp put_typed_cache_field(_field, node), do: node

  # One cache setting, as typed: a limit into `limits`, the key into
  # `cache_key` (the node's `key` is the editor's own).
  defp put_cache_field(node, "key", text), do: %{node | cache_key: text}

  defp put_cache_field(node, "statuses", text),
    do: %{node | response: Map.put(node.response, "statuses", text)}

  defp put_cache_field(node, field, text) when field in ["ttl", "store", "wait_ms"],
    do: Map.put(node, String.to_existing_atom(field), text)

  defp put_cache_field(node, limit, text),
    do: %{node | limits: Map.put(node.limits, limit, text)}

  # The fields `param` of a submitted form (`<param>[<node key>]`).
  defp submitted(params, param) do
    case Map.get(params, param) do
      %{} = values -> values
      _none -> %{}
    end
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

  defp new_parameter(name),
    do: %{
      "name" => name,
      "required" => false,
      "type" => "text",
      "kind" => "input",
      "description" => ""
    }

  # The rows as they are saved: a required parameter has no default.
  defp stored_parameters(rows) when is_list(rows) do
    Enum.map(rows, fn
      %{"required" => true} = row -> Map.delete(row, "default")
      row -> row
    end)
  end

  defp stored_parameters(_rows), do: []

  defp put_parameters(socket, rows) do
    socket
    |> assign(:pipeline, Map.put(socket.assigns.pipeline, :parameters, rows))
    |> assign(:parameter_errors, [])
    # The preview binds a call by the declaration (and lists its fields).
    |> refresh_preview()
  end

  defp parameter_index(index, rows) do
    case Integer.parse(to_string(index)) do
      {at, ""} when at >= 0 and at < length(rows) -> {:ok, at}
      _other -> :error
    end
  end

  # The fields the panel posts (`parameters[<index>][<field>]`), on top of
  # the rows: a change event carries one field, the submitted form all.
  defp put_submitted_parameters(pipeline, submitted) when is_map(submitted) do
    rows = Map.get(pipeline, :parameters) || []

    rows =
      Enum.reduce(submitted, rows, fn {index, fields}, rows ->
        case {parameter_index(index, rows), fields} do
          {{:ok, at}, %{} = fields} ->
            List.update_at(rows, at, &put_parameter_fields(&1, fields))

          _other ->
            Logger.warning(
              "PipelinesLive.Editor ignored parameter fields #{inspect(index)}: " <>
                "#{length(rows)} parameter(s) declared"
            )

            rows
        end
      end)

    Map.put(pipeline, :parameters, rows)
  end

  defp put_submitted_parameters(pipeline, _submitted), do: pipeline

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

  defp new_context(name), do: %{"name" => name, "type" => "text", "description" => ""}

  defp put_context(socket, rows) do
    socket
    |> assign(:pipeline, Map.put(socket.assigns.pipeline, :context, rows))
    |> assign(:context_errors, [])
    # The preview's steps write by the declaration.
    |> refresh_preview()
  end

  # The fields the panel posts (`context[<index>][<field>]`), on top of the
  # rows: a change event carries one field, the submitted form all.
  defp put_submitted_context(pipeline, submitted) when is_map(submitted) do
    rows = Map.get(pipeline, :context) || []

    rows =
      Enum.reduce(submitted, rows, fn {index, fields}, rows ->
        case {parameter_index(index, rows), fields} do
          {{:ok, at}, %{} = fields} ->
            List.update_at(rows, at, &put_context_fields(&1, fields))

          _other ->
            Logger.warning(
              "PipelinesLive.Editor ignored context fields #{inspect(index)}: " <>
                "#{length(rows)} context name(s) declared"
            )

            rows
        end
      end)

    Map.put(pipeline, :context, rows)
  end

  defp put_submitted_context(pipeline, _submitted), do: pipeline

  defp put_context_fields(row, fields) do
    ~w(name type description)
    |> Enum.filter(&Map.has_key?(fields, &1))
    |> Enum.reduce(row, fn field, row -> put_context_field(row, field, fields[field]) end)
  end

  defp put_context_field(row, "type", value) when is_binary(value) do
    if value in Declarations.types() do
      Map.put(row, "type", value)
    else
      Logger.warning("PipelinesLive.Editor ignored context type #{inspect(value)}")
      row
    end
  end

  defp put_context_field(row, field, value)
       when field in ["name", "description"] and is_binary(value),
       do: Map.put(row, field, value)

  defp put_context_field(row, field, value) do
    Logger.warning(
      "PipelinesLive.Editor ignored context field #{field} = #{inspect(value, limit: 5)}"
    )

    row
  end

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

  # The declared context names that can be one, once each, in order.
  defp context_names(rows) do
    rows
    |> ContextDeclarations.names()
    |> Enum.filter(&CallInputs.name?/1)
    |> Enum.uniq()
  end

  # `required` before `default`: a required row takes no new default.
  defp put_parameter_fields(row, fields) do
    ~w(name kind type required default description)
    |> Enum.filter(&Map.has_key?(fields, &1))
    |> Enum.reduce(row, fn field, row -> put_parameter_field(row, field, fields[field]) end)
  end

  defp put_parameter_field(row, "name", value) when is_binary(value),
    do: Map.put(row, "name", value)

  defp put_parameter_field(row, "type", value) when is_binary(value) do
    if value in Declarations.types() do
      Map.put(row, "type", value)
    else
      Logger.warning("PipelinesLive.Editor ignored parameter type #{inspect(value)}")
      row
    end
  end

  defp put_parameter_field(row, "kind", value) when is_binary(value) do
    if value in Declarations.kinds() do
      Map.put(row, "kind", value)
    else
      Logger.warning("PipelinesLive.Editor ignored parameter kind #{inspect(value)}")
      row
    end
  end

  # A required row keeps the default it had, hidden, so unticking
  # Required gives it back; it is left out when saved
  # (`stored_parameters/1`).
  defp put_parameter_field(row, "required", value),
    do: Map.put(row, "required", checkbox(value) == "true")

  defp put_parameter_field(%{"required" => true} = row, "default", _value), do: row

  defp put_parameter_field(row, "default", value) when is_binary(value) do
    if String.trim(value) == "",
      do: Map.delete(row, "default"),
      else: Map.put(row, "default", value)
  end

  defp put_parameter_field(row, "description", value) when is_binary(value),
    do: Map.put(row, "description", value)

  defp put_parameter_field(row, field, value) do
    Logger.warning(
      "PipelinesLive.Editor ignored parameter field #{field} = #{inspect(value, limit: 5)}"
    )

    row
  end

  # The inputs the steps read (`CallInputs.refs/1`) the declaration does
  # not name, in the steps' order.
  defp undeclared_reads(sections, rows) do
    declared = rows |> Declarations.names() |> Enum.reject(&(&1 in [nil, ""]))
    sections |> stored_sections() |> CallInputs.refs() |> Enum.reject(&(&1 in declared))
  end

  # A default as the panel's text field shows it.
  defp default_text(%{"default" => value}) when is_binary(value), do: value

  defp default_text(%{"default" => value}) do
    case Jason.encode(value) do
      {:ok, json} ->
        json

      {:error, reason} ->
        Logger.warning(
          "PipelinesLive.Editor: a parameter default is not JSON: #{inspect(reason)}"
        )

        inspect(value)
    end
  end

  defp default_text(_row), do: ""

  # Whether the Implementation, as edited, is a Continue: only then does
  # the pipeline wrap the ones after it.
  defp continue?(sections), do: Flow.pivot_kind(stored_sections(sections)) == :continue

  # The pipeline as edited, as `Pipelines.Nesting` reads it: the form's
  # match fields, the condition editor's conditions and the sections.
  defp nesting_subject(pipeline, stored, form) do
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

  # The inner parameters' names that can be one (a row still being
  # typed may not), once each, in order.
  defp wrapper_names(parameters) do
    parameters
    |> Declarations.inner_parameters()
    |> Declarations.names()
    |> Enum.filter(&CallInputs.name?/1)
    |> Enum.uniq()
  end

  defp nesting_class(:matches), do: "matches"
  defp nesting_class(:may_match), do: "may match"

  defp assign_save_error(socket, %Ash.Error.Invalid{errors: errors}) do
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
  end

  defp assign_save_error(socket, error) do
    socket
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

  # The pipeline's Enabled field, in the sticky heading (`EnabledSwitch`).
  # The heading sits outside `#pipeline-editor-form`, so the switch joins
  # it through `form`, and outside the fieldset that disables the form for
  # a reader, so it takes `read_only` itself.
  attr :form, Phoenix.HTML.Form, required: true
  attr :read_only, :boolean, required: true

  defp pipeline_enabled_switch(assigns) do
    # The value is the saved boolean or, after a change, the posted string.
    assigns = assign(assigns, :checked, assigns.form[:enabled].value in [true, "true"])

    ~H"""
    <EnabledSwitch.enabled_switch
      id="pipeline_enabled"
      name="pipeline[enabled]"
      checked={@checked}
      form="pipeline-editor-form"
      read_only={@read_only}
    />
    """
  end

  # An ⓘ beside a field label whose help text opens on hover or keyboard
  # focus. The text stays in the DOM, so the field's aria-describedby
  # reads it out. The popover anchors to the field's nearest positioned
  # ancestor (its column), not the icon, so `align` keeps a popover wider
  # than its column inside the panel: left for the first column, center
  # for the middle, right for the last.
  attr :id, :string, required: true
  attr :align, :string, default: "left", values: ~w(left center right)
  slot :inner_block, required: true

  defp field_hint(assigns) do
    ~H"""
    <span class="group inline-flex flex-shrink-0">
      <span
        tabindex="0"
        aria-label="More about this field"
        class="inline-flex text-gray-400 hover:text-gray-600 focus:text-gray-600 focus:outline-none dark:text-gray-500 dark:hover:text-gray-300 dark:focus:text-gray-300 cursor-help"
      >
        <.icon name="hero-information-circle" class="w-3.5 h-3.5" />
      </span>
      <span
        id={@id}
        role="tooltip"
        class={[
          "invisible opacity-0 group-hover:visible group-hover:opacity-100 group-focus-within:visible group-focus-within:opacity-100",
          "absolute top-6 z-20 w-64 max-w-[calc(100vw-2rem)] rounded-md border border-gray-200 bg-white px-2.5 py-2 text-xs font-normal text-gray-600 shadow-lg transition-opacity",
          "dark:border-gray-700 dark:bg-gray-800 dark:text-gray-300",
          case @align do
            "left" -> "left-0"
            "center" -> "left-1/2 -translate-x-1/2"
            "right" -> "right-0"
          end
        ]}
      >
        {render_slot(@inner_block)}
      </span>
    </span>
    """
  end

  # The Parameters panel (spec 059 FR-008, Q10): the parameters a Call
  # passes and, on a wrapper, the ones the pipelines inside it fill, one
  # row each, `parameters[<index>][<field>]`, each field its own change
  # (`parameter_change`). One editing field, `{"meta", "parameters"}`: the
  # rows travel to the session as one `set_parameters`. The kind select
  # offers From the inner pipelines only while the Implementation is a Continue
  # (`continue?`); a wrapper row on another pipeline keeps its kind shown,
  # and save refuses it.
  attr :parameters, :list, required: true
  attr :continue?, :boolean, required: true
  attr :undeclared, :list, required: true
  attr :errors, :list, required: true
  attr :read_only, :boolean, required: true
  attr :collab, :any, required: true
  attr :myself, :any, required: true

  defp parameters_panel(assigns) do
    assigns =
      assign(assigns,
        types: Declarations.types(),
        full?: length(assigns.parameters) >= Declarations.max()
      )

    ~H"""
    <div
      id="pipeline-parameters"
      data-editing-node="meta"
      data-editing-field="parameters"
      class="relative border-t border-gray-200 dark:border-gray-700 pt-4"
    >
      <div class="flex items-center justify-between gap-2 mb-1">
        <h4 class="text-sm font-medium text-gray-700 dark:text-gray-300">Parameters</h4>
        <div :if={not @read_only} class="flex items-center gap-2">
          <button
            type="button"
            id="pipeline-parameters-declare"
            phx-click="declare_parameters"
            phx-target={@myself}
            disabled={@undeclared == [] or @full?}
            class="text-xs text-blue-600 hover:text-blue-700 dark:text-blue-400 dark:hover:text-blue-300 disabled:opacity-50 disabled:cursor-not-allowed"
          >
            Declare from the steps
          </button>
          <button
            type="button"
            id="pipeline-parameters-add"
            phx-click="add_parameter"
            phx-target={@myself}
            disabled={@full?}
            class="inline-flex items-center px-3 py-1 text-xs font-medium rounded-md bg-blue-600 text-white hover:bg-blue-700 focus:outline-none focus:ring-2 focus:ring-blue-500 disabled:opacity-50 disabled:cursor-not-allowed"
          >
            <.icon name="hero-plus" class="w-3 h-3 mr-1" /> Add
          </button>
        </div>
      </div>
      <EditingPresence.in_field collab={@collab} node="meta" field="parameters" />
      <p id="pipeline-parameters-kinds" class="mb-2 text-xs text-gray-500 dark:text-gray-300">
        What this pipeline takes, like a function's arguments, each read as <code class="font-mono">input.&lt;name&gt;</code>.
        A parameter from the caller is passed by a Call step.<span :if={@continue?}> A parameter from the inner pipelines is filled by the pipelines inside this one with a To row to Outer pipeline parameter, and read once they have answered: in After, On error, or a catch around the Continue.</span>
        Once one is declared, the steps may read only the declared names, an omitted optional one gets its default, and each value is converted to its type.
      </p>
      <p
        :if={@parameters == []}
        id="pipeline-parameters-empty"
        class="text-xs text-gray-500 dark:text-gray-300"
      >
        None declared: a Call passes any input.
      </p>
      <div class="space-y-2">
        <div
          :for={{row, index} <- Enum.with_index(@parameters)}
          id={"pipeline-parameter-#{index}-row"}
          class="p-2 space-y-1.5 bg-gray-50 dark:bg-gray-800 rounded"
        >
          <%!-- One line while the column has room; the kind, type, Required
               and remove wrap to a second line together before the name
               shrinks below ~8rem (basis-32 / basis-[26rem]). The kind takes
               what the type leaves; the type needs 6rem for its longest
               option. --%>
          <div class="flex flex-wrap items-center gap-2">
            <input
              type="text"
              id={"pipeline-parameter-#{index}-name"}
              name={"parameters[#{index}][name]"}
              value={row["name"]}
              placeholder="name"
              aria-label="Parameter name"
              autocomplete="off"
              spellcheck="false"
              phx-change="parameter_change"
              phx-debounce="300"
              phx-target={@myself}
              class="grow basis-32 min-w-0 px-2 py-1 text-sm font-mono border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
            />
            <div class="flex grow basis-[26rem] items-center gap-2 min-w-0">
              <select
                id={"pipeline-parameter-#{index}-kind"}
                name={"parameters[#{index}][kind]"}
                aria-label="Parameter kind"
                phx-change="parameter_change"
                phx-target={@myself}
                class="flex-1 min-w-0 px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
              >
                {Phoenix.HTML.Form.options_for_select(
                  kind_options(@continue?, row["kind"]),
                  row["kind"] || "input"
                )}
              </select>
              <select
                id={"pipeline-parameter-#{index}-type"}
                name={"parameters[#{index}][type]"}
                aria-label="Parameter type"
                phx-change="parameter_change"
                phx-target={@myself}
                class="w-24 shrink-0 px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
              >
                {Phoenix.HTML.Form.options_for_select(@types, row["type"] || "text")}
              </select>
              <label class="inline-flex items-center gap-1 text-xs text-gray-700 dark:text-gray-300">
                <input type="hidden" name={"parameters[#{index}][required]"} value="false" />
                <input
                  type="checkbox"
                  id={"pipeline-parameter-#{index}-required"}
                  name={"parameters[#{index}][required]"}
                  value="true"
                  checked={row["required"] == true}
                  phx-change="parameter_change"
                  phx-target={@myself}
                  class="rounded border-gray-300 text-blue-600 focus:ring-blue-500 dark:border-gray-600 dark:bg-gray-700"
                /> Required
              </label>
              <button
                :if={not @read_only}
                type="button"
                id={"pipeline-parameter-#{index}-remove"}
                phx-click="remove_parameter"
                phx-value-index={index}
                phx-target={@myself}
                class="text-red-600 hover:text-red-700 dark:text-red-400 dark:hover:text-red-300 flex-shrink-0"
                aria-label={"Remove parameter #{row["name"]}"}
              >
                <.icon name="hero-trash" class="h-3 w-3" />
              </button>
            </div>
          </div>
          <div class="flex items-center gap-2">
            <input
              :if={row["required"] != true}
              type="text"
              id={"pipeline-parameter-#{index}-default"}
              name={"parameters[#{index}][default]"}
              value={default_text(row)}
              placeholder="Default (none)"
              aria-label="Parameter default"
              autocomplete="off"
              spellcheck="false"
              phx-change="parameter_change"
              phx-debounce="300"
              phx-target={@myself}
              class="w-1/3 min-w-0 px-2 py-1 text-sm font-mono border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
            />
            <input
              type="text"
              id={"pipeline-parameter-#{index}-description"}
              name={"parameters[#{index}][description]"}
              value={row["description"]}
              placeholder={
                if(row["kind"] == "inner",
                  do: "Description, shown to the pipelines inside",
                  else: "Description, shown to callers"
                )
              }
              aria-label="Parameter description"
              autocomplete="off"
              phx-change="parameter_change"
              phx-debounce="300"
              phx-target={@myself}
              class="flex-1 min-w-0 px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
            />
          </div>
        </div>
      </div>
      <p
        :if={@parameters != [] and @undeclared != []}
        id="pipeline-parameters-undeclared"
        role="note"
        class="mt-2 flex items-start gap-1 text-xs text-amber-700 dark:text-amber-300"
      >
        <.icon name="hero-exclamation-triangle" class="mt-px h-3.5 w-3.5 shrink-0" />
        <span>Reads {Enum.join(@undeclared, ", ")}, not declared</span>
      </p>
      <.callout
        :if={@errors != []}
        id="pipeline-parameters-errors"
        kind={:error}
        size={:sm}
        class="mt-2"
      >
        <p :for={message <- @errors}>{message}</p>
      </.callout>
    </div>
    """
  end

  # The Context panel (spec 063 FR-020): the names this pipeline
  # establishes for itself, the pipelines inside it and those they call,
  # one row each, `context[<index>][<field>]`, each field its own change
  # (`context_change`). One editing field, `{"meta", "context"}`: the rows
  # travel to the session as one `set_context`.
  attr :context, :list, required: true
  attr :undeclared, :list, required: true
  attr :errors, :list, required: true
  attr :read_only, :boolean, required: true
  attr :collab, :any, required: true
  attr :myself, :any, required: true

  defp context_panel(assigns) do
    assigns =
      assign(assigns,
        types: Declarations.types(),
        full?: length(assigns.context) >= ContextDeclarations.max()
      )

    ~H"""
    <div
      id="pipeline-context"
      data-editing-node="meta"
      data-editing-field="context"
      class="relative border-t border-gray-200 dark:border-gray-700 pt-4"
    >
      <div class="flex items-center justify-between gap-2 mb-1">
        <h4 class="text-sm font-medium text-gray-700 dark:text-gray-300">
          Context <.help_link topic={:pipeline_context} />
        </h4>
        <button
          :if={not @read_only}
          type="button"
          id="pipeline-context-add"
          phx-click="add_context"
          phx-target={@myself}
          disabled={@full?}
          class="inline-flex items-center px-3 py-1 text-xs font-medium rounded-md bg-blue-600 text-white hover:bg-blue-700 focus:outline-none focus:ring-2 focus:ring-blue-500 disabled:opacity-50 disabled:cursor-not-allowed"
        >
          <.icon name="hero-plus" class="w-3 h-3 mr-1" /> Add
        </button>
      </div>
      <EditingPresence.in_field collab={@collab} node="meta" field="context" />
      <p id="pipeline-context-note" class="mb-2 text-xs text-gray-500 dark:text-gray-300">
        Values this pipeline establishes once, from a Before step with a To row to Context, for itself, the pipelines inside it and the pipelines they call, each read as <code class="font-mono">context.&lt;name&gt;</code>.
      </p>
      <p
        :if={@context == []}
        id="pipeline-context-empty"
        class="text-xs text-gray-500 dark:text-gray-300"
      >
        None declared.
      </p>
      <div class="space-y-2">
        <div
          :for={{row, index} <- Enum.with_index(@context)}
          id={"pipeline-context-#{index}-row"}
          class="p-2 flex flex-wrap items-center gap-2 bg-gray-50 dark:bg-gray-800 rounded"
        >
          <input
            type="text"
            id={"pipeline-context-#{index}-name"}
            name={"context[#{index}][name]"}
            value={row["name"]}
            placeholder="name"
            aria-label="Context name"
            autocomplete="off"
            spellcheck="false"
            phx-change="context_change"
            phx-debounce="300"
            phx-target={@myself}
            class="w-40 min-w-0 px-2 py-1 text-sm font-mono border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
          />
          <select
            id={"pipeline-context-#{index}-type"}
            name={"context[#{index}][type]"}
            aria-label="Context type"
            phx-change="context_change"
            phx-target={@myself}
            class="px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
          >
            {Phoenix.HTML.Form.options_for_select(@types, row["type"] || "text")}
          </select>
          <input
            type="text"
            id={"pipeline-context-#{index}-description"}
            name={"context[#{index}][description]"}
            value={row["description"]}
            placeholder="Description, shown to the pipelines inside"
            aria-label="Context description"
            autocomplete="off"
            phx-change="context_change"
            phx-debounce="300"
            phx-target={@myself}
            class="flex-1 min-w-0 px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
          />
          <button
            :if={not @read_only}
            type="button"
            id={"pipeline-context-#{index}-remove"}
            phx-click="remove_context"
            phx-value-index={index}
            phx-target={@myself}
            class="text-red-600 hover:text-red-700 dark:text-red-400 dark:hover:text-red-300 flex-shrink-0"
            aria-label={"Remove context #{row["name"]}"}
          >
            <.icon name="hero-trash" class="h-3 w-3" />
          </button>
        </div>
      </div>
      <p
        :if={@undeclared != []}
        id="pipeline-context-undeclared"
        role="note"
        class="mt-2 flex items-start gap-1 text-xs text-amber-700 dark:text-amber-300"
      >
        <.icon name="hero-exclamation-triangle" class="mt-px h-3.5 w-3.5 shrink-0" />
        <span>Writes {Enum.join(@undeclared, ", ")}, not declared</span>
      </p>
      <.callout
        :if={@errors != []}
        id="pipeline-context-errors"
        kind={:error}
        size={:sm}
        class="mt-2"
      >
        <p :for={message <- @errors}>{message}</p>
      </.callout>
    </div>
    """
  end

  # The kinds a parameter row's select offers (spec 063 D7): From the
  # inner pipelines only on a wrapper, or on a row that already is one
  # (kept shown; save refuses it).
  defp kind_options(continue?, kind) do
    inner? = continue? or kind == "inner"

    [{"From the caller", "input"}] ++
      if(inner?, do: [{"From the inner pipelines", "inner"}], else: [])
  end

  # The nesting lists under the Parameters panel (spec 059 FR-027),
  # worked out here from the pipeline as edited so the parent's render
  # does not redo it on every change.
  attr :pipeline, :map, required: true
  attr :sections, :any, required: true
  attr :form, :any, required: true
  attr :nesting_pipelines, :list, required: true

  defp nesting_section(assigns) do
    stored = stored_sections(assigns.sections)
    subject = nesting_subject(assigns.pipeline, stored, assigns.form)
    pipelines = assigns.nesting_pipelines

    inner =
      if Flow.pivot_kind(stored) == :continue,
        do:
          Enum.map(Nesting.inner(subject, pipelines), fn entry ->
            %{entry | outer_fills: entry.pipeline.outer_fills}
          end),
        else: []

    assigns =
      assign(assigns,
        inner: inner,
        wrappers: Nesting.wrappers(subject, pipelines),
        names: wrapper_names(Map.get(assigns.pipeline, :parameters) || []),
        fills: Nesting.outer_fills(stored),
        context_reads: ContextRefs.reads(stored)
      )

    ~H"""
    <.nesting_panel
      inner={@inner}
      wrappers={@wrappers}
      names={@names}
      fills={@fills}
      context_reads={@context_reads}
    />
    """
  end

  # How this pipeline nests with the tenant's others (`Pipelines.Nesting`):
  # on a wrapper, the endpoints inside it, each with whether it fills each
  # of this pipeline's inner parameters (`names`); on any pipeline, the
  # wrappers around it, each with its inner parameters and whether this
  # pipeline fills each (`fills`, from its sections as edited). Shown only
  # when there is either.
  attr :inner, :list, required: true
  attr :wrappers, :list, required: true
  attr :names, :list, required: true
  attr :fills, :list, required: true
  attr :context_reads, :list, default: []

  defp nesting_panel(assigns) do
    ~H"""
    <div
      :if={@inner != [] or @wrappers != []}
      id="pipeline-nesting"
      class="mt-3 space-y-3"
    >
      <div :if={@inner != []} id="pipeline-nesting-inner">
        <h5 class="text-xs font-medium text-gray-700 dark:text-gray-300 mb-1">
          Endpoints inside this pipeline
        </h5>
        <ul class="space-y-1">
          <li
            :for={entry <- @inner}
            id={"pipeline-nesting-inner-#{entry.pipeline.id}"}
            class="flex flex-wrap items-center gap-2 text-xs"
          >
            <.link
              navigate={~p"/pipelines/#{entry.pipeline.id}/edit"}
              class="font-medium text-blue-600 hover:text-blue-700 dark:text-blue-400 dark:hover:text-blue-300"
            >
              {entry.pipeline.name}
            </.link>
            <.nesting_class_badge
              id={"pipeline-nesting-inner-#{entry.pipeline.id}-class"}
              class={entry.class}
            />
            <.fills_mark
              :for={name <- @names}
              id={"pipeline-nesting-inner-#{entry.pipeline.id}-value-#{name}"}
              name={name}
              fills?={name in entry.outer_fills}
            />
            <span
              :if={entry.pipeline.context_reads != []}
              id={"pipeline-nesting-inner-#{entry.pipeline.id}-reads"}
              class="inline-flex flex-wrap items-center gap-1 text-gray-600 dark:text-gray-300"
            >
              reads
              <span
                :for={name <- entry.pipeline.context_reads}
                id={"pipeline-nesting-inner-#{entry.pipeline.id}-reads-#{name}"}
                class="font-mono"
              >
                context.{name}
              </span>
            </span>
          </li>
        </ul>
      </div>
      <div :if={@wrappers != []} id="pipeline-nesting-wrappers">
        <h5 class="text-xs font-medium text-gray-700 dark:text-gray-300 mb-1">
          Wrappers around this pipeline
        </h5>
        <ul class="space-y-1">
          <li
            :for={entry <- @wrappers}
            id={"pipeline-nesting-wrapper-#{entry.pipeline.id}"}
            class="flex flex-wrap items-center gap-2 text-xs"
          >
            <.link
              navigate={~p"/pipelines/#{entry.pipeline.id}/edit"}
              class="font-medium text-blue-600 hover:text-blue-700 dark:text-blue-400 dark:hover:text-blue-300"
            >
              {entry.pipeline.name}
            </.link>
            <.nesting_class_badge
              id={"pipeline-nesting-wrapper-#{entry.pipeline.id}-class"}
              class={entry.class}
            />
            <span
              :if={wrapper_names(entry.parameters) == []}
              id={"pipeline-nesting-wrapper-#{entry.pipeline.id}-none"}
              class="text-gray-500 dark:text-gray-300"
            >
              no inner parameters
            </span>
            <.fills_mark
              :for={value <- entry.parameters}
              :if={CallInputs.name?(value["name"])}
              id={"pipeline-nesting-wrapper-#{entry.pipeline.id}-value-#{value["name"]}"}
              name={value["name"]}
              required?={value["required"] == true}
              fills?={value["name"] in @fills}
            />
            <span
              :if={entry.context != []}
              id={"pipeline-nesting-wrapper-#{entry.pipeline.id}-context"}
              class="inline-flex flex-wrap items-center gap-1 text-gray-600 dark:text-gray-300"
            >
              context
              <span
                :for={name <- entry.context}
                id={"pipeline-nesting-wrapper-#{entry.pipeline.id}-context-#{name}"}
                data-reads={to_string(name in @context_reads)}
                title={
                  if(name in @context_reads,
                    do: "this pipeline reads context.#{name}",
                    else: "this pipeline does not read context.#{name}"
                  )
                }
                class={[
                  "font-mono",
                  if(name in @context_reads,
                    do: "font-semibold text-green-700 dark:text-green-300",
                    else: "text-gray-500 dark:text-gray-400"
                  )
                ]}
              >
                {name}
              </span>
            </span>
          </li>
        </ul>
      </div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :class, :atom, required: true

  defp nesting_class_badge(assigns) do
    ~H"""
    <span
      id={@id}
      data-class={@class}
      class={[
        "px-1.5 py-0.5 rounded",
        if(@class == :matches,
          do: "bg-blue-100 text-blue-800 dark:bg-blue-900/40 dark:text-blue-200",
          else: "bg-gray-100 text-gray-700 dark:bg-gray-800 dark:text-gray-300"
        )
      ]}
    >
      {nesting_class(@class)}
    </span>
    """
  end

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :fills?, :boolean, required: true
  attr :required?, :boolean, default: false

  defp fills_mark(assigns) do
    ~H"""
    <span
      id={@id}
      data-fills={to_string(@fills?)}
      title={if(@fills?, do: "fills #{@name}", else: "does not fill #{@name}")}
      class={[
        "inline-flex items-center gap-0.5 font-mono",
        if(@fills?,
          do: "text-green-700 dark:text-green-300",
          else: "text-gray-500 dark:text-gray-400"
        )
      ]}
    >
      <.icon
        name={if(@fills?, do: "hero-check-circle", else: "hero-minus-circle")}
        class="h-3.5 w-3.5"
      />
      {@name}{if(@required?, do: " (required)")}
    </span>
    """
  end

  # The pipeline's host field (`Components.HostPatternField`): "Any host"
  # is stored as `*`, never shown as one.
  attr :form, :any, required: true
  attr :myself, :any, required: true
  attr :class, :any, default: nil

  defp host_pattern_field(assigns) do
    value = assigns.form[:host_pattern].value
    assigns = assign(assigns, value: value, any_host: any_host_pattern?(value))

    ~H"""
    <HostPatternField.field
      id_prefix="pipeline-host"
      input_id="pipeline_host_pattern"
      name="pipeline[host_pattern]"
      value={@value}
      any_host={@any_host}
      any_value="*"
      target={@myself}
      group_label="Hosts this pipeline matches"
      class={@class}
    />
    """
  end

  defp any_host_pattern?(value), do: HostPatternField.any_host_pattern?(value)

  # A checkbox as the form changeset casts it ("on" is what a browser
  # sends for a checked box without a value).
  defp checkbox(value) when value in ["on", "true", true], do: "true"
  defp checkbox(nil), do: nil
  defp checkbox(_value), do: "false"

  defp build_changeset(pipeline, params \\ %{}) do
    # Simple changeset for form validation
    types = %{
      name: :string,
      description: :string,
      host_pattern: :string,
      priority: :integer,
      deadline_ms: :integer,
      body_max_bytes: :integer,
      over_limit: :string,
      enabled: :boolean,
      conditions: :map
    }

    pipeline =
      pipeline
      |> Map.put(:deadline_ms, Map.get(pipeline, :deadline_ms) || @default_deadline_ms)
      |> Map.put(:body_max_bytes, Map.get(pipeline, :body_max_bytes))
      |> Map.put(:over_limit, Map.get(pipeline, :over_limit) || "refuse")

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

  # The cap as the note shows it: whole kilobytes when it is a multiple of
  # 1024 (the default 65,536 reads "64 KB"), one decimal otherwise.
  defp format_kb(bytes) when is_integer(bytes) and rem(bytes, 1024) == 0,
    do: "#{div(bytes, 1024)} KB"

  defp format_kb(bytes) when is_integer(bytes),
    do: "#{:erlang.float_to_binary(bytes / 1024, decimals: 1)} KB"

  @doc """
  The one note under a pipeline's match conditions when the pipeline has a
  body condition: that the condition never holds while the tenant has body
  matching off, or what evaluating it costs while it is on. Renders nothing
  without a body condition. The pipeline counterpart of
  `ReactiveProxyWeb.TestsLive.Editor.body_matching_note/1`, whose wording is
  about tests.
  """
  attr :conditions, :any, required: true
  attr :enabled, :boolean, required: true
  attr :max_bytes, :integer, required: true
  attr :tenant_id, :string, default: nil

  def pipeline_body_matching_note(assigns) do
    conditions =
      case assigns.conditions do
        map when is_map(map) -> Map.values(map)
        list when is_list(list) -> list
        _ -> []
      end

    assigns =
      assign(assigns, :body?, Enum.any?(conditions, &Pipelines.Matcher.body_condition?/1))

    ~H"""
    <.callout
      :if={@body? and not @enabled}
      id="pipeline-body-matching-off-note"
      role="alert"
      kind={:warning}
      size={:sm}
      class="mt-3"
    >
      <:title>
        Body matching is off for this tenant, so a body condition never holds and this pipeline never applies.
      </:title>
      Turn on
      <.link
        :if={@tenant_id}
        id="pipeline-body-matching-settings-link"
        navigate={~p"/tenants/#{@tenant_id}?tenants_tab=settings"}
        class="font-medium underline"
      >
        Allow body matching
      </.link>
      <span :if={!@tenant_id}>Allow body matching</span>
      in the tenant's Proxy Settings to use body conditions.
    </.callout>
    <.callout
      :if={@body? and @enabled}
      id="pipeline-body-matching-cost-note"
      kind={:info}
      size={:sm}
      class="mt-3"
    >
      <div class="space-y-1">
        <p>
          To evaluate a body condition the proxy reads the request body, up to the tenant's body matching cap ({format_kb(
            @max_bytes
          )}), before it applies pipelines.
        </p>
        <p>
          This happens for every request that matches this pipeline's other conditions, and holds each of those requests until the client has sent the whole body, so keep those conditions narrow.
        </p>
      </div>
    </.callout>
    """
  end

  # The one step that carries the note that body transformations are off
  # for the tenant: the first enabled step whose plugin, with its settings
  # as they stand, asks for a body phase (`c:ReactiveProxy.Plugin.requirements/1`,
  # what the runner asks), whatever the plugin: a Transform body action, a
  # Script writing or reading a body, a Map. The note is the same for every
  # such step, so it is shown once.
  defp body_note_key(sections) do
    Enum.find_value(side_groups(sections), fn {section, group} ->
      group
      |> EditorTree.walk()
      |> Enum.find_value(fn {node, list, _index} ->
        if node.kind == :step and node_enabled?(node) and
             body_step?(node.plugin, node.settings, node_side(sections, section, list)),
           do: node.key
      end)
    end)
  end

  # Per enabled body step's node key, whether it streams for its settings
  # (`true`) or holds its body (`{:holds, reason}`), judged per side (a
  # side streams only when all its body steps do). A side without a
  # streaming step gets no cues: holding is the norm, so it is only worth
  # saying beside one that streams. Worked out once per render of the step
  # list. A Script step gets its cue whatever its section does, since
  # whether it streams is its mode, a choice the user makes; one that
  # reads and writes no body runs on the head instead (`Script.requirements/1`),
  # holding nothing, and its cue says that (`:head`).
  defp streaming_cues(sections) do
    Enum.reduce(side_groups(sections), %{}, fn {section, group}, acc ->
      cues =
        group
        |> EditorTree.walk()
        |> Enum.flat_map(fn {node, list, _index} ->
          side = node_side(sections, section, list)

          cond do
            node.kind != :step or not node_enabled?(node) ->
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

  # The steps that see their side's body as the exchange recorded it:
  # no enabled body step comes before them on that side. Only for those
  # do the exchange's JSON paths describe the step's input (a Script
  # step's check of its `stream` line, `ScriptEditor`).
  defp as_recorded_keys(sections) do
    Enum.reduce(side_groups(sections), MapSet.new(), fn {section, group}, acc ->
      group
      |> EditorTree.walk()
      |> Enum.reduce_while(acc, fn {node, list, _index}, acc ->
        cond do
          node.kind != :step ->
            {:cont, acc}

          node_enabled?(node) and
              body_step?(node.plugin, node.settings, node_side(sections, section, list)) ->
            {:halt, MapSet.put(acc, node.key)}

          true ->
            {:cont, MapSet.put(acc, node.key)}
        end
      end)
    end)
  end

  # A node's side within its group: the request side's group holds Before
  # (`request`) and the own Implementation steps (`answer`) together, as
  # they share the request body.
  defp node_side(sections, "answer", list),
    do: EditorTree.side_of_list(sections, list) || "answer"

  defp node_side(_sections, side, _list), do: side

  # The steps by side, `{side, lists}` with `lists` as `EditorTree.walk/1`
  # takes them: Before, Implementation (`answer`, or the pivot), After,
  # then On error. A side's steps share its body, so the body cues are
  # judged per side; the own Implementation steps run on the request body
  # Before leaves.
  defp side_groups(sections) do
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
  # as `stoppable?/3` prepares them.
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

  defp body_step?(plugin_id, settings, section) do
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

  defp node_enabled?(node), do: Map.get(node, :enabled, true) != false

  # The sections and On error, each a list of nodes with its picker, and
  # Implementation's mode control. Everything a node needs from the editor
  # travels in `ctx`.
  attr :sections, :map, required: true
  attr :previous, :map, required: true
  attr :step_errors, :map, required: true
  attr :tenant_id, :string, default: nil
  attr :read_only, :boolean, required: true
  attr :json_paths, :map, required: true
  attr :name_hints, :map, required: true
  attr :step_input?, :boolean, required: true
  attr :proxy_user_options, :list, default: []
  attr :call_targets, :list, default: []
  attr :granted_proxy_users, :list, default: []
  attr :pipeline_id, :string, default: nil

  attr :over_limit, :string,
    default: nil,
    doc: "the form's Over the limit: what the body steps make of a body not held"

  attr :collapsed_sections, :any, required: true
  attr :variables_licensed?, :boolean, default: false
  attr :site, :atom, default: :forward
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
    doc: "the variables the steps read and those of them nothing sets (`var_refs/1`)"

  attr :step_refs, :map,
    default: %{reads: [], any?: false},
    doc: "the step outputs the steps read of each other (`VarRefs.step_reads/1`)"

  attr :run, :map,
    required: true,
    doc:
      "what a step that reaches outside shows on its card: Run's state and the step's saved output"

  defp pipeline_sections(assigns) do
    sections = assigns.sections
    info = node_info(sections, assigns.previous)

    ctx = %{
      info: info,
      steps_before: readable_steps(sections, info),
      step_errors: assigns.step_errors,
      field_errors: field_errors(sections, assigns.step_errors),
      tenant_id: assigns.tenant_id,
      read_only: assigns.read_only,
      json_paths: assigns.json_paths,
      name_hints: assigns.name_hints,
      step_input?: assigns.step_input?,
      body_note_key: body_note_key(sections),
      streaming: streaming_cues(sections),
      as_recorded: as_recorded_keys(sections),
      body_transformations?: Settings.body_transformations_enabled?(assigns.tenant_id),
      over_limit: assigns.over_limit,
      available: Plugins.available(),
      proxy_user_options: assigns.proxy_user_options,
      call_targets:
        Enum.map(assigns.call_targets, &Map.take(&1, [:id, :name, :inputs, :parameters])),
      calls_back: calls_back(assigns.call_targets, assigns.pipeline_id),
      granted_proxy_users: assigns.granted_proxy_users,
      pipeline_id: assigns.pipeline_id,
      pivot_key: EditorTree.pivot_key(sections),
      pivot_try: EditorTree.pivot_try(sections),
      pivot_cache: EditorTree.pivot_cache(sections),
      pivot_lists: pivot_lists(sections),
      pivot_state: pivot_state(sections),
      pivot_place: pivot_place(sections),
      cache_ids: cache_ids(sections, info),
      site: assigns.site,
      run: assigns.run,
      collab: assigns.collab,
      places: EditingInside.places(sections),
      notes: assigns.notes,
      live_errors: assigns.live_errors,
      myself: assigns.myself
    }

    assigns =
      assigns
      |> assign(:ctx, ctx)
      |> assign(:names, EditorTree.section_names())

    ~H"""
    <div id="pipeline-steps">
      <div class={[column_header_class(), "mb-4"]} data-editor-header>
        <h4 class="text-sm font-medium text-gray-700 dark:text-gray-300">Steps</h4>
        <.column_collapse
          column="pipeline"
          class="ml-auto"
          label="Pipeline"
          icon="hero-chevron-double-right"
        />
      </div>

      <p
        :if={@variables_licensed?}
        id="pipeline-steps-variables-hint"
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
        id="pipeline-var-reads"
        class="-mt-2 mb-4 flex flex-wrap items-center gap-1 text-xs text-gray-600 dark:text-gray-300"
      >
        <span class="font-medium">Reads variables:</span>
        <code
          :for={name <- @var_refs.reads}
          id={"pipeline-var-read-#{name}"}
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
              do: "bg-amber-100 text-amber-800 dark:bg-amber-900/40 dark:text-amber-300",
              else: "bg-gray-100 text-gray-700 dark:bg-gray-800 dark:text-gray-300"
            )
          ]}
        >
          {name}<span :if={name in @var_refs.unknown}> · not written here</span>
        </code>
      </p>

      <%!-- The outputs the steps read of earlier steps (`Pipelines.StepOutputs`):
           what a step leaves for the ones after it. A step that reads
           one not before it is refused on save (`Pipelines.FlowCheck`). --%>
      <p
        :if={@step_refs.reads != [] or @step_refs.any?}
        id="pipeline-step-reads"
        class="-mt-2 mb-4 flex flex-wrap items-center gap-1 text-xs text-gray-600 dark:text-gray-300"
      >
        <span class="font-medium">Reads step outputs:</span>
        <code
          :for={ref <- @step_refs.reads}
          id={"pipeline-step-read-#{String.replace(ref, ".", "-")}"}
          class="px-1.5 py-0.5 rounded font-mono bg-gray-100 text-gray-700 dark:bg-gray-800 dark:text-gray-300"
        >
          {ref}
        </code>
        <span
          :if={@step_refs.any?}
          id="pipeline-step-read-any"
          title="A script reaches steps by a name it computes at run time, so it may read any earlier step"
          class="px-1.5 py-0.5 rounded bg-gray-100 text-gray-700 dark:bg-gray-800 dark:text-gray-300"
        >
          any step (a script picks it at run time)
        </span>
      </p>

      <%!-- Each section: a coloured rail down its left edge and a header
           that sticks under the Steps header while its steps scroll by
           (`top-[5.75rem]` = the editor heading's 3rem + the column
           header's 2.75rem; `xl:top-11` where the column scrolls on its
           own and the column header sits at 0). z-[5] keeps it over the
           cards and under the column header (z-10). --%>
      <div class="space-y-6">
        <%= for name <- @names do %>
          <section
            id={"pipeline-section-#{name}"}
            data-section={name}
            data-state={name == "implementation" && @ctx.pivot_state}
            class={["space-y-2 border-l-4 pl-3", section_style(name, :rail)]}
          >
            <%!-- The whole header line folds the section on a click and
               darkens on hover; the chevron is the keyboard control, and
               the picker opts out (`add_row/1`'s empty command), since
               LiveView hands a click to the closest bound element only. --%>
            <div
              id={"pipeline-section-#{name}-header"}
              phx-click="toggle_section_collapsed"
              phx-value-name={name}
              phx-target={@myself}
              class={[
                "sticky top-[5.75rem] xl:top-11 z-[5] -ml-3 pl-3 pr-2 py-1.5 border-b flex flex-wrap items-start gap-x-3 gap-y-1.5 cursor-pointer select-none hover:brightness-95 dark:hover:brightness-125",
                section_style(name, :head)
              ]}
            >
              <button
                type="button"
                id={"pipeline-section-#{name}-collapse"}
                phx-click="toggle_section_collapsed"
                phx-value-name={name}
                phx-target={@myself}
                aria-controls={"pipeline-section-#{name}-body"}
                aria-expanded={to_string(name not in @collapsed_sections)}
                aria-label={"#{section_title(name)} steps"}
                title={
                  if name in @collapsed_sections,
                    do: "Expand this section",
                    else: "Collapse this section"
                }
                class="mt-0.5 p-0.5 -ml-0.5 -mr-1.5 text-gray-500 hover:text-gray-800 dark:text-gray-300 dark:hover:text-white"
              >
                <.icon
                  name="hero-chevron-right"
                  class={[
                    "w-3.5 h-3.5 transition-transform",
                    name not in @collapsed_sections && "rotate-90"
                  ]}
                />
              </button>
              <div id={"pipeline-section-#{name}-head"} class="min-w-0 flex-1 basis-56">
                <h4 class={[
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
                    id={"pipeline-section-#{name}-count"}
                    class="ml-1 inline-flex shrink-0 items-center px-1.5 py-0.5 rounded text-xs font-medium bg-white/70 text-gray-700 dark:bg-gray-700 dark:text-gray-200"
                  >
                    {node_count(Map.get(@sections, name, []))}
                  </span>
                  <%!-- Folded: who is inside and what just happened there,
                       on the title's line, never a line of their own. --%>
                  <.folded_signals
                    :if={name in @collapsed_sections}
                    dom={"pipeline-section-#{name}"}
                    region={{:section, name}}
                    ctx={@ctx}
                  />
                </h4>
                <p class="text-xs text-gray-600 dark:text-gray-300">{section_note(name)}</p>
              </div>
              <%!-- The section's picker lives here, in the header that stays
                 in view, so a node can be added however far its list
                 scrolls; nested lists keep theirs at their foot.
                 Implementation has none while it holds the pivot. --%>
              <.add_row
                :if={name not in @ctx.pivot_lists}
                list_key={name}
                dom={EditorTree.dom(name)}
                section={EditorTree.side_of_list(@sections, name)}
                ctx={@ctx}
              />
            </div>
            <div id={"pipeline-section-#{name}-body"} class={name in @collapsed_sections && "hidden"}>
              <.node_list
                nodes={Map.get(@sections, name, [])}
                list_key={name}
                list_path={name}
                section={EditorTree.side_of_list(@sections, name)}
                ctx={@ctx}
                pickers={:none}
              />
              <.callout
                :if={name == "implementation" and @ctx.pivot_state == "empty"}
                id="pipeline-implementation-empty"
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

  # Implementation's state (`#pipeline-section-implementation`'s
  # `data-state`): the pivot's kind, else `none` when an own step can make
  # the response (`Runner.produces_response?/1`), else `empty`.
  defp pivot_state(sections) do
    case EditorTree.pivot_kind(sections) do
      kind when kind in ["continue", "upstream"] ->
        kind

      nil ->
        implementation = sections |> stored_sections() |> Map.get("implementation", [])
        if Runner.produces_response?(implementation), do: "none", else: "empty"
    end
  end

  # The list whose picker offers Continue and Upstream (`pivot_place?/2`),
  # or nil: an empty Implementation, the empty steps of a Try that is its
  # only node, and the empty steps of a cache that is its only node or
  # that Try's only step (there Upstream only: `cache_place?/1`).
  defp pivot_place(sections) do
    case Map.get(sections, "implementation", []) do
      [] -> "implementation"
      [%{kind: :try, steps: [], key: key}] -> key <> "/try"
      [%{kind: :cache, steps: [], key: key}] -> key <> "/cache"
      [%{kind: :try, steps: [%{kind: :cache, steps: [], key: key}]}] -> key <> "/cache"
      _other -> nil
    end
  end

  # Whether a pivot place is a cache's steps, where Continue is not
  # offered: a cache wraps an Upstream, never a Continue (`FlowCheck`).
  defp cache_place?(list_key), do: is_binary(list_key) and String.ends_with?(list_key, "/cache")

  # The ids of the pipeline's caches, as they are or will be on save, for
  # a Store step's Invalidate (`StoreEditor`).
  defp cache_ids(sections, info) do
    for {%{kind: :cache} = node, _list, _index} <- EditorTree.walk(sections),
        id = get_in(info, [node.key, :id]),
        is_binary(id),
        do: id
  end

  # The list keys that hold the pivot alone (`pivot_list?/2`): no picker
  # there, and no drop.
  defp pivot_lists(sections), do: EditorTree.pivot_lists(sections)

  # On a folded section's or container card's header: chips of the others
  # inside it (`EditingInside.clients_inside/3`) and the note of what one
  # of them just did there. One line of a fixed height that cuts off what
  # does not fit, so the header keeps its size.
  attr :dom, :string, required: true
  attr :region, :any, required: true
  attr :ctx, :map, required: true

  defp folded_signals(assigns) do
    assigns =
      assign(
        assigns,
        :inside,
        EditingInside.clients_inside(assigns.ctx.collab, assigns.ctx.places, assigns.region)
      )

    ~H"""
    <span class="flex h-5 min-w-0 flex-[0_1000_auto] items-center gap-1 overflow-hidden">
      <EditingPresence.chips id={"#{@dom}-editing-inside"} clients={@inside} where="inside" />
      <.folded_note dom={@dom} region={@region} ctx={@ctx} />
    </span>
    """
  end

  attr :dom, :string, required: true
  attr :region, :any, required: true
  attr :ctx, :map, required: true

  defp folded_note(assigns) do
    assigns = assign(assigns, :note, Map.get(assigns.ctx.notes, assigns.region))

    ~H"""
    <span
      :if={@note}
      id={"#{@dom}-editing-note"}
      data-note-id={@note.id}
      role="status"
      class={[
        "inline-flex h-5 min-w-0 flex-[0_1000_auto] items-center gap-1 px-2 rounded-full text-xs leading-none font-medium text-white whitespace-nowrap overflow-hidden",
        @note.color
      ]}
    >
      <span class="truncate">
        {@note.text}<code :if={@note.code} class="ml-1 font-mono">{@note.code}</code>
      </span>
    </span>
    """
  end

  defp node_count([]), do: "no steps"
  defp node_count([_]), do: "1 step"
  defp node_count(nodes), do: "#{length(nodes)} steps"

  defp section_title(name), do: Map.fetch!(@section_titles, name)
  defp section_note(name), do: Map.fetch!(@section_notes, name)
  defp section_style(name, part), do: @section_styles |> Map.fetch!(name) |> Map.fetch!(part)

  # A list of nodes (a section, a branch, an otherwise, a try's body, a
  # catch), a drop target of the `SortableNodes` hook, and its pickers.
  attr :nodes, :list, required: true
  attr :list_key, :string, required: true
  attr :list_path, :string, required: true
  attr :section, :string, required: true
  attr :ctx, :map, required: true
  # `:foot` renders the list's pickers under it; `:none` leaves them to
  # the caller (a section renders them in its sticky header).
  attr :pickers, :atom, default: :foot

  defp node_list(assigns) do
    assigns =
      assigns
      |> assign(:dom, EditorTree.dom(assigns.list_path))
      |> assign(:last, length(assigns.nodes) - 1)

    ~H"""
    <div class="space-y-2">
      <p
        :if={@nodes == []}
        id={"pipeline-list-#{@dom}-empty"}
        class="text-xs text-gray-500 dark:text-gray-300"
      >
        No steps.
      </p>
      <%!-- A list that holds the pivot alone takes no drop. --%>
      <div
        id={"pipeline-list-#{@dom}"}
        data-node-list={@list_key}
        data-list-path={@list_path}
        data-read-only={to_string(@ctx.read_only or @list_key in @ctx.pivot_lists)}
        phx-hook="SortableNodes"
        phx-target={@ctx.myself}
        class="space-y-3 min-h-2"
      >
        <.node_card
          :for={{node, index} <- Enum.with_index(@nodes)}
          node={node}
          index={index}
          last?={index == @last}
          section={@section}
          ctx={@ctx}
        />
      </div>
      <.add_row
        :if={@pickers == :foot and @list_key not in @ctx.pivot_lists}
        list_key={@list_key}
        dom={@dom}
        section={@section}
        ctx={@ctx}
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

  defp add_row(assigns) do
    %{ctx: ctx, list_key: list_key} = assigns
    pivots = offered_pivots(ctx, list_key)

    assigns =
      assigns
      |> assign(:pivots, pivots)
      |> assign(:plugins, offered_plugins(ctx, assigns.section))

    ~H"""
    <div
      id={"pipeline-add-#{@dom}"}
      phx-click={%JS{}}
      class="flex flex-wrap items-center gap-2 cursor-default"
    >
      <select
        id={"pipeline-add-step-#{@dom}"}
        phx-hook="ResetPicker"
        name={"add_step[#{@list_key}]"}
        phx-change="add_step"
        phx-target={@ctx.myself}
        aria-label="Add step"
        class="peer px-2 py-1 text-xs border border-gray-300 rounded hover:border-gray-400 focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white dark:hover:border-gray-500"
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
        </optgroup>
      </select>
      <%!-- While the add is in flight LiveView marks the select
           `phx-change-loading`; the indicator fades in after 200 ms, so a
           quick add never flickers. --%>
      <span
        id={"pipeline-add-step-#{@dom}-adding"}
        aria-hidden="true"
        class="inline-flex items-center text-xs text-gray-500 dark:text-gray-300 opacity-0 transition-opacity duration-0 peer-[.phx-change-loading]:opacity-100 peer-[.phx-change-loading]:delay-200"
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
      value={@plugin.__plugin__().id}
      data-outside={Catalogue.side_effect?(@plugin) && "true"}
      title={
        if Catalogue.side_effect?(@plugin),
          do: "#{@plugin.__plugin__().description} Reaches outside the proxy.",
          else: @plugin.__plugin__().description
      }
    >
      {@plugin.__plugin__().name}{if Catalogue.side_effect?(@plugin), do: " ↗"}
    </option>
    """
  end

  # The pivots a picker on `list_key` offers: Continue and Upstream where
  # a pivot may stand alone (`pivot_place/1`), Upstream not while the host
  # reaches only an answer-only site, Continue not in a cache; none
  # elsewhere.
  defp offered_pivots(%{pivot_place: list_key} = ctx, list_key) do
    ctx.available
    |> Enum.filter(&(pivot_plugin?(&1) and pivot_fits?(&1.__plugin__().id, ctx.site, list_key)))
    |> Enum.sort_by(&(&1.__plugin__().id != "continue"))
  end

  defp offered_pivots(_ctx, _list_key), do: []

  # The plugins a picker on `side` offers: those of its side, never a
  # pivot (`offered_pivots/2` adds those where one may stand).
  defp offered_plugins(ctx, side),
    do:
      Enum.filter(
        ctx.available,
        &(not pivot_plugin?(&1) and Plugins.allowed_in?(&1, plugin_side(side)))
      )

  # The small outlined buttons of a container (Add branch, Add otherwise,
  # Add catch).
  defp add_button_class,
    do:
      "inline-flex items-center gap-1 px-2 py-1 text-xs font-medium rounded border border-gray-300 text-gray-700 hover:bg-gray-100 dark:border-gray-600 dark:text-gray-200 dark:hover:bg-gray-700"

  # Whether a node is the pivot or the Try or cache around it.
  defp pinned?(node, ctx) do
    node.key == ctx.pivot_key or (ctx.pivot_try != nil and node.key == ctx.pivot_try.key) or
      (ctx.pivot_cache != nil and node.key == ctx.pivot_cache.key)
  end

  # One node's card: a plugin step, a choice or a try.
  attr :node, :map, required: true
  attr :index, :integer, required: true
  attr :last?, :boolean, required: true
  attr :section, :string, required: true
  attr :ctx, :map, required: true

  defp node_card(assigns) do
    %{node: node, ctx: ctx} = assigns
    info = Map.get(ctx.info, node.key, %{id: nil, path: node.key})

    error? =
      Map.has_key?(ctx.step_errors, node.key) or Map.has_key?(ctx.field_errors, node.key) or
        Map.has_key?(ctx.live_errors, node.key)

    assigns =
      assigns
      |> assign(:path, info.path)
      |> assign(:dom, "pipeline-step-" <> EditorTree.dom(info.path))
      |> assign(:effective_id, info.id)
      |> assign(:error?, error?)
      |> assign(:collapsed?, Map.get(node, :collapsed, false) and not error?)
      |> assign(:enabled?, node_enabled?(node))
      # The pivot and the Try and cache around it stay where they are: no
      # drag handle, no move up or down.
      |> assign(:pinned?, pinned?(node, ctx))
      |> assign(
        :accent,
        EditingPresence.node_accent(ctx.collab, Map.get(node, :doc_id), ring: not error?)
      )

    ~H"""
    <div
      id={@dom}
      data-pipeline-step
      data-node-item
      data-node-key={@node.key}
      data-editing-node={Map.get(@node, :doc_id)}
      data-node-kind={@node.kind}
      data-plugin={Map.get(@node, :plugin)}
      data-path={@path}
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
            <.icon
              name="hero-chevron-right"
              class={["w-3.5 h-3.5 transition-transform", not @collapsed? && "rotate-90"]}
            />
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
          <.folded_signals
            :if={@collapsed? and @node.kind != :step}
            dom={@dom}
            region={{:card, @node.key}}
            ctx={@ctx}
          />
          <.folded_note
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
            class="inline-block min-w-[2rem] shrink-[3] truncate whitespace-nowrap px-1.5 py-0.5 rounded text-xs font-medium bg-gray-200 text-gray-700 dark:bg-gray-700 dark:text-gray-200"
          >
            Disabled
          </span>
          <span
            :if={@node.kind == :step and Map.get(@node, :on_error) == "continue"}
            id={"#{@dom}-continues"}
            title="Goes on after a failure: a failure of this step is recorded and the exchange goes on"
            class="inline-block min-w-[2rem] shrink-[3] truncate whitespace-nowrap px-1.5 py-0.5 rounded text-xs font-medium bg-amber-100 text-amber-800 dark:bg-amber-900/40 dark:text-amber-200"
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
            disabled={@index == 0}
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
            disabled={@last?}
            aria-label={"Move #{@effective_id} down"}
            class="p-1 text-gray-600 hover:text-gray-900 disabled:opacity-30 dark:text-gray-300 dark:hover:text-white"
          >
            <.icon name="hero-arrow-down" class="h-3 w-3" />
          </button>
          <.step_enabled_switch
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
            data-confirm={
              @node.kind != :step && "Remove this #{node_name(@node)} and everything in it?"
            }
            aria-label={"Remove #{@effective_id}"}
            class="p-1 text-red-600 hover:text-red-700 dark:text-red-400 dark:hover:text-red-300"
          >
            <.icon name="hero-trash" class="h-3 w-3" />
          </button>
        </div>
      </div>

      <%!-- An error about a From or To shows at its row instead. --%>
      <.step_errors
        id={"#{@dom}-errors"}
        errors={
          @ctx.step_errors
          |> node_errors(@ctx.live_errors)
          |> settings_errors(@node.key)
          |> Enum.reject(&LocationPicker.role_of_error/1)
        }
      />

      <.step_run
        :if={@node.kind == :step and side_effect?(@node.plugin) and is_binary(@effective_id)}
        step_id={@effective_id}
        run={@ctx.run}
        myself={@ctx.myself}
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
        <.step_meta
          dom={@dom}
          node={Map.get(@node, :doc_id)}
          collab={@ctx.collab}
          error?={Map.has_key?(@ctx.field_errors, @node.key)}
        >
          <.step_id_field
            dom={@dom}
            node={@node}
            placeholder={@effective_id}
            error={field_error(@ctx.field_errors, @node.key, :id)}
            collab={@ctx.collab}
            myself={@ctx.myself}
          />
          <.step_description_field
            dom={@dom}
            node={@node}
            error={field_error(@ctx.field_errors, @node.key, :description)}
            collab={@ctx.collab}
            myself={@ctx.myself}
          />
        </.step_meta>

        <%= case @node.kind do %>
          <% :step -> %>
            <.step_body
              node={@node}
              dom={@dom}
              section={@section}
              ctx={@ctx}
              effective_id={@effective_id}
            />
          <% :choice -> %>
            <.choice_body node={@node} dom={@dom} path={@path} section={@section} ctx={@ctx} />
          <% :try -> %>
            <.try_body node={@node} dom={@dom} path={@path} section={@section} ctx={@ctx} />
          <% :cache -> %>
            <.cache_body node={@node} dom={@dom} path={@path} section={@section} ctx={@ctx} />
        <% end %>
      </div>
    </div>
    """
  end

  # The upstream call in the pivot's card, drawn by
  # `PreviewPanel.upstream_node/1` as in the preview (`title` nil on an
  # Upstream card, whose title says it). On a Continue card (`kind`
  # `:continue`) it is "Inner pipelines, then the upstream", the response
  # After runs on, with no call of its own. For an Upstream, Call upstream now
  # (Call again once called; not when a step answers locally; confirmed
  # for a method that is not safe) and, once called, Use the recording
  # again (Forget).
  attr :run, :map, required: true
  attr :myself, :any, required: true
  attr :title, :string, default: "Upstream"
  attr :kind, :atom, default: :upstream

  defp upstream_node(assigns) do
    %{run: run} = assigns
    key = PreviewUpstream.key()
    upstream = run.upstream

    assigns =
      assigns
      |> assign(:upstream, upstream)
      |> assign(:running?, run.running == key)
      |> assign(:called?, is_map(upstream) and upstream.state == "called")
      |> assign(:callable?, is_map(upstream) and upstream.playable? == true)
      |> assign(:hold_max, in_memory_hold_max_bytes())
      |> assign(
        :error,
        case run.run_error do
          %{step_id: ^key, message: message} -> message
          _other -> upstream && Map.get(upstream, :play_error)
        end
      )

    ~H"""
    <PreviewPanel.upstream_node
      id="pipeline-upstream-node"
      prefix="pipeline-upstream"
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
          id="pipeline-upstream-call"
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
          class="inline-flex items-center px-2 py-0.5 font-medium rounded-md border border-gray-300 bg-white text-gray-700 hover:bg-gray-100 disabled:opacity-50 disabled:cursor-not-allowed dark:border-gray-600 dark:bg-gray-800 dark:text-gray-200 dark:hover:bg-gray-700"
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
          id="pipeline-upstream-forget"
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
          id="pipeline-upstream-cut-call"
          phx-click="run_step"
          phx-value-step-id={PreviewUpstream.key()}
          phx-target={@myself}
          disabled={not is_nil(@run.running)}
          data-confirm={
            not @upstream.safe_method? &&
              "This sends #{PreviewPanel.upstream_call(@upstream.forwarded)} to the upstream again. Continue?"
          }
          title="Send the request as the steps above leave it to the upstream, and run the steps below on its response"
          class="inline-flex items-center px-2 py-0.5 font-medium rounded-md border border-gray-300 bg-white text-gray-700 hover:bg-gray-100 disabled:opacity-50 disabled:cursor-not-allowed dark:border-gray-600 dark:bg-gray-800 dark:text-gray-200 dark:hover:bg-gray-700"
        >
          <%= if @running? do %>
            <.icon name="hero-arrow-path" class="w-3.5 h-3.5 mr-1 animate-spin" /> Calling…
          <% else %>
            <.icon name="hero-play" class="w-3.5 h-3.5 mr-1" /> Call upstream now
          <% end %>
        </button>
        <span>
          gets the whole response, up to {ReactiveProxyWeb.CoreComponents.format_bytes(@hold_max)}, and the preview runs the steps below on it.
        </span>
      </:cut_action>
      <p
        :if={@error}
        id="pipeline-upstream-call-error"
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

  # A step that reaches outside: what its dry run uses
  # (`PipelineExecutionComponents.output_state_badge/1`), Run (Run again
  # once it has an output) and Use the recorded call (editors only), the
  # error of the last try, then the output saved for it, as the preview
  # judges it (`card_outputs/2`), with why it is stale. Under the card's header, so a
  # collapsed card shows it too.
  attr :step_id, :string, required: true
  attr :run, :map, required: true
  attr :myself, :any, required: true

  defp step_run(assigns) do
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
      id={"pipeline-step-run-row-#{@step_id}"}
      class="mb-2 space-y-1 rounded border border-gray-200 bg-gray-50 px-2 py-1.5 text-xs dark:border-gray-700 dark:bg-gray-900/40"
    >
      <div class="flex flex-wrap items-center gap-2">
        <PipelineExecutionComponents.output_state_badge
          id={"pipeline-step-state-#{@step_id}"}
          saved={@saved}
        />
        <button
          :if={not @run.read_only}
          type="button"
          id={"pipeline-step-run-#{@step_id}"}
          phx-click="run_step"
          phx-value-step-id={@step_id}
          phx-target={@myself}
          disabled={not @run.can_run or not is_nil(@run.running)}
          data-running={@running? && "true"}
          title={
            cond do
              not @run.can_run ->
                "Save the pipeline first: a step's run output is kept on the saved pipeline"

              @running? ->
                "Sending the step's call"

              true ->
                "Send this step's call for real, record it, and keep its output for later previews"
            end
          }
          class="inline-flex items-center px-2 py-0.5 font-medium rounded-md border border-gray-300 bg-white text-gray-700 hover:bg-gray-100 disabled:opacity-50 disabled:cursor-not-allowed dark:border-gray-600 dark:bg-gray-800 dark:text-gray-200 dark:hover:bg-gray-700"
        >
          <%= if @running? do %>
            <.icon name="hero-arrow-path" class="w-3.5 h-3.5 mr-1 animate-spin" /> Running…
          <% else %>
            <.icon name="hero-play" class="w-3.5 h-3.5 mr-1" /> {if @saved,
              do: "Run again",
              else: "Run"}
          <% end %>
        </button>
        <button
          :if={not @run.read_only and @recorded?}
          type="button"
          id={"pipeline-step-run-use-recorded-#{@step_id}"}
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
        id={"pipeline-step-run-error-#{@step_id}"}
        role="alert"
        class="text-red-700 dark:text-red-400 break-words"
      >
        {@error}
      </p>
      <PreviewPanel.saved_output
        :if={@saved}
        ids={
          %{
            line: "pipeline-step-output-#{@step_id}",
            stale_reason: "pipeline-step-stale-reason-#{@step_id}",
            exchange: "pipeline-step-output-exchange-#{@step_id}",
            dropped: "pipeline-step-output-dropped-#{@step_id}"
          }
        }
        saved={@saved}
        current_user={@run.current_user}
      >
        <:actions>
          <button
            :if={not @run.read_only}
            type="button"
            id={"pipeline-step-output-forget-#{@step_id}"}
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

  # The response header names of a step's played call or saved output
  # (its record, `SavedStepOutputs.shown/2`), for a To row's key suggestions;
  # [] when it has none. Names only, never values.
  defp played_header_names(%{outputs: %{} = outputs}, step_id) when is_binary(step_id) do
    case get_in(outputs, [step_id, :record, "response", "headers"]) do
      headers when is_list(headers) -> for [name, _value] <- headers, is_binary(name), do: name
      _none -> []
    end
  end

  defp played_header_names(_run, _step_id), do: []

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
    case Plugins.fetch(plugin_id) do
      {:ok, module} -> Catalogue.side_effect?(module)
      _error -> false
    end
  end

  defp side_effect?(_plugin_id), do: false

  # Per node key, the earlier steps whose outputs it may read
  # (`EditorTree.steps_before/2`), as the location picker and the `step`
  # condition offer them: `%{id, outputs}`, the id it has or gets on save
  # (`node_info/2`) and its plugin's `outputs/0`. A step without an id or
  # whose plugin has no outputs is left out.
  defp readable_steps(sections, info) do
    readable =
      Enum.reduce(EditorTree.walk(sections), %{}, fn
        {%{kind: :step} = node, _list, _index}, acc ->
          case readable_step(node, info) do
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

  defp readable_step(node, info) do
    with %{id: id} when is_binary(id) and id != "" <- Map.get(info, node.key),
         {:ok, plugin} <- Plugins.fetch(node.plugin),
         [_ | _] = outputs <- plugin.outputs() do
      %{id: id, outputs: Enum.map(outputs, &Map.take(&1, [:name, :label, :keyed?, :kind]))}
    else
      _none -> nil
    end
  end

  defp node_name(%{kind: :choice}), do: "Choice"
  defp node_name(%{kind: :try}), do: "Try"
  defp node_name(%{kind: :cache}), do: "Cache"
  defp node_name(%{plugin: plugin}), do: plugin_name(plugin)

  # The fields each subsection of a card holds, as `data-editing-field`
  # marks them inside it: who is in one of them shows on the subsection's
  # heading line (`disclosure/1`, `section_toggle/1`). A plugin's
  # Configuration holds its settings, one field; its Help holds none.
  @meta_fields ["step_id", "description"]
  @advanced_fields ["on_error", "timeout_ms"]
  @settings_fields ["settings"]

  # A plugin step's body: its error policy and timeout, then its plugin's
  # editor, or why it has none.
  attr :node, :map, required: true
  attr :dom, :string, required: true
  attr :section, :string, required: true
  attr :ctx, :map, required: true
  attr :effective_id, :string, default: nil

  defp step_body(assigns) do
    %{node: node, section: section} = assigns

    assigns =
      assigns
      |> assign(:settings, editor_settings(node.plugin, node.settings, section))
      |> assign(:stoppable?, stoppable?(node.plugin, node.settings, section))
      |> assign(:played_header_names, played_header_names(assigns.ctx.run, assigns.effective_id))
      |> assign(:node_id, Map.get(node, :doc_id))

    # Who is in the step's settings, for its editor's Configuration line
    # (`section_toggle/1`); the Advanced line's fields are the card's own.
    assigns =
      assigns
      |> assign(:editing_in, %{
        node: assigns.node_id,
        clients: EditingPresence.in_fields(assigns.ctx.collab, assigns.node_id, @settings_fields)
      })
      |> assign(:advanced_fields, @advanced_fields)

    ~H"""
    <%= case step_state(@node.plugin) do %>
      <% {:ok, plugin} when plugin in [Plugins.Continue, Plugins.Upstream] -> %>
        <%!-- A pivot has no settings: its card shows the call, not the
             plugin's description, which the title already names. --%>
        <.upstream_node
          :if={@node.key == @ctx.pivot_key}
          run={@ctx.run}
          myself={@ctx.myself}
          title={if @node.plugin == "upstream", do: nil, else: "Inner pipelines, then the upstream"}
          kind={if @node.plugin == "upstream", do: :upstream, else: :continue}
        />
        <%!-- The bare pivot Upstream (in Implementation or its Try) can
             take a response cache around it in one click; Continue
             cannot be cached. --%>
        <div
          :if={
            @node.key == @ctx.pivot_key and @node.plugin == "upstream" and
              is_nil(@ctx.pivot_cache) and not @ctx.read_only
          }
          class="mt-2 flex items-center gap-2"
        >
          <button
            type="button"
            id="pipeline-upstream-add-cache"
            phx-click="cache_upstream"
            phx-target={@ctx.myself}
            title="Wrap this Upstream in a cache container: a response cache, which replays the upstream's response on a hit"
            class="inline-flex items-center gap-1 px-2 py-1 text-xs font-medium text-indigo-700 dark:text-indigo-300 border border-indigo-300 dark:border-indigo-700 rounded hover:bg-indigo-50 dark:hover:bg-gray-700"
          >
            <.icon name="hero-circle-stack" class="w-3.5 h-3.5" /> Cache its response
          </button>
        </div>
      <% {:ok, plugin} -> %>
        <%!-- A step's settings are one field (they travel as one
             `set_settings`): the fieldset marks the plugin's whole editor
             as that field, and the others in it show on its Configuration
             line (`editing_in`, `section_toggle/1`), or above it for an
             editor without one (`data-settings-heading` hides these). --%>
        <fieldset
          id={"#{@dom}-step-settings"}
          data-editing-node={Map.get(@node, :doc_id)}
          data-editing-field="settings"
          class="group/settings relative min-w-0 border-0 p-0 m-0"
        >
          <EditingPresence.in_field
            collab={@ctx.collab}
            node={Map.get(@node, :doc_id)}
            field="settings"
            class="right-0 top-0 group-has-[[data-settings-heading]]/settings:hidden"
            overlay
          />
          <.live_component
            module={step_editor(plugin)}
            id={"pipeline-step-editor-#{@node.key}"}
            prefix={@dom}
            node_key={@node.key}
            plugin={@node.plugin}
            section={@section}
            settings={@settings}
            errors={settings_errors(@ctx.step_errors, @node.key)}
            tenant_id={@ctx.tenant_id}
            read_only={@ctx.read_only}
            json_paths={@ctx.json_paths}
            name_hints={@ctx.name_hints}
            played_header_names={@played_header_names}
            step_input?={@ctx.step_input?}
            input_as_recorded?={MapSet.member?(@ctx.as_recorded, @node.key)}
            starter={Map.get(@node, :generated)}
            pipelines={@ctx.call_targets}
            pipeline_id={@ctx.pipeline_id}
            calls_back={@ctx.calls_back}
            granted_proxy_users={@ctx.granted_proxy_users}
            editing_in={@editing_in}
            steps_before={Map.get(@ctx.steps_before, @node.key, [])}
            cache_ids={@ctx.cache_ids}
            notify={@ctx.myself}
          />
        </fieldset>
        <.body_transformations_off_note
          :if={@node.key == @ctx.body_note_key and not @ctx.body_transformations?}
          dom={@dom}
          tenant_id={@ctx.tenant_id}
          over_limit={@ctx.over_limit}
        />
        <.skipped_entries dom={@dom} skipped={step_skipped(@node)} />
      <% {:unlicensed, plugin} -> %>
        <div id={"#{@dom}-unlicensed"} class="text-sm space-y-1">
          <p class="text-gray-700 dark:text-gray-300">{plugin.describe(@node.settings)}</p>
          <p class="text-xs text-gray-500 dark:text-gray-300">
            This installation's licence does not include {plugin.__plugin__().name}, so this step is not applied. It is kept as it is when the pipeline is saved; remove it to drop it.
          </p>
        </div>
      <% :unavailable -> %>
        <p id={"#{@dom}-unavailable"} class="text-xs text-gray-500 dark:text-gray-300">
          The plugin "{@node.plugin}" is not installed, so this step is not applied. Remove it to save the pipeline.
        </p>
    <% end %>

    <%!-- The error policy and the timeout, behind an "Advanced" toggle
         like Id & description, under the plugin's own form: the card
         header's badge still says when a step continues on failure, so
         the policy stays in view folded. --%>
    <.disclosure
      id={"#{@dom}-advanced"}
      label="Advanced"
      error?={not is_nil(field_error(@ctx.field_errors, @node.key, :timeout_ms))}
      class="mt-2"
      node={@node_id}
      fields={@advanced_fields}
      clients={EditingPresence.in_fields(@ctx.collab, @node_id, @advanced_fields)}
    >
      <div class="flex flex-wrap items-end gap-3">
        <div>
          <label
            for={"#{@dom}-on-error"}
            class="block text-xs font-medium text-gray-600 dark:text-gray-300"
          >
            On failure
          </label>
          <select
            id={"#{@dom}-on-error"}
            name={"step_on_error[#{@node.key}]"}
            data-editing-node={@node_id}
            data-editing-field="on_error"
            phx-change="set_step_on_error"
            phx-target={@ctx.myself}
            title="Fail: the error goes to the nearest try, else On error, else the exchange fails. Go on: the failure is recorded and the exchange goes on."
            class="mt-1 px-2 py-1 text-xs border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
          >
            <%!-- Worded apart from the Continue step, which hands the
                 exchange to the next pipeline. --%>
            <option value="fail" selected={Map.get(@node, :on_error) != "continue"}>
              on failure: fail
            </option>
            <option value="continue" selected={Map.get(@node, :on_error) == "continue"}>
              on failure: go on
            </option>
          </select>
        </div>
        <div :if={@stoppable?} class="relative">
          <label
            for={"#{@dom}-timeout"}
            class="block text-xs font-medium text-gray-600 dark:text-gray-300"
          >
            Timeout (ms)
          </label>
          <input
            type="number"
            id={"#{@dom}-timeout"}
            name={"step_timeout[#{@node.key}]"}
            value={Map.get(@node, :timeout_ms)}
            data-editing-node={Map.get(@node, :doc_id)}
            data-editing-field="timeout_ms"
            min="1"
            max="600000"
            placeholder="10000"
            phx-change="set_step_timeout"
            phx-target={@ctx.myself}
            phx-debounce="300"
            class="mt-1 w-28 px-2 py-1 text-xs border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
          />
          <EditingPresence.in_field
            collab={@ctx.collab}
            node={Map.get(@node, :doc_id)}
            field="timeout_ms"
          />
        </div>
      </div>
    </.disclosure>
    """
  end

  # A choice: its branches, each with its When conditions and steps, then
  # Add branch and the Otherwise list.
  attr :node, :map, required: true
  attr :dom, :string, required: true
  attr :path, :string, required: true
  attr :section, :string, required: true
  attr :ctx, :map, required: true

  defp choice_body(assigns) do
    assigns =
      assigns
      |> assign(:types, ConditionEditor.node_types(assigns.section))
      |> assign(:last_branch, length(assigns.node.branches) - 1)
      |> assign(:meta_fields, @meta_fields)

    ~H"""
    <div class="space-y-3">
      <p class="text-xs text-gray-500 dark:text-gray-300">
        Runs the first branch whose conditions all hold, else Otherwise.
      </p>
      <div
        :for={{branch, i} <- Enum.with_index(@node.branches)}
        id={"#{@dom}-branch-#{i}"}
        data-branch={branch.key}
        data-collapsed={Map.get(branch, :collapsed, false) && "true"}
        class="pl-3 border-l-2 border-indigo-300 dark:border-indigo-700 space-y-2"
      >
        <div class="flex items-center justify-between gap-2">
          <.part_header
            dom={"#{@dom}-branch-#{i}"}
            part={branch}
            label={"Branch #{i + 1}"}
            id_text={branch_id(branch)}
            summary={part_summary(branch)}
            ctx={@ctx}
          />
          <button
            type="button"
            id={"#{@dom}-branch-#{i}-remove"}
            phx-click="remove_branch"
            phx-value-key={@node.key}
            phx-value-branch={branch.key}
            phx-target={@ctx.myself}
            disabled={@last_branch == 0}
            title={if @last_branch == 0, do: "A choice needs a branch", else: "Remove this branch"}
            aria-label={"Remove branch #{i + 1}"}
            class="p-1 text-red-600 hover:text-red-700 disabled:opacity-30 dark:text-red-400 dark:hover:text-red-300"
          >
            <.icon name="hero-trash" class="h-3 w-3" />
          </button>
        </div>
        <div
          id={"#{@dom}-branch-#{i}-body"}
          class={["space-y-2", Map.get(branch, :collapsed, false) && "hidden"]}
        >
          <.disclosure
            id={"#{@dom}-branch-#{i}-meta"}
            label="Id & description"
            class="mb-1"
            node={Map.get(branch, :eid)}
            fields={@meta_fields}
            clients={EditingPresence.in_fields(@ctx.collab, Map.get(branch, :eid), @meta_fields)}
          >
            <.branch_id_field
              dom={"#{@dom}-branch-#{i}"}
              branch={branch}
              collab={@ctx.collab}
              myself={@ctx.myself}
            />
            <.branch_description_field
              dom={"#{@dom}-branch-#{i}"}
              branch={branch}
              collab={@ctx.collab}
              myself={@ctx.myself}
            />
          </.disclosure>
          <.when_conditions
            dom={"#{@dom}-branch-#{i}"}
            owner={branch.key}
            conditions={branch.conditions}
            types={@types}
            steps_before={Map.get(@ctx.steps_before, @node.key, [])}
            ctx={@ctx}
          />
          <.node_list
            nodes={branch.steps}
            list_key={branch.key}
            list_path={"#{@path}/branch:#{i}"}
            section={@section}
            ctx={@ctx}
          />
        </div>
      </div>

      <div class="flex flex-wrap gap-2">
        <button
          type="button"
          id={"#{@dom}-add-branch"}
          phx-click="add_branch"
          phx-value-key={@node.key}
          phx-target={@ctx.myself}
          class={add_button_class()}
        >
          <.icon name="hero-plus" class="w-3 h-3" /> Add branch
        </button>
        <button
          :if={is_nil(@node.otherwise)}
          type="button"
          id={"#{@dom}-add-otherwise"}
          phx-click="add_otherwise"
          phx-value-key={@node.key}
          phx-target={@ctx.myself}
          class={add_button_class()}
        >
          <.icon name="hero-plus" class="w-3 h-3" /> Add otherwise
        </button>
      </div>

      <div
        :if={@node.otherwise}
        id={"#{@dom}-otherwise"}
        class="pl-3 border-l-2 border-gray-300 dark:border-gray-600 space-y-2"
      >
        <div class="flex items-center justify-between gap-2">
          <span class="text-xs font-semibold text-gray-700 dark:text-gray-200">Otherwise</span>
          <button
            type="button"
            id={"#{@dom}-remove-otherwise"}
            phx-click="remove_otherwise"
            phx-value-key={@node.key}
            phx-target={@ctx.myself}
            data-confirm={@node.otherwise != [] && "Remove Otherwise and its steps?"}
            aria-label="Remove otherwise"
            class="p-1 text-red-600 hover:text-red-700 dark:text-red-400 dark:hover:text-red-300"
          >
            <.icon name="hero-trash" class="h-3 w-3" />
          </button>
        </div>
        <.node_list
          nodes={@node.otherwise}
          list_key={@node.key <> "/otherwise"}
          list_path={"#{@path}/otherwise"}
          section={@section}
          ctx={@ctx}
        />
      </div>
    </div>
    """
  end

  # A try: its Try list, then its catches, each with its Errors, When
  # conditions, steps and Then, and Add catch.
  attr :node, :map, required: true
  attr :dom, :string, required: true
  attr :path, :string, required: true
  attr :section, :string, required: true
  attr :ctx, :map, required: true

  defp try_body(assigns) do
    assigns =
      assigns
      |> assign(:types, ConditionEditor.node_types(assigns.section))
      |> assign(:last_catch, length(assigns.node.catches) - 1)

    ~H"""
    <div class="space-y-3">
      <div
        id={"#{@dom}-try"}
        class="pl-3 border-l-2 border-indigo-300 dark:border-indigo-700 space-y-2"
      >
        <span class="text-xs font-semibold text-gray-700 dark:text-gray-200">Try</span>
        <.node_list
          nodes={@node.steps}
          list_key={@node.key <> "/try"}
          list_path={"#{@path}/try"}
          section={@section}
          ctx={@ctx}
        />
      </div>

      <div
        :for={{handler, i} <- Enum.with_index(@node.catches)}
        id={"#{@dom}-catch-#{i}"}
        data-catch={handler.key}
        data-collapsed={Map.get(handler, :collapsed, false) && "true"}
        class="pl-3 border-l-2 border-amber-300 dark:border-amber-700 space-y-2"
      >
        <div class="flex items-center justify-between gap-2">
          <.part_header
            dom={"#{@dom}-catch-#{i}"}
            part={handler}
            label={"Catch #{i + 1}"}
            summary={part_summary(handler)}
            ctx={@ctx}
          />
          <button
            type="button"
            id={"#{@dom}-catch-#{i}-remove"}
            phx-click="remove_catch"
            phx-value-key={@node.key}
            phx-value-catch={handler.key}
            phx-target={@ctx.myself}
            disabled={@last_catch == 0}
            title={if @last_catch == 0, do: "A try needs a catch", else: "Remove this catch"}
            aria-label={"Remove catch #{i + 1}"}
            class="p-1 text-red-600 hover:text-red-700 disabled:opacity-30 dark:text-red-400 dark:hover:text-red-300"
          >
            <.icon name="hero-trash" class="h-3 w-3" />
          </button>
        </div>
        <div
          id={"#{@dom}-catch-#{i}-body"}
          class={["space-y-2", Map.get(handler, :collapsed, false) && "hidden"]}
        >
          <div class="relative">
            <label
              for={"#{@dom}-catch-#{i}-errors"}
              class="block text-xs font-medium text-gray-600 dark:text-gray-300"
            >
              Errors
            </label>
            <input
              type="text"
              id={"#{@dom}-catch-#{i}-errors"}
              name={"catch_errors[#{handler.key}]"}
              value={handler.errors}
              data-editing-node={Map.get(handler, :eid)}
              data-editing-field="errors"
              placeholder="Any error (or e.g. timeout, not_found)"
              autocomplete="off"
              spellcheck="false"
              phx-change="set_catch_errors"
              phx-target={@ctx.myself}
              phx-debounce="300"
              class="mt-1 w-full px-2 py-1 text-sm font-mono border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
            />
            <EditingPresence.in_field
              collab={@ctx.collab}
              node={Map.get(handler, :eid)}
              field="errors"
            />
          </div>
          <.when_conditions
            dom={"#{@dom}-catch-#{i}"}
            owner={handler.key}
            conditions={handler.conditions}
            types={@types}
            steps_before={Map.get(@ctx.steps_before, @node.key, [])}
            ctx={@ctx}
          />
          <.node_list
            nodes={handler.steps}
            list_key={handler.key}
            list_path={"#{@path}/catch:#{i}"}
            section={@section}
            ctx={@ctx}
          />
          <div class="flex flex-wrap items-center gap-2">
            <label
              for={"#{@dom}-catch-#{i}-then"}
              class="text-xs font-medium text-gray-600 dark:text-gray-300"
            >
              Then
            </label>
            <select
              id={"#{@dom}-catch-#{i}-then"}
              name={"catch_then[#{handler.key}]"}
              data-editing-node={Map.get(handler, :eid)}
              data-editing-field="then"
              phx-change="set_catch_then"
              phx-target={@ctx.myself}
              class="px-2 py-1 text-xs border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
            >
              <%!-- Worded apart from the Continue step. --%>
              <option value="continue" selected={handler.then == "continue"}>Go on</option>
              <option value="propagate" selected={handler.then == "propagate"}>Propagate</option>
            </select>
            <span class="text-xs text-gray-500 dark:text-gray-300">
              {if handler.then == "propagate",
                do: "the error goes on to the enclosing try, else On error",
                else: "the steps after the try run"}
            </span>
          </div>
        </div>
      </div>

      <button
        type="button"
        id={"#{@dom}-add-catch"}
        phx-click="add_catch"
        phx-value-key={@node.key}
        phx-target={@ctx.myself}
        class={add_button_class()}
      >
        <.icon name="hero-plus" class="w-3 h-3" /> Add catch
      </button>
    </div>
    """
  end

  # A cache: what it does, its settings (one input per `set_cache` field,
  # each blank at its default), its two condition lists edited like a
  # branch's When, then its steps.
  attr :node, :map, required: true
  attr :dom, :string, required: true
  attr :path, :string, required: true
  attr :section, :string, required: true
  attr :ctx, :map, required: true

  defp cache_body(assigns) do
    assigns =
      assigns
      |> assign(:types, ConditionEditor.node_types(assigns.section))
      |> assign(:steps_before, Map.get(assigns.ctx.steps_before, assigns.node.key, []))
      |> assign(:id, Map.get(assigns.ctx.info, assigns.node.key, %{id: nil}).id || "<id>")

    ~H"""
    <div class="space-y-3">
      <p id={"#{@dom}-cache-help"} class="text-xs text-gray-500 dark:text-gray-300">
        On a miss its steps run and what they did is kept; on a hit it is replayed without running them. Read
        <code class="font-mono">{"${steps.#{@id}.status}"}</code>
        (hit, miss or bypass), <code class="font-mono">.key</code>,
        <code class="font-mono">.age</code>
        and <code class="font-mono">.reason</code>. A cache cannot hold Continue; alone around the Upstream step in Implementation (or in a Try there) it is a response cache.
      </p>
      <div id={"#{@dom}-cache-settings"} class="grid grid-cols-1 md:grid-cols-4 gap-3">
        <.cache_field
          node={@node}
          dom={@dom}
          field="key"
          label="Key"
          value={@node.cache_key}
          placeholder={CacheKey.default()}
          wide
          mono
          ctx={@ctx}
        />
        <.cache_field
          node={@node}
          dom={@dom}
          field="store"
          label="Store"
          value={@node.store}
          placeholder="its own entries"
          mono
          ctx={@ctx}
        />
        <.cache_field
          node={@node}
          dom={@dom}
          field="ttl"
          label="TTL (seconds)"
          type="number"
          min="0"
          value={@node.ttl}
          placeholder="store default"
          ctx={@ctx}
        />
        <.cache_field
          node={@node}
          dom={@dom}
          field="wait_ms"
          label="Wait (ms)"
          type="number"
          min="0"
          max="60000"
          value={@node.wait_ms}
          placeholder="default"
          ctx={@ctx}
        />
        <.cache_field
          :for={
            {field, label} <- [
              {"max_entries", "Max entries"},
              {"max_value_bytes", "Max value (bytes)"},
              {"max_bytes", "Max total (bytes)"}
            ]
          }
          node={@node}
          dom={@dom}
          field={field}
          label={label}
          type="number"
          min="1"
          value={Map.get(@node.limits, field, "")}
          placeholder="store default"
          ctx={@ctx}
        />
      </div>
      <p class="text-xs text-gray-500 dark:text-gray-300">
        Key is a template; blank, the request's method, path and query. A TTL of 0 never expires. Store names a tenant store to share entries in; blank, the cache keeps entries of its own. Wait is how long a request waits for the same key's run already under way (up to 60000).
      </p>
      <.when_conditions
        dom={"#{@dom}-skip-lookup"}
        owner={EditorTree.cache_condition_owner(@node, :skip_lookup_when)}
        conditions={@node.skip_lookup_when}
        types={@types}
        steps_before={@steps_before}
        ctx={@ctx}
        label="Skip the lookup when"
        note="When these all hold, the steps run without a lookup (bypass)."
      />
      <.when_conditions
        dom={"#{@dom}-store-when"}
        owner={EditorTree.cache_condition_owner(@node, :store_when)}
        conditions={@node.store_when}
        types={@types}
        steps_before={@steps_before}
        ctx={@ctx}
        label="Keep only when"
        note="After a miss, what the steps did is kept only when these all hold; none, it is always kept."
      />
      <.cache_response_rules
        :if={EditorTree.pivot_cache?(@node)}
        node={@node}
        dom={@dom}
        path={@path}
        unwrap?={match?(%{key: key} when key == @node.key, @ctx.pivot_cache)}
        ctx={@ctx}
      />
      <div
        id={"#{@dom}-cache"}
        class="pl-3 border-l-2 border-indigo-300 dark:border-indigo-700 space-y-2"
      >
        <span class="text-xs font-semibold text-gray-700 dark:text-gray-200">Steps</span>
        <.node_list
          nodes={@node.steps}
          list_key={@node.key <> "/cache"}
          list_path={"#{@path}/cache"}
          section={@section}
          ctx={@ctx}
        />
      </div>
    </div>
    """
  end

  # A response cache's rules (`"response"`): the statuses it keeps, as
  # text (`set_cache_field`), and its three yes/no rules
  # (`set_cache_rule`). Shown only on a cache around the Upstream step;
  # on the one around the pivot (`unwrap?`), with "Remove the cache".
  attr :node, :map, required: true
  attr :dom, :string, required: true
  attr :path, :string, required: true
  attr :unwrap?, :boolean, default: false
  attr :ctx, :map, required: true

  defp cache_response_rules(assigns) do
    assigns =
      assign(assigns, :rules, [
        {"cache_authorized", "Cache authorized requests"},
        {"allow_set_cookie", "Allow Set-Cookie"},
        {"status_header", "Add X-Cache-Status"}
      ])

    ~H"""
    <div id={"#{@dom}-cache-response"} class="space-y-2">
      <div class="flex items-center justify-between gap-2">
        <span class="text-xs font-semibold text-gray-700 dark:text-gray-200">Response rules</span>
        <%!-- Undoes the Upstream card's "Cache its response": the cache
             goes, its Upstream stays where it stood. --%>
        <button
          :if={@unwrap? and not @ctx.read_only}
          type="button"
          id={"pipeline-cache-unwrap-#{EditorTree.dom(@path)}"}
          phx-click="uncache_upstream"
          phx-value-key={@node.key}
          phx-target={@ctx.myself}
          title="Remove this cache and keep its Upstream step, uncached"
          class="inline-flex items-center gap-1 px-2 py-1 text-xs font-medium text-gray-700 dark:text-gray-300 border border-gray-300 dark:border-gray-600 rounded hover:bg-gray-50 dark:hover:bg-gray-700"
        >
          <.icon name="hero-x-mark" class="w-3.5 h-3.5" /> Remove the cache
        </button>
      </div>
      <div class="grid grid-cols-1 md:grid-cols-4 gap-3">
        <.cache_field
          node={@node}
          dom={@dom}
          field="statuses"
          label="Statuses"
          value={@node.response["statuses"]}
          placeholder="200, 203, 204, 301, 404, 410"
          wide
          mono
          ctx={@ctx}
        />
      </div>
      <div class="flex flex-wrap items-center gap-4">
        <label
          :for={{rule, label} <- @rules}
          class="inline-flex items-center gap-1 text-xs text-gray-700 dark:text-gray-300"
        >
          <input type="hidden" name={"cache_rule[#{@node.key}][#{rule}]"} value="false" />
          <input
            type="checkbox"
            id={"#{@dom}-cache-#{rule}"}
            name={"cache_rule[#{@node.key}][#{rule}]"}
            value="true"
            checked={@node.response[rule] == true}
            data-editing-node={Map.get(@node, :doc_id)}
            data-editing-field="response"
            phx-change="set_cache_rule"
            phx-target={@ctx.myself}
            class="rounded border-gray-300 text-blue-600 focus:ring-blue-500 dark:border-gray-600 dark:bg-gray-700"
          /> {label}
        </label>
      </div>
      <p id={"#{@dom}-cache-response-help"} class="text-xs text-gray-500 dark:text-gray-300">
        A response cache stores the upstream's response as it came; Before and After run on every request, a hit carries <code class="font-mono">Age</code>. Statuses are the ones kept (blank, the default); a body over the cache's value limit is not kept, nor yet a streamed one.
      </p>
    </div>
    """
  end

  # One cache setting: a plain input under its label (`cache_field[<cache
  # key>][<field>]`), sent on its own as `set_cache_field`.
  attr :node, :map, required: true
  attr :dom, :string, required: true
  attr :field, :string, required: true
  attr :label, :string, required: true
  attr :value, :string, default: ""
  attr :type, :string, default: "text"
  attr :wide, :boolean, default: false
  attr :mono, :boolean, default: false
  attr :ctx, :map, required: true
  attr :rest, :global, include: ~w(placeholder min max)

  defp cache_field(assigns) do
    ~H"""
    <div class={["relative", @wide && "md:col-span-2"]}>
      <label
        for={"#{@dom}-cache-#{@field}"}
        class="block text-xs font-medium text-gray-600 dark:text-gray-300"
      >
        {@label}
      </label>
      <input
        type={@type}
        id={"#{@dom}-cache-#{@field}"}
        name={"cache_field[#{@node.key}][#{@field}]"}
        value={@value}
        data-editing-node={Map.get(@node, :doc_id)}
        data-editing-field={@field}
        autocomplete="off"
        spellcheck="false"
        phx-change="set_cache_field"
        phx-target={@ctx.myself}
        phx-debounce="300"
        class={[
          "mt-1 w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white",
          @mono && "font-mono"
        ]}
        {@rest}
      />
      <EditingPresence.in_field collab={@ctx.collab} node={Map.get(@node, :doc_id)} field={@field} />
    </div>
    """
  end

  # A branch's or catch's When: the condition editor with its picker.
  attr :dom, :string, required: true
  attr :owner, :string, required: true
  attr :conditions, :map, required: true
  attr :types, :list, required: true
  attr :steps_before, :list, default: []
  attr :ctx, :map, required: true
  attr :label, :string, default: "When"
  attr :note, :string, default: nil

  defp when_conditions(assigns) do
    ~H"""
    <div id={"#{@dom}-when"} class="space-y-1">
      <div class="flex items-center gap-2">
        <span class="text-xs font-medium text-gray-600 dark:text-gray-300">{@label}</span>
        <ConditionEditor.picker
          id={"#{@dom}-add-condition"}
          owner={@owner}
          types={@types}
          target={@ctx.myself}
          aria_label={"Add a #{@label} condition"}
        />
      </div>
      <p :if={@note} class="text-xs text-gray-500 dark:text-gray-300">{@note}</p>
      <p :if={@conditions == %{}} class="text-xs text-gray-500 dark:text-gray-300">
        No conditions.
      </p>
      <ConditionEditor.rows
        conditions={@conditions}
        target={@ctx.myself}
        proxy_user_options={@ctx.proxy_user_options}
        editing_field="condition"
        steps_before={@steps_before}
      >
        <:presence :let={{_key, condition}}>
          <.condition_presence collab={@ctx.collab} condition={condition} />
        </:presence>
      </ConditionEditor.rows>
    </div>
    """
  end

  # Who else is in a condition row, and who is typing in it: a row is one
  # field, `condition` (`Editing.Fields`), drawn left of its remove button.
  attr :collab, :map, default: nil
  attr :condition, :map, required: true

  defp condition_presence(assigns) do
    ~H"""
    <EditingPresence.in_field
      collab={@collab}
      node={@condition["_eid"]}
      field="condition"
      class="right-7 top-1.5"
      overlay
    />
    """
  end

  # The description a collapsed node shows under its header, nil for none.
  defp node_description(node) do
    case node |> Map.get(:description) |> to_string() |> String.trim() do
      "" -> nil
      description -> description
    end
  end

  # A node's Enabled switch: a button with the switch role (not a checkbox:
  # the cards sit inside the pipeline form, whose change event a checkbox
  # would also fire). Its accessible name says which node it switches, and
  # its tooltip what a click does.
  attr :dom, :string, required: true
  attr :label, :string, required: true
  attr :node, :map, required: true
  attr :myself, :any, required: true

  defp step_enabled_switch(assigns) do
    assigns = assign(assigns, :enabled?, node_enabled?(assigns.node))

    ~H"""
    <button
      type="button"
      role="switch"
      id={"#{@dom}-enabled"}
      aria-checked={to_string(@enabled?)}
      aria-label={"#{@label} enabled"}
      title={
        if @enabled?,
          do: "Enabled: click to disable this step",
          else: "Disabled: click to enable this step"
      }
      phx-click="toggle_step_enabled"
      phx-value-key={@node.key}
      phx-target={@myself}
      class="inline-flex items-center"
    >
      <span class={[
        "relative inline-flex h-4 w-7 shrink-0 rounded-full transition-colors",
        if(@enabled?, do: "bg-blue-600", else: "bg-gray-300 dark:bg-gray-600")
      ]}>
        <span class={[
          "absolute top-0.5 h-3 w-3 rounded-full bg-white shadow transition-transform",
          if(@enabled?, do: "translate-x-3.5", else: "translate-x-0.5")
        ]} />
      </span>
    </button>
    """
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

  defp field_error(field_errors, key, field),
    do: field_errors |> Map.get(key, %{}) |> Map.get(field)

  # A node's Id and Description fields, collapsed under a toggle
  # (`disclosure/1`); a section whose fields have an error is shown.
  attr :dom, :string, required: true
  attr :node, :string, default: nil
  attr :collab, :map, default: nil
  attr :error?, :boolean, required: true
  slot :inner_block, required: true

  defp step_meta(assigns) do
    assigns = assign(assigns, :fields, @meta_fields)

    ~H"""
    <.disclosure
      id={"#{@dom}-meta"}
      label="Id & description"
      error?={@error?}
      class="mb-2"
      node={@node}
      fields={@fields}
      clients={EditingPresence.in_fields(@collab, @node, @fields)}
    >
      {render_slot(@inner_block)}
    </.disclosure>
    """
  end

  @doc """
  A part of a step card behind a small chevron toggle, collapsed at first:
  the step's Id & description (`step_meta/1`) and a step editor's help
  (`Plugins.ScriptEditor`). The toggle flips `data-open` on the section
  (`<id>`) and `aria-expanded` on the button (`<id>-toggle`) with `JS`, on
  the client; LiveView keeps both through the re-render every edit brings.
  `error?` (the server's) shows the content whatever the toggle says, and a
  focused field inside keeps it shown while it is edited (`focus-within`
  on the content, `<id>-fields`, not the section: the toggle keeps focus
  after a click, and would hold it open). With `remember`, the
  `RememberCollapse` hook keeps the open or closed state per browser under
  that `localStorage` key and puts it back when the toggle is drawn.

  `clients`, the others in one of its `fields` of `node`
  (`EditingPresence.in_fields/3`), show on its heading line
  (`<id>-editing`), open or closed, in a row that never changes the
  line's height.
  """
  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :error?, :boolean, default: false
  attr :remember, :string, default: nil
  attr :class, :string, default: nil
  attr :clients, :list, default: []
  attr :node, :string, default: nil
  attr :fields, :list, default: nil
  slot :inner_block, required: true

  def disclosure(assigns) do
    ~H"""
    <div id={@id} data-error={@error? && "true"} class={["group/meta", @class]}>
      <div class="flex items-center gap-2">
        <%!-- The button spans the row, so the whole line toggles, as the
             Configuration toggle's row does. --%>
        <button
          type="button"
          id={"#{@id}-toggle"}
          aria-controls={"#{@id}-fields"}
          aria-expanded={to_string(@error?)}
          phx-hook={@remember && "RememberCollapse"}
          data-remember={@remember}
          phx-click={
            JS.toggle_attribute({"data-open", "true"}, to: "##{@id}")
            |> JS.toggle_attribute({"aria-expanded", "true", "false"})
          }
          class="flex flex-1 items-center gap-1 -mx-1 px-1 py-0.5 rounded text-left text-xs font-medium text-gray-600 hover:bg-gray-100 hover:text-gray-900 dark:text-gray-300 dark:hover:bg-gray-700 dark:hover:text-white"
        >
          <.icon
            name="hero-chevron-right"
            class="w-3.5 h-3.5 transition-transform group-data-[open]/meta:rotate-90 group-data-[error]/meta:rotate-90"
          /> {@label}
        </button>
        <EditingPresence.chips
          id={"#{@id}-editing"}
          clients={@clients}
          node={@node}
          fields={@fields}
          where={"in " <> @label}
          size={:sm}
        />
      </div>
      <div
        id={"#{@id}-fields"}
        class="hidden mt-1 group-data-[open]/meta:block group-data-[error]/meta:block focus-within:block"
      >
        {render_slot(@inner_block)}
      </div>
    </div>
    """
  end

  @doc """
  The toggle of a step editor's Configuration section (a Transform or
  Rewrite step's direction and list, a Script step's direction and code, a
  Configuration step's overrides), open at first: a chevron, and the inner
  block as its text. It flips `data-collapsed` on the section
  (`<id>`, which carries `group/code`) and `aria-expanded` on itself
  (`<id>-toggle`) with `JS`, on the client, so LiveView keeps both through
  the re-render every edit brings. The section's content (`<id>-content`)
  hides with `group-data-[collapsed]/code:hidden`.

  `editing` (`%{node, clients}`, what the pipeline editor hands a plugin's
  editor as `editing_in`) puts the others in the step's settings on the
  toggle's line (`<id>-editing`), open or closed; the line carries
  `data-settings-heading`, which hides the settings fieldset's own field
  chips while it is there.
  """
  attr :id, :string, required: true
  attr :aria_label, :string, default: nil
  attr :class, :string, default: nil
  attr :editing, :map, default: nil
  slot :inner_block

  def section_toggle(assigns) do
    ~H"""
    <div class="flex items-center gap-2" data-settings-heading>
      <button
        type="button"
        id={"#{@id}-toggle"}
        aria-controls={"#{@id}-content"}
        aria-expanded="true"
        aria-label={@aria_label}
        phx-click={
          JS.toggle_attribute({"data-collapsed", "true"}, to: "##{@id}")
          |> JS.toggle_attribute({"aria-expanded", "false", "true"})
        }
        class={[
          "flex flex-1 items-center gap-1 -mx-1 px-1 py-0.5 rounded text-left text-xs font-medium text-gray-700 hover:bg-gray-100 hover:text-gray-900 dark:text-gray-300 dark:hover:bg-gray-700 dark:hover:text-white",
          @class
        ]}
      >
        <.icon
          name="hero-chevron-right"
          class="w-3.5 h-3.5 transition-transform rotate-90 group-data-[collapsed]/code:rotate-0"
        />
        {render_slot(@inner_block)}
      </button>
      <EditingPresence.chips
        :if={@editing}
        id={"#{@id}-editing"}
        clients={@editing.clients}
        node={@editing.node}
        fields={["settings"]}
        where="in this step's configuration"
        size={:sm}
      />
    </div>
    """
  end

  # A save error about a node's id ("id …", `Pipelines.FlowCheck`)
  # shows under its Id field, one about its description ("description …")
  # under that field; the others under its settings.
  @own_field_prefixes ["id ", "description "]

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

  # A plugin names its step editor (`editor/0`); the LiveComponent for each
  # name lives here, on the web side. Clauses rather than a module
  # attribute, so the editors are runtime references, not compile-time ones.
  defp step_editor(plugin), do: editor_module(plugin.editor())

  defp editor_module(:authorize), do: AuthorizeEditor
  defp editor_module(:call), do: CallEditor
  defp editor_module(:configuration), do: ConfigurationEditor
  defp editor_module(:fail), do: FailEditor
  defp editor_module(:map), do: MapEditor
  defp editor_module(:pivot), do: PivotEditor
  defp editor_module(:request), do: RequestEditor
  defp editor_module(:respond), do: RespondEditor
  defp editor_module(:return), do: ReturnEditor
  defp editor_module(:script), do: ScriptEditor
  defp editor_module(:store), do: StoreEditor
  defp editor_module(:transform), do: TransformEditor
  defp editor_module(:validate), do: ValidateEditor

  defp settings_errors(step_errors, key) do
    step_errors
    |> Map.get(key, [])
    |> Enum.reject(&String.starts_with?(&1, @own_field_prefixes))
  end

  # The header of a branch or catch: a chevron and a title that fold the
  # block (`toggle_part_collapsed`), with a summary of what is folded. Who
  # else is in it (on the part, a condition of it or a node inside,
  # `EditingInside.clients_inside/3`) shows after the title, open or
  # folded (`<dom>-editing-inside`); folded, so does what one of them just
  # did there (`<dom>-editing-note`). The title keeps its width; those give
  # way first.
  attr :dom, :string, required: true
  attr :part, :map, required: true
  attr :label, :string, required: true
  attr :id_text, :string, default: nil
  attr :summary, :string, required: true
  attr :ctx, :map, required: true

  defp part_header(assigns) do
    assigns =
      assigns
      |> assign(:collapsed?, Map.get(assigns.part, :collapsed, false))
      |> assign(
        :inside,
        EditingInside.clients_inside(
          assigns.ctx.collab,
          assigns.ctx.places,
          {:part, assigns.part.key}
        )
      )

    ~H"""
    <span class="flex min-w-0 flex-1 items-center gap-1">
      <button
        type="button"
        id={"#{@dom}-collapse"}
        phx-click="toggle_part_collapsed"
        phx-value-key={@part.key}
        phx-target={@ctx.myself}
        aria-controls={"#{@dom}-body"}
        aria-expanded={to_string(not @collapsed?)}
        aria-label={"#{@label} details"}
        title={if @collapsed?, do: "Expand", else: "Collapse"}
        class="p-0.5 -ml-0.5 text-gray-500 hover:text-gray-800 dark:text-gray-300 dark:hover:text-white"
      >
        <.icon
          name="hero-chevron-right"
          class={["w-3.5 h-3.5 transition-transform", not @collapsed? && "rotate-90"]}
        />
      </button>
      <span
        id={"#{@dom}-title"}
        phx-click="toggle_part_collapsed"
        phx-value-key={@part.key}
        phx-target={@ctx.myself}
        class="min-w-0 flex-[1_1_auto] truncate rounded px-1 -mx-1 py-0.5 cursor-pointer select-none text-xs font-semibold text-gray-700 hover:bg-gray-100 dark:text-gray-200 dark:hover:bg-gray-700"
      >
        {@label}<span :if={@id_text}> · {@id_text}</span>
        <span
          :if={@collapsed?}
          id={"#{@dom}-summary"}
          class="ml-1 font-normal text-gray-500 dark:text-gray-400"
        >
          {@summary}
        </span>
      </span>
      <span class="flex h-5 min-w-0 flex-[0_1000_auto] items-center gap-1 overflow-hidden">
        <EditingPresence.chips
          id={"#{@dom}-editing-inside"}
          clients={@inside}
          where={"in " <> String.downcase(@label)}
          size={:sm}
        />
        <.folded_note :if={@collapsed?} dom={@dom} region={{:part, @part.key}} ctx={@ctx} />
      </span>
    </span>
    """
  end

  # What a folded branch or catch holds.
  defp part_summary(part) do
    conditions = map_size(Map.get(part, :conditions) || %{})
    steps = length(Map.get(part, :steps) || [])
    "#{count(conditions, "condition")} · #{count(steps, "step")}"
  end

  defp count(0, noun), do: "no #{noun}s"
  defp count(1, noun), do: "1 #{noun}"
  defp count(n, noun), do: "#{n} #{noun}s"

  # A branch's own id, a slug like a node's, to tell the branches of a
  # choice apart in the editor; nil when blank.
  defp branch_id(branch) do
    case String.trim(Map.get(branch, :step_id) || "") do
      "" -> nil
      id -> id
    end
  end

  attr :dom, :string, required: true
  attr :branch, :map, required: true
  attr :collab, :map, default: nil
  attr :myself, :any, required: true

  defp branch_id_field(assigns) do
    assigns = assign(assigns, :max_length, Pipelines.Step.max_id_length())

    ~H"""
    <div class="relative mb-2">
      <label for={"#{@dom}-id"} class="block text-xs font-medium text-gray-600 dark:text-gray-300">
        Id <span class="font-normal text-gray-500 dark:text-gray-400">(optional)</span>
      </label>
      <input
        type="text"
        id={"#{@dom}-id"}
        name={"branch_id[#{@branch.key}]"}
        value={@branch.step_id}
        data-editing-node={Map.get(@branch, :eid)}
        data-editing-field="step_id"
        maxlength={@max_length}
        autocomplete="off"
        spellcheck="false"
        phx-change="set_branch_id"
        phx-target={@myself}
        phx-debounce="300"
        class="mt-1 w-full px-2 py-1 text-sm font-mono border rounded focus:outline-none focus:ring-2 focus:ring-blue-500 border-gray-300 dark:border-gray-600 dark:bg-gray-700 dark:text-white"
      />
      <EditingPresence.in_field collab={@collab} node={Map.get(@branch, :eid)} field="step_id" />
    </div>
    """
  end

  attr :dom, :string, required: true
  attr :branch, :map, required: true
  attr :collab, :map, default: nil
  attr :myself, :any, required: true

  defp branch_description_field(assigns) do
    assigns = assign(assigns, :max_length, Pipelines.Step.max_description_length())

    ~H"""
    <div class="relative mb-2">
      <label
        for={"#{@dom}-description"}
        class="block text-xs font-medium text-gray-600 dark:text-gray-300"
      >
        Description <span class="font-normal text-gray-500 dark:text-gray-400">(optional)</span>
      </label>
      <textarea
        id={"#{@dom}-description"}
        name={"branch_description[#{@branch.key}]"}
        rows="2"
        data-editing-node={Map.get(@branch, :eid)}
        data-editing-field="description"
        maxlength={@max_length}
        phx-change="set_branch_description"
        phx-target={@myself}
        phx-debounce="300"
        class="mt-1 w-full px-2 py-1 text-sm border rounded focus:outline-none focus:ring-2 focus:ring-blue-500 border-gray-300 dark:border-gray-600 dark:bg-gray-700 dark:text-white"
      >{Phoenix.HTML.Form.normalize_value("textarea", @branch.description)}</textarea>
      <EditingPresence.in_field collab={@collab} node={Map.get(@branch, :eid)} field="description" />
    </div>
    """
  end

  # A node's Id field. Its own `phx-change` (`set_step_id`) inside the
  # pipeline form, which names the field in `_target`; save reads it from
  # the submitted form too.
  attr :dom, :string, required: true
  attr :node, :map, required: true
  attr :placeholder, :string, default: nil
  attr :error, :string, default: nil
  attr :collab, :map, default: nil
  attr :myself, :any, required: true

  defp step_id_field(assigns) do
    assigns = assign(assigns, :max_length, Pipelines.Step.max_id_length())

    ~H"""
    <div class="relative mb-2">
      <label for={"#{@dom}-id"} class="block text-xs font-medium text-gray-600 dark:text-gray-300">
        Id
      </label>
      <input
        type="text"
        id={"#{@dom}-id"}
        name={"step_id[#{@node.key}]"}
        value={@node.step_id}
        data-editing-node={Map.get(@node, :doc_id)}
        data-editing-field="step_id"
        placeholder={@placeholder}
        maxlength={@max_length}
        autocomplete="off"
        spellcheck="false"
        phx-change="set_step_id"
        phx-target={@myself}
        phx-debounce="300"
        aria-invalid={to_string(@error != nil)}
        aria-describedby={@error && "#{@dom}-id-error"}
        class={[
          "mt-1 w-full px-2 py-1 text-sm font-mono border rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:text-white",
          if(@error,
            do: "border-red-500 dark:border-red-400",
            else: "border-gray-300 dark:border-gray-600"
          )
        ]}
      />
      <p
        :if={@error}
        id={"#{@dom}-id-error"}
        role="alert"
        class="mt-1 text-xs text-red-600 dark:text-red-400"
      >
        {@error}
      </p>
      <EditingPresence.in_field collab={@collab} node={Map.get(@node, :doc_id)} field="step_id" />
    </div>
    """
  end

  # A node's Description field, under its Id: `set_step_description`, as
  # the Id field.
  attr :dom, :string, required: true
  attr :node, :map, required: true
  attr :error, :string, default: nil
  attr :collab, :map, default: nil
  attr :myself, :any, required: true

  defp step_description_field(assigns) do
    assigns = assign(assigns, :max_length, Pipelines.Step.max_description_length())

    ~H"""
    <div class="relative mb-2">
      <label
        for={"#{@dom}-description"}
        class="block text-xs font-medium text-gray-600 dark:text-gray-300"
      >
        Description <span class="font-normal text-gray-500 dark:text-gray-400">(optional)</span>
      </label>
      <textarea
        id={"#{@dom}-description"}
        name={"step_description[#{@node.key}]"}
        rows="2"
        data-editing-node={Map.get(@node, :doc_id)}
        data-editing-field="description"
        maxlength={@max_length}
        phx-change="set_step_description"
        phx-target={@myself}
        phx-debounce="300"
        aria-invalid={to_string(@error != nil)}
        aria-describedby={@error && "#{@dom}-description-error"}
        class={[
          "mt-1 w-full px-2 py-1 text-sm border rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:text-white",
          if(@error,
            do: "border-red-500 dark:border-red-400",
            else: "border-gray-300 dark:border-gray-600"
          )
        ]}
      >{Phoenix.HTML.Form.normalize_value("textarea", @node.description)}</textarea>
      <p
        :if={@error}
        id={"#{@dom}-description-error"}
        role="alert"
        class="mt-1 text-xs text-red-600 dark:text-red-400"
      >
        {@error}
      </p>
      <EditingPresence.in_field collab={@collab} node={Map.get(@node, :doc_id)} field="description" />
    </div>
    """
  end

  @doc """
  The save errors of one node, in a red box under the node's header (the
  pipeline editor renders it there, for every plugin and container), so
  the message is the first thing in the marked node, however long its
  editor. `id` is the box's DOM id (`<node dom id>-errors`).
  """
  attr :id, :string, required: true
  attr :errors, :list, required: true

  def step_errors(assigns) do
    ~H"""
    <.callout
      :if={@errors != []}
      id={@id}
      role="alert"
      kind={:error}
      size={:sm}
      icon="hero-exclamation-triangle"
      class="mb-2"
    >
      <ul class="space-y-1 break-words">
        <li :for={error <- @errors}>{error}</li>
      </ul>
    </.callout>
    """
  end

  # Under the first step that works on a body while the tenant has body
  # transformations off: the proxy holds no body for it, so the pipeline's
  # Over the limit decides (`Runner.refuses_unheld?/1`) whether the body
  # steps fail with body_unavailable or are skipped, and the setting that
  # turns transformations on.
  attr :dom, :string, required: true
  attr :tenant_id, :string, default: nil
  attr :over_limit, :string, default: nil

  defp body_transformations_off_note(assigns) do
    ~H"""
    <.callout
      id={"#{@dom}-body-transformation-off-note"}
      data-note="body-transformation-off"
      role="alert"
      kind={:warning}
      size={:sm}
      class="mt-3"
    >
      <:title>
        <%= if @over_limit == "bypass" do %>
          Body transformations are off for this tenant, so this pipeline's body steps are skipped and the body goes on unchanged (Over the limit: Bypass).
        <% else %>
          Body transformations are off for this tenant, so this pipeline's body steps fail with body_unavailable (Over the limit: Refuse).
        <% end %>
      </:title>
      Turn on
      <.link
        :if={@tenant_id}
        id={"#{@dom}-body-transformation-settings-link"}
        navigate={~p"/tenants/#{@tenant_id}?tenants_tab=settings"}
        class="font-medium underline"
      >
        Allow body transformations
      </.link>
      <span :if={!@tenant_id}>Allow body transformations</span>
      in the tenant's Proxy Settings to apply it.
    </.callout>
    """
  end

  # The tenant variables the pipeline references that the tenant does not
  # define (`assign_variable_warnings/1`): a note above the form, never a
  # refusal, since the variable can be added after the pipeline.
  attr :warnings, :list, required: true

  defp variable_warnings(assigns) do
    ~H"""
    <.callout
      :if={@warnings != []}
      id="pipeline-editor-variable-warnings"
      role="status"
      kind={:warning}
      size={:sm}
      class="mb-4"
    >
      <:title>
        Some tenant variable references do not resolve. The pipeline still saves; a step that reads such a variable fails with <code>unresolved_variable</code>.
      </:title>
      <ul class="list-disc pl-4">
        <li :for={warning <- @warnings} data-variable-warning>{warning}</li>
      </ul>
    </.callout>
    """
  end

  # The entries of a stored step that traffic skips, under the step.
  attr :dom, :string, required: true
  attr :skipped, :list, required: true

  defp skipped_entries(assigns) do
    ~H"""
    <div
      :if={@skipped != []}
      id={"#{@dom}-skipped"}
      class="mt-2 text-xs text-amber-700 dark:text-amber-300"
    >
      <p>
        {length(@skipped)} {if length(@skipped) == 1,
          do: "entry is not applied",
          else: "entries are not applied"}: {Enum.join(@skipped, "; ")}
      </p>
      <p class="text-gray-500 dark:text-gray-300">
        The step's other entries apply. Fix or remove the entry to save a change to this step.
      </p>
    </div>
    """
  end

  defp step_state(id) do
    case Plugins.fetch(id) do
      {:ok, plugin} ->
        if Plugins.licensed?(plugin), do: {:ok, plugin}, else: {:unlicensed, plugin}

      :error ->
        :unavailable
    end
  end

  defp plugin_name(id) do
    case Plugins.fetch(id) do
      {:ok, plugin} -> plugin.__plugin__().name
      :error -> id
    end
  end

  # The time of the saved pipeline's copy of its linked exchange, while the
  # editor still links that exchange.
  defp linked_copy_at(given, linked_exchange_id) do
    if linked_exchange_id && Map.get(given, :source_exchange_id) == linked_exchange_id,
      do: Map.get(given, :linked_exchange_snapshot_at)
  end

  defp last_match_exchange_id({:ok, %{exchange_id: id}}) when is_binary(id), do: id
  defp last_match_exchange_id(_last_match), do: nil

  # The Linked Exchange box: markup and classes as the Mock/Spy editor's
  # (`TestsLive.Editor.basic_fields_section/1`), plus Link to last match.
  attr :linked_exchange_id, :string, default: nil
  attr :exchange_id_input, :string, default: ""
  attr :saved?, :boolean, required: true
  attr :last_match_exchange_id, :string, default: nil

  attr :opened_exchange_id, :string,
    default: nil,
    doc: "the exchange the editor was opened from, when it is readable"

  attr :myself, :any, required: true

  defp linked_exchange_box(assigns) do
    ~H"""
    <div
      id="pipeline-linked-exchange"
      class="bg-gray-50 dark:bg-gray-800 rounded-lg p-3 border border-gray-200 dark:border-gray-700"
    >
      <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-2">
        Linked Exchange
      </label>
      <%= if @linked_exchange_id do %>
        <div class="flex items-center gap-2 mb-2">
          <span
            id="pipeline-linked-exchange-id"
            class="text-sm text-gray-600 dark:text-gray-300 font-mono flex-1 truncate"
          >
            {@linked_exchange_id}
          </span>
          <button
            type="button"
            phx-hook="CopyContent"
            id={"copy-exchange-id-#{@linked_exchange_id}"}
            data-copy-text={@linked_exchange_id}
            class="inline-flex items-center p-1 text-gray-500 hover:text-gray-700 dark:text-gray-300 dark:hover:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-700 rounded transition-colors duration-150"
            title="Copy exchange ID"
          >
            <.icon name="hero-clipboard-document" class="w-4 h-4" />
          </button>
        </div>
      <% else %>
        <p id="pipeline-linked-exchange-none" class="text-sm text-gray-500 dark:text-gray-300 mb-2">
          No exchange linked
        </p>
      <% end %>
      <%!-- Wraps: in a narrow column the buttons go under the input
        instead of past the box's edge, and the input shrinks (min-w-0)
        rather than keeping its intrinsic width. --%>
      <div class="flex flex-wrap gap-2">
        <%!-- Belongs to its own form (`form`), not the pipeline form it
          sits in: Enter here submits that one, which links the id as Update
          does, instead of saving the pipeline. --%>
        <input
          type="text"
          id="exchange_id_input"
          form="pipeline-linked-exchange-form"
          placeholder="Paste Exchange ID"
          value={@exchange_id_input}
          phx-change="set_exchange_id_input"
          phx-target={@myself}
          name="exchange_id"
          class="flex-1 basis-40 min-w-0 px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-1 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
        />
        <div class="flex flex-wrap gap-2">
          <button
            type="button"
            id="pipeline-linked-exchange-update"
            phx-click="update_exchange_link"
            phx-target={@myself}
            class="px-3 py-1 text-sm bg-blue-600 text-white rounded hover:bg-blue-700 transition-colors"
          >
            Update
          </button>
          <button
            :if={@saved?}
            type="button"
            id="pipeline-linked-exchange-last-match"
            phx-click="link_last_match"
            phx-target={@myself}
            disabled={is_nil(@last_match_exchange_id)}
            title={
              if @last_match_exchange_id,
                do: "Link the exchange this pipeline last matched",
                else: "No match in the last hour"
            }
            class="px-3 py-1 text-sm bg-blue-600 text-white rounded hover:bg-blue-700 transition-colors whitespace-nowrap disabled:opacity-50 disabled:cursor-not-allowed disabled:hover:bg-blue-600"
          >
            Link to last match
          </button>
          <%= if @linked_exchange_id do %>
            <button
              type="button"
              id="pipeline-linked-exchange-clear"
              phx-click="clear_exchange_link"
              phx-target={@myself}
              data-confirm="Clear the link to this exchange? The preview and the step editors' suggestions will no longer use it."
              class="px-3 py-1 text-sm bg-gray-500 text-white rounded hover:bg-gray-600 transition-colors"
            >
              Clear
            </button>
          <% end %>
        </div>
      </div>
      <p
        :if={@opened_exchange_id && @opened_exchange_id != @linked_exchange_id}
        id="pipeline-opened-exchange"
        class="mt-2 text-xs text-gray-600 dark:text-gray-300"
      >
        Opened from exchange
        <code
          id="pipeline-opened-exchange-id"
          class="font-mono text-gray-700 dark:text-gray-200"
          title={@opened_exchange_id}
        >{short_exchange_id(@opened_exchange_id)}</code>
        ·
        <button
          type="button"
          id="pipeline-link-opened-exchange"
          phx-click="link_opened_exchange"
          phx-target={@myself}
          title="Link this pipeline to the exchange the editor was opened from"
          class="font-medium text-blue-600 hover:text-blue-800 hover:underline dark:text-blue-400 dark:hover:text-blue-300"
        >
          Link it
        </button>
      </p>
    </div>
    """
  end

  # An exchange id as the line under the Linked Exchange box shows it: its
  # last eight characters, an ellipsis before them (the full id is the
  # tooltip). The id is a UUIDv7, whose first characters are its time and
  # alike for exchanges recorded minutes apart; its end is random.
  defp short_exchange_id(exchange_id), do: "…" <> String.slice(exchange_id, -8, 8)

  # The header row each editor column opens with: tall enough for the two
  # activity lines (linked exchange, last match), content at its foot, so
  # the first box of every column starts at the same height. It sticks to
  # the top of what scrolls the column, opaque on the modal's background:
  # under the editor heading (`top-12`, the heading's h-12) where the modal
  # body scrolls, at the top of the column where the column scrolls on its
  # own (xl with a preview; the colocated style sets `top: 0` there). z-10
  # keeps it over the content scrolling under it; the editor heading is
  # z-20, a select's list and CodeMirror's tooltips draw above both.
  # The bottom edge marks where content scrolling under the header
  # disappears, so a half-hidden label reads as scrolled past, not as
  # overlapping text.
  defp column_header_class,
    do:
      "min-h-11 flex items-end gap-2 sticky top-12 z-10 bg-white dark:bg-gray-800 pb-1 border-b border-gray-200 dark:border-gray-700"

  # The editor heading: stays at the top of the modal body while it scrolls.
  # The body has 1.5rem of top padding (`reactive_modal/1`) and a sticky
  # element stops below a scroll container's padding, so at `top-0` the
  # content scrolled past showed through that band above the heading. The
  # heading therefore sticks 1.5rem higher (`-top-6`), starts there in the
  # flow (`-mt-6`) and carries the padding itself (`pt-6`, h-12 of content).
  # Its bottom edge turns amber while the Enabled switch is off.
  defp heading_row_class,
    do:
      "sticky -top-6 -mt-6 pt-6 h-[4.5rem] z-20 mb-2 flex items-center gap-3 bg-white dark:bg-gray-800 " <>
        EnabledSwitch.heading_class()

  # Collapsible columns. The `EditorColumns` hook on `#pipeline-editor`
  # keeps the collapsed set in its `data-collapsed` attribute (out of
  # patches, remembered per browser); the rules in `render/1`'s colocated
  # style decide, per breakpoint, which control shows and what the grids
  # look like. Both controls are spans with role="button", not buttons:
  # the Details and Pipeline columns sit inside the fieldset a read-only
  # member gets disabled, and a disabled fieldset disables every button
  # in it, so a <button> could not be pressed to collapse a column that
  # is only being read. Each control has a fixed aria-expanded: only the
  # one that matches the column's state is displayed.
  attr :column, :string, required: true
  attr :label, :string, required: true
  attr :icon, :string, required: true
  attr :class, :string, default: nil

  defp column_collapse(assigns) do
    ~H"""
    <span
      id={"pipeline-editor-collapse-#{@column}"}
      role="button"
      tabindex="0"
      data-editor-toggle={@column}
      data-editor-collapse={@column}
      aria-expanded="true"
      aria-controls={"pipeline-editor-#{@column}-content"}
      aria-label={"Collapse #{@label}"}
      title={"Collapse #{@label}"}
      class={[
        "shrink-0 items-center justify-center w-7 h-7 rounded cursor-pointer text-gray-500 hover:bg-gray-100 hover:text-gray-800 focus:outline-none focus-visible:ring-2 focus-visible:ring-blue-500 dark:text-gray-400 dark:hover:bg-gray-700 dark:hover:text-gray-100",
        @class
      ]}
    >
      <.icon name={@icon} class="w-4 h-4" />
      <span data-editor-collapse-label class="hidden text-xs font-medium">Hide {@label}</span>
    </span>
    """
  end

  attr :column, :string, required: true
  attr :label, :string, required: true
  attr :icon, :string, required: true

  defp column_strip(assigns) do
    ~H"""
    <span
      id={"pipeline-editor-expand-#{@column}"}
      role="button"
      tabindex="0"
      data-editor-toggle={@column}
      data-editor-strip={@column}
      aria-expanded="false"
      aria-controls={"pipeline-editor-#{@column}-content"}
      aria-label={"Expand #{@label}"}
      title={"Expand #{@label}"}
      class="sticky top-12 z-10 w-9 h-[min(24rem,calc(100dvh-20rem))] min-h-32 flex-col items-center gap-3 py-3 rounded-md border cursor-pointer border-gray-200 bg-gray-50 text-gray-600 hover:bg-gray-100 hover:text-gray-900 focus:outline-none focus-visible:ring-2 focus-visible:ring-blue-500 dark:border-gray-700 dark:bg-gray-800 dark:text-gray-300 dark:hover:bg-gray-700 dark:hover:text-white"
    >
      <.icon name={@icon} class="w-4 h-4 shrink-0" />
      <span class="text-xs font-medium tracking-wide [writing-mode:vertical-rl]">{@label}</span>
    </span>
    """
  end

  # The collapsible columns' rules (`column_collapse/1`, `column_strip/1`,
  # the EditorColumns hook). A component of its own so the <style> is the
  # template's top level: nested in markup, the formatter re-indents a
  # phx-no-format block on every run.
  defp editor_columns_style(assigns) do
    ~H"""
    <style :type={ReactiveProxyWeb.ColocatedCSS} phx-no-format>/* Collapsible editor columns (`column_collapse/1`, `column_strip/1`).
       * `data-collapsed` on #pipeline-editor is the EditorColumns hook's,
       * never every column. Each rule below is bound to the breakpoints of
       * one layout: side by side a column collapses to a strip at its side;
       * stacked, a column collapses to a bar across the page, and its
       * control is named (Hide Details); the Preview's is named beside the
       * form too.
       * Columns: Details (settings and conditions), Pipeline (the steps),
       * Preview.
       * The Preview column is always there (empty without an exchange) and
       * the modal is "full" wide whatever is collapsed.
       *   Details | Pipeline (2fr | 3fr) above Preview from lg to xl, form | Preview
       *   from xl (Details over Pipeline in the form, or beside each other
       *   when Preview is collapsed), all three from 2xl.
       * Not in a layer: these must beat the grid utilities on the same
       * elements. 2.25rem is the strip's w-9; 6.5rem two strips, the
       * fieldset's gap-6 and the form column's pr-2. */
      [data-editor-collapse], [data-editor-strip] { display: none; }

      @media (64rem <= width < 80rem), (width >= 96rem) {
        #pipeline-editor [data-editor-collapse="details"],
        #pipeline-editor [data-editor-collapse="pipeline"] { display: inline-flex; }
      }

      @media (80rem <= width < 96rem) {
        #pipeline-editor[data-collapsed~="preview"] [data-editor-collapse="details"],
        #pipeline-editor[data-collapsed~="preview"] [data-editor-collapse="pipeline"] { display: inline-flex; }
        #pipeline-editor[data-collapsed~="preview"] #pipeline-editor-fields {
          grid-template-columns: minmax(0, 2fr) minmax(0, 3fr);
        }
      }

      /* Details and Pipeline, wherever they sit side by side. */
      @media (64rem <= width < 80rem), (width >= 96rem) {
        #pipeline-editor[data-collapsed~="details"] #pipeline-editor-fields {
          grid-template-columns: 2.25rem minmax(0, 1fr);
        }
        #pipeline-editor[data-collapsed~="pipeline"] #pipeline-editor-fields {
          grid-template-columns: minmax(0, 1fr) 2.25rem;
        }
        #pipeline-editor[data-collapsed~="details"][data-collapsed~="pipeline"] #pipeline-editor-fields {
          grid-template-columns: 2.25rem 2.25rem;
        }
        #pipeline-editor[data-collapsed~="details"] [data-editor-content="details"],
        #pipeline-editor[data-collapsed~="pipeline"] [data-editor-content="pipeline"] { display: none; }
        #pipeline-editor[data-collapsed~="details"] [data-editor-strip="details"],
        #pipeline-editor[data-collapsed~="pipeline"] [data-editor-strip="pipeline"] { display: flex; }
      }

      @media (80rem <= width < 96rem) {
        #pipeline-editor[data-collapsed~="preview"][data-collapsed~="details"] #pipeline-editor-fields {
          grid-template-columns: 2.25rem minmax(0, 1fr);
        }
        #pipeline-editor[data-collapsed~="preview"][data-collapsed~="pipeline"] #pipeline-editor-fields {
          grid-template-columns: minmax(0, 1fr) 2.25rem;
        }
        #pipeline-editor[data-collapsed~="preview"][data-collapsed~="details"] [data-editor-content="details"],
        #pipeline-editor[data-collapsed~="preview"][data-collapsed~="pipeline"] [data-editor-content="pipeline"] { display: none; }
        #pipeline-editor[data-collapsed~="preview"][data-collapsed~="details"] [data-editor-strip="details"],
        #pipeline-editor[data-collapsed~="preview"][data-collapsed~="pipeline"] [data-editor-strip="pipeline"] { display: flex; }
      }

      /* Preview, beside the form from xl; the form column follows. */
      @media (width >= 80rem) {
        #pipeline-editor [data-editor-collapse="preview"] { display: inline-flex; }
        #pipeline-editor[data-collapsed~="preview"] [data-editor-content="preview"] { display: none; }
        #pipeline-editor[data-collapsed~="preview"] [data-editor-strip="preview"] { display: flex; }
      }

      @media (width >= 96rem) {
        #pipeline-editor[data-collapsed~="details"] #pipeline-editor-with-preview,
        #pipeline-editor[data-collapsed~="pipeline"] #pipeline-editor-with-preview {
          grid-template-columns: minmax(0, 1fr) minmax(0, 1fr);
        }
        #pipeline-editor[data-collapsed~="details"][data-collapsed~="pipeline"] #pipeline-editor-with-preview {
          grid-template-columns: 6.5rem minmax(0, 1fr);
        }
      }

      /* After the 2xl rules: with the preview collapsed, the form takes the row. */
      @media (width >= 80rem) {
        #pipeline-editor[data-collapsed~="preview"] #pipeline-editor-with-preview {
          grid-template-columns: minmax(0, 1fr) 2.25rem;
        }
      }

      /* Details over Pipeline: stacked on a narrow screen, and in the form
         column beside an open Preview from xl to 2xl. Each still collapses,
         to a bar across the column (the strip laid flat, its chevrons
         turned to point up and down) rather than a strip at the side. */
      @media (width < 64rem) {
        #pipeline-editor [data-editor-collapse="details"],
        #pipeline-editor [data-editor-collapse="pipeline"] { display: inline-flex; }
        #pipeline-editor[data-collapsed~="details"] [data-editor-content="details"],
        #pipeline-editor[data-collapsed~="pipeline"] [data-editor-content="pipeline"] { display: none; }
        #pipeline-editor[data-collapsed~="details"] [data-editor-strip="details"],
        #pipeline-editor[data-collapsed~="pipeline"] [data-editor-strip="pipeline"] { display: flex; }
        #pipeline-editor [data-editor-strip="details"],
        #pipeline-editor [data-editor-strip="pipeline"] {
          position: static; width: auto; height: auto; min-height: 0;
          flex-direction: row; padding: 0.5rem 0.75rem;
        }
        #pipeline-editor [data-editor-strip] > :last-child { writing-mode: horizontal-tb; }
        #pipeline-editor [data-editor-collapse="details"] > :first-child,
        #pipeline-editor [data-editor-strip="details"] > :first-child { transform: rotate(90deg); }
        #pipeline-editor [data-editor-collapse="pipeline"] > :first-child,
        #pipeline-editor [data-editor-strip="pipeline"] > :first-child { transform: rotate(-90deg); }
        #pipeline-editor [data-editor-collapse="details"],
        #pipeline-editor [data-editor-collapse="pipeline"] { width: auto; gap: 0.375rem; padding: 0 0.5rem; }
        #pipeline-editor [data-editor-collapse="details"] [data-editor-collapse-label],
        #pipeline-editor [data-editor-collapse="pipeline"] [data-editor-collapse-label] { display: inline; }
      }

      @media (80rem <= width < 96rem) {
        #pipeline-editor:not([data-collapsed~="preview"]) [data-editor-collapse="details"],
        #pipeline-editor:not([data-collapsed~="preview"]) [data-editor-collapse="pipeline"] { display: inline-flex; }
        #pipeline-editor:not([data-collapsed~="preview"])[data-collapsed~="details"] [data-editor-content="details"],
        #pipeline-editor:not([data-collapsed~="preview"])[data-collapsed~="pipeline"] [data-editor-content="pipeline"] { display: none; }
        #pipeline-editor:not([data-collapsed~="preview"])[data-collapsed~="details"] [data-editor-strip="details"],
        #pipeline-editor:not([data-collapsed~="preview"])[data-collapsed~="pipeline"] [data-editor-strip="pipeline"] { display: flex; }
        #pipeline-editor:not([data-collapsed~="preview"]) [data-editor-strip="details"],
        #pipeline-editor:not([data-collapsed~="preview"]) [data-editor-strip="pipeline"] {
          position: static; width: auto; height: auto; min-height: 0;
          flex-direction: row; padding: 0.5rem 0.75rem;
        }
        #pipeline-editor:not([data-collapsed~="preview"]) [data-editor-strip] > :last-child { writing-mode: horizontal-tb; }
        #pipeline-editor:not([data-collapsed~="preview"]) [data-editor-collapse="details"] > :first-child,
        #pipeline-editor:not([data-collapsed~="preview"]) [data-editor-strip="details"] > :first-child { transform: rotate(90deg); }
        #pipeline-editor:not([data-collapsed~="preview"]) [data-editor-collapse="pipeline"] > :first-child,
        #pipeline-editor:not([data-collapsed~="preview"]) [data-editor-strip="pipeline"] > :first-child { transform: rotate(-90deg); }
        #pipeline-editor:not([data-collapsed~="preview"]) [data-editor-collapse="details"],
        #pipeline-editor:not([data-collapsed~="preview"]) [data-editor-collapse="pipeline"] { width: auto; gap: 0.375rem; padding: 0 0.5rem; }
        #pipeline-editor:not([data-collapsed~="preview"]) [data-editor-collapse="details"] [data-editor-collapse-label],
        #pipeline-editor:not([data-collapsed~="preview"]) [data-editor-collapse="pipeline"] [data-editor-collapse-label] { display: inline; }
      }

      /* Preview: beside the form from xl to 2xl its control is named too;
         stacked under the form, below xl, it collapses to a bar like the
         others. */
      @media (80rem <= width < 96rem) {
        #pipeline-editor [data-editor-collapse="preview"] { width: auto; gap: 0.375rem; padding: 0 0.5rem; }
        #pipeline-editor [data-editor-collapse="preview"] [data-editor-collapse-label] { display: inline; }
      }

      @media (width < 80rem) {
        #pipeline-editor [data-editor-collapse="preview"] { display: inline-flex; width: auto; gap: 0.375rem; padding: 0 0.5rem; }
        #pipeline-editor [data-editor-collapse="preview"] [data-editor-collapse-label] { display: inline; }
        #pipeline-editor[data-collapsed~="preview"] [data-editor-content="preview"] { display: none; }
        #pipeline-editor[data-collapsed~="preview"] [data-editor-strip="preview"] { display: flex; }
        #pipeline-editor [data-editor-strip="preview"] {
          position: static; width: auto; height: auto; min-height: 0;
          flex-direction: row; padding: 0.5rem 0.75rem;
        }
        #pipeline-editor [data-editor-strip="preview"] > :last-child { writing-mode: horizontal-tb; }
        #pipeline-editor [data-editor-collapse="preview"] > :first-child,
        #pipeline-editor [data-editor-strip="preview"] > :first-child { transform: rotate(-90deg); }
      }

      /* The last expanded column cannot be collapsed. */
      #pipeline-editor[data-collapsed~="details"][data-collapsed~="preview"] [data-editor-collapse="pipeline"],
      #pipeline-editor[data-collapsed~="pipeline"][data-collapsed~="preview"] [data-editor-collapse="details"],
      #pipeline-editor[data-collapsed~="details"][data-collapsed~="pipeline"] [data-editor-collapse="preview"] { display: none; }

    /* Where the form and the preview each scroll on their own, the
       column header rows and the strips stick to the top of their own
       column; below, under the editor heading (`top-12`). */
    @media (width >= 80rem) {
      #pipeline-editor [data-editor-header],
      #pipeline-editor [data-editor-strip] { top: 0; }
    }</style>
    """
  end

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
      assigns[:editing_mark_open]
    )
  end

  @impl true
  def render(assigns) do
    assigns =
      assigns
      |> assign(:previous, previous_sections(assigns))
      |> assign(:collab, collab(assigns))

    ~H"""
    <div
      id="pipeline-editor"
      class="mt-3"
      phx-hook="EditorColumns"
    >
      <.editor_columns_style />
      <%!-- Keeps the step cards in view still when another member of the
           draft (the assistant, a colleague) changes something above them:
           assets/js/hooks/steps_scroll_anchor.js. --%>
      <div id="pipeline-editor-scroll-anchor" phx-hook="StepsScrollAnchor" hidden></div>
      <div id="pipeline-editor-heading" class={heading_row_class()}>
        <h3 class="text-lg font-bold text-gray-900 dark:text-white">
          {cond do
            @read_only -> "Pipeline"
            @pipeline.id -> "Edit Pipeline"
            true -> "Create New Pipeline"
          end}
          <.help_link topic={:pipeline_editor} />
        </h3>
        <.pipeline_enabled_switch form={@form} read_only={@read_only} />
        <%= if @pipeline.id && ReactiveProxy.Licensing.feature_enabled?(:version_history) do %>
          <button
            type="button"
            phx-click="toggle_history"
            phx-target={@myself}
            class={[
              "inline-flex items-center px-2 py-1 text-xs font-medium rounded-md transition-colors",
              @show_history && "bg-indigo-100 text-indigo-700 dark:bg-indigo-900 dark:text-indigo-300",
              !@show_history &&
                "bg-gray-100 text-gray-600 hover:bg-gray-200 dark:bg-gray-700 dark:text-gray-300 dark:hover:bg-gray-600"
            ]}
          >
            <.icon name="hero-clock" class="w-3.5 h-3.5 mr-1" /> History
          </button>
        <% end %>
        <%!-- Who else is here, in the sticky heading so it stays in view
             while the editor scrolls: one row of a fixed height, cut off
             rather than wrapped, so a join or a leave never moves anything.
             Stops short of the modal's close button. --%>
        <div
          :if={@editing}
          id="editing-presence-row"
          class="flex h-6 min-w-0 flex-1 items-center gap-2 overflow-hidden pr-10"
        >
          <EditingPresence.header clients={@editing_clients} me={@editing.client_id} />
        </div>
      </div>

      <.callout :if={@editing_watching} id="editing-watching" kind={:info} class="mb-4">
        <p :if={not @editing_can_start}>
          {Enum.join(@editing_watching, ", ")} is editing this pipeline. You are watching.
        </p>
        <p :if={@editing_can_start}>Nobody is editing this pipeline now. You are watching.</p>
        <button
          :if={@editing_can_start}
          type="button"
          id="editing-start-editing"
          phx-click="editing_start_editing"
          phx-target={@myself}
          class="mt-2 px-3 py-1 text-sm font-medium rounded-md bg-blue-600 hover:bg-blue-700 text-white"
        >
          Start editing
        </button>
      </.callout>

      <p
        :if={@read_only_access}
        id="pipeline-editor-read-only-note"
        class="text-sm text-gray-600 dark:text-gray-300 mb-4"
      >
        Read-only: changing pipelines needs the tenant admin role.
      </p>

      <%= if @form_error do %>
        <.callout id="pipeline-editor-save-error" kind={:error} class="mb-4">
          {@form_error}
        </.callout>
      <% end %>

      <.callout
        :if={@editing_diverged}
        id="editing-diverged"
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
          id="editing-resolve-actions"
          class="mt-2 flex gap-2"
        >
          <button
            type="button"
            id="editing-take-theirs"
            phx-click="editing_confirm_resolve"
            phx-value-choice="take_theirs"
            phx-target={@myself}
            class="px-3 py-1 text-sm font-medium rounded-md bg-gray-200 hover:bg-gray-300 text-gray-800 dark:bg-gray-700 dark:text-gray-200 dark:hover:bg-gray-600"
          >
            Take theirs
          </button>
          <button
            type="button"
            id="editing-overwrite"
            phx-click="editing_confirm_resolve"
            phx-value-choice="overwrite"
            phx-target={@myself}
            class="px-3 py-1 text-sm font-medium rounded-md bg-amber-600 hover:bg-amber-700 text-white"
          >
            Overwrite
          </button>
        </div>
        <div
          :if={not @read_only and not is_nil(@editing_confirm)}
          id="editing-resolve-confirm"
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
            id="editing-take-theirs-confirm"
            phx-click="editing_take_theirs"
            phx-target={@myself}
            class="shrink-0 px-3 py-1 text-sm font-medium rounded-md bg-gray-200 hover:bg-gray-300 text-gray-800 dark:bg-gray-700 dark:text-gray-200 dark:hover:bg-gray-600"
          >
            Yes, take theirs
          </button>
          <button
            :if={@editing_confirm == :overwrite}
            type="button"
            id="editing-overwrite-confirm"
            phx-click="editing_overwrite"
            phx-target={@myself}
            class="shrink-0 px-3 py-1 text-sm font-medium rounded-md bg-amber-600 hover:bg-amber-700 text-white"
          >
            Yes, overwrite
          </button>
          <button
            type="button"
            id="editing-resolve-cancel"
            phx-click="editing_confirm_resolve"
            phx-value-choice="cancel"
            phx-target={@myself}
            class="shrink-0 px-3 py-1 text-sm font-medium rounded-md text-gray-700 hover:bg-gray-100 dark:text-gray-300 dark:hover:bg-gray-800"
          >
            Cancel
          </button>
        </div>
      </.callout>

      <%!-- The note's line is kept while the editor edits in a session,
           empty until the draft has changes: another client's first
           change must not push the editor down. --%>
      <%!-- One 16px line in every state, the reserved space's height: the
           discard question replaces the note in place. --%>
      <p
        :if={@editing_dirty and is_nil(@editing_diverged) and not @read_only}
        id="editing-draft-note"
        class="flex items-center gap-2 min-w-0 text-xs leading-4 mb-2 text-gray-500 dark:text-gray-400"
      >
        <%= if @editing_discard_confirm do %>
          <span
            id="editing-discard-question"
            class="min-w-0 truncate text-gray-800 dark:text-gray-200"
          >
            Your unsaved changes will be lost for everyone in this draft.
          </span>
          <button
            type="button"
            id="editing-discard-confirm"
            phx-click="editing_discard"
            phx-target={@myself}
            class="shrink-0 leading-4 font-medium underline text-red-600 hover:text-red-700 dark:text-red-400 dark:hover:text-red-300"
          >
            Yes, discard
          </button>
          <button
            type="button"
            id="editing-discard-cancel"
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
            id="editing-discard"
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
        id="editing-draft-note-space"
        aria-hidden="true"
        class="invisible text-xs mb-2"
      >
        &nbsp;
      </p>

      <.variable_warnings warnings={@variable_warnings} />

      <%!-- The preview sits to the right of the form on wide screens, each
           column scrolling on its own so the preview stays in view while
           the form scrolls; below xl it stacks under the form. Without an
           exchange to preview against it holds an empty state. --%>
      <div
        id="pipeline-editor-with-preview"
        class="flex flex-col gap-6 xl:grid xl:grid-cols-[minmax(0,3fr)_minmax(0,2fr)] xl:items-start"
      >
        <div class="min-w-0 xl:max-h-[calc(100dvh-15rem)] xl:overflow-y-auto xl:pr-2">
          <%!-- The Linked Exchange box's own form, empty: its input sits in
            the pipeline form below and names this one, since forms cannot
            nest. --%>
          <form
            id="pipeline-linked-exchange-form"
            phx-submit="update_exchange_link"
            phx-target={@myself}
            class="hidden"
          >
          </form>
          <form
            id="pipeline-editor-form"
            phx-hook="EditingFocus"
            phx-target={@myself}
            phx-change="validate"
            phx-submit="save"
            class="relative space-y-4"
          >
            <%!-- Two-column layout on large screens, single column on mobile.
             A fieldset so that one attribute disables every field and button
             in it for a member who may only read the pipeline. --%>
            <fieldset
              id="pipeline-editor-fields"
              disabled={@read_only}
              class={[
                "grid grid-cols-1 gap-6 min-w-0 border-0 p-0 m-0",
                "lg:grid-cols-[minmax(0,2fr)_minmax(0,3fr)] xl:grid-cols-1 2xl:grid-cols-[minmax(0,2fr)_minmax(0,3fr)]"
              ]}
            >
              <%!-- Left Column: Basic Fields + Conditions. Each column opens
                    with a header row of one height (`column_header_class/0`):
                    the source exchange and last match here, Steps beside
                    it, the preview selector in the third, so the boxes
                    under them start level. --%>
              <div id="pipeline-editor-column-details" data-editor-column="details" class="min-w-0">
                <.column_strip column="details" label="Details" icon="hero-chevron-double-right" />
                <div
                  id="pipeline-editor-details-content"
                  data-editor-content="details"
                  class="min-w-0 space-y-4"
                >
                  <div class={column_header_class()} data-editor-header>
                    <%!-- Read once the editor is connected. --%>
                    <.live_component
                      :if={@pipeline.id}
                      module={ReactiveProxyWeb.PipelinesLive.ActivityLinks}
                      id={"pipeline-editor-activity-#{@pipeline.id}"}
                      id_prefix="pipeline-editor-activity"
                      pipeline_id={@pipeline.id}
                      source_exchange_id={@linked_exchange_id}
                      copy_at={linked_copy_at(@given_pipeline, @linked_exchange_id)}
                      tenant_id={@tenant_id}
                      current_user={@current_user}
                      editor_last_match={@last_match}
                      refresh_target={@myself}
                    />
                    <.column_collapse
                      column="details"
                      class="ml-auto"
                      label="Details"
                      icon="hero-chevron-double-left"
                    />
                  </div>
                  <.linked_exchange_box
                    linked_exchange_id={@linked_exchange_id}
                    exchange_id_input={@exchange_id_input}
                    saved?={not is_nil(@pipeline.id)}
                    last_match_exchange_id={last_match_exchange_id(@last_match)}
                    opened_exchange_id={opened_exchange_id(assigns)}
                    myself={@myself}
                  />
                  <div class="relative">
                    <label
                      for="pipeline_name"
                      class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
                    >
                      Name
                    </label>
                    <input
                      type="text"
                      id="pipeline_name"
                      name="pipeline[name]"
                      value={@form[:name].value}
                      data-editing-node="meta"
                      data-editing-field="name"
                      phx-debounce="300"
                      required
                      class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                      placeholder="Enter pipeline name"
                    />
                    <EditingPresence.in_field collab={@collab} node="meta" field="name" />
                  </div>

                  <div class="relative">
                    <label
                      for="pipeline_description"
                      class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
                    >
                      Description (Optional)
                    </label>
                    <textarea
                      id="pipeline_description"
                      name="pipeline[description]"
                      rows="2"
                      data-editing-node="meta"
                      data-editing-field="description"
                      phx-debounce="300"
                      class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                      placeholder="Enter pipeline description"
                    >{@form[:description].value}</textarea>
                    <EditingPresence.in_field collab={@collab} node="meta" field="description" />
                  </div>

                  <%!-- One row for the three numbers; each help sentence sits
                       behind the ⓘ next to its label (field_hint/1) and is
                       still read out through aria-describedby. --%>
                  <div class="grid grid-cols-[minmax(0,3fr)_minmax(0,4fr)_minmax(0,5fr)] gap-2">
                    <div class="relative min-w-0">
                      <div class="flex items-center gap-1 mb-1">
                        <label
                          for="pipeline_priority"
                          class="text-sm font-medium text-gray-700 dark:text-gray-300 truncate"
                        >
                          Priority
                        </label>
                        <.field_hint id="pipeline_priority-hint">
                          Lower runs first: a pipeline with a lower number is tried before one with a higher number.
                        </.field_hint>
                      </div>
                      <input
                        type="number"
                        id="pipeline_priority"
                        name="pipeline[priority]"
                        value={@form[:priority].value}
                        min="1"
                        max="1000"
                        data-editing-node="meta"
                        data-editing-field="priority"
                        phx-debounce="300"
                        required
                        aria-describedby="pipeline_priority-hint"
                        class="w-full px-2 py-1.5 text-sm border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                        placeholder="100"
                      />
                      <EditingPresence.in_field collab={@collab} node="meta" field="priority" />
                    </div>

                    <div class="relative min-w-0">
                      <div class="flex items-center gap-1 mb-1">
                        <label
                          for="pipeline_deadline_ms"
                          class="text-sm font-medium text-gray-700 dark:text-gray-300 truncate"
                        >
                          Deadline (ms)
                        </label>
                        <.field_hint id="pipeline_deadline_ms-hint" align="center">
                          The steps' time budget per exchange, across the request and the response; the wait for the upstream does not count.
                        </.field_hint>
                      </div>
                      <input
                        type="number"
                        id="pipeline_deadline_ms"
                        name="pipeline[deadline_ms]"
                        value={@form[:deadline_ms].value}
                        min="1"
                        max="600000"
                        data-editing-node="meta"
                        data-editing-field="deadline_ms"
                        phx-debounce="300"
                        aria-describedby="pipeline_deadline_ms-hint"
                        class="w-full px-2 py-1.5 text-sm border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                        placeholder="10000"
                      />
                      <EditingPresence.in_field collab={@collab} node="meta" field="deadline_ms" />
                    </div>

                    <div class="relative min-w-0">
                      <div class="flex items-center gap-1 mb-1">
                        <label
                          for="pipeline_body_max_bytes"
                          class="text-sm font-medium text-gray-700 dark:text-gray-300 truncate"
                        >
                          Body limit (bytes)
                        </label>
                        <.field_hint id="pipeline_body_max_bytes-hint" align="right">
                          The largest body this pipeline's body steps take; 0 for no limit, empty for the tenant's body inspection cap. A body past the tenant's spool threshold is written to disk while the steps run. A limit above 16 MiB must refuse.
                        </.field_hint>
                      </div>
                      <input
                        type="number"
                        id="pipeline_body_max_bytes"
                        name="pipeline[body_max_bytes]"
                        value={@form[:body_max_bytes].value}
                        min="0"
                        data-editing-node="meta"
                        data-editing-field="body_max_bytes"
                        phx-debounce="300"
                        aria-describedby="pipeline_body_max_bytes-hint"
                        class="w-full px-2 py-1.5 text-sm border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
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
                      id="pipeline_deadline_ms-error"
                      class="text-xs text-red-600 dark:text-red-400"
                    >
                      Deadline {message}
                    </p>
                    <p
                      :for={{message, _opts} <- Keyword.get_values(@form.errors, :body_max_bytes)}
                      id="pipeline_body_max_bytes-error"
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
                        for="pipeline_over_limit"
                        class="text-sm font-medium text-gray-700 dark:text-gray-300"
                      >
                        Over the limit
                      </label>
                      <.field_hint id="pipeline_over_limit-hint" align="right">
                        What the body steps do with a body the proxy cannot hold: over this limit or the tenant's cap, body transformations off, a coding it cannot decode, an event stream or a 206.
                      </.field_hint>
                    </div>
                    <select
                      id="pipeline_over_limit"
                      name="pipeline[over_limit]"
                      data-editing-node="meta"
                      data-editing-field="over_limit"
                      aria-describedby="pipeline_over_limit-hint"
                      class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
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
                      id="pipeline_over_limit-error"
                      class="mt-1 text-xs text-red-600 dark:text-red-400"
                    >
                      Over the limit {message}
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
                          class="flex-1 px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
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
                          class="flex-1 min-w-0 px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                        />
                        <input
                          type="text"
                          name="value"
                          value={@new_label_value}
                          phx-blur="update_new_label"
                          phx-value-field="value"
                          phx-target={@myself}
                          placeholder="Value (e.g., prod)"
                          class="flex-1 min-w-0 px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                        />
                        <button
                          type="button"
                          phx-click="add_label"
                          phx-target={@myself}
                          class="flex-shrink-0 inline-flex items-center px-3 py-1 text-xs font-medium rounded-md bg-blue-600 text-white hover:bg-blue-700 focus:outline-none focus:ring-2 focus:ring-blue-500"
                        >
                          <.icon name="hero-plus" class="w-3 h-3 mr-1" /> Add
                        </button>
                      </div>
                    </div>
                  </div>

                  <.parameters_panel
                    parameters={Map.get(@pipeline, :parameters) || []}
                    continue?={continue?(@sections)}
                    undeclared={undeclared_reads(@sections, Map.get(@pipeline, :parameters) || [])}
                    errors={@parameter_errors}
                    read_only={@read_only}
                    collab={@collab}
                    myself={@myself}
                  />

                  <.context_panel
                    context={Map.get(@pipeline, :context) || []}
                    undeclared={
                      undeclared_context_writes(@sections, Map.get(@pipeline, :context) || [])
                    }
                    errors={@context_errors}
                    read_only={@read_only}
                    collab={@collab}
                    myself={@myself}
                  />

                  <.nesting_section
                    pipeline={@pipeline}
                    sections={@sections}
                    form={@form}
                    nesting_pipelines={@nesting_pipelines}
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
                        id="pipeline-add-condition-picker"
                        types={@condition_types}
                        target={@myself}
                        aria_label="Add match condition"
                      />
                    </div>

                    <%!-- The host pattern is one field: its two choices and
                         the pattern travel as one `set_meta`. --%>
                    <fieldset
                      id="pipeline-host-editing-field"
                      data-editing-node="meta"
                      data-editing-field="host_pattern"
                      class="relative min-w-0 border-0 p-0 m-0"
                    >
                      <.host_pattern_field form={@form} myself={@myself} class="mb-4" />
                      <%!-- Between the label and the host choices. --%>
                      <EditingPresence.in_field
                        collab={@collab}
                        node="meta"
                        field="host_pattern"
                        class="left-28 top-0.5"
                      />
                    </fieldset>

                    <ConditionEditor.rows
                      conditions={Map.get(@pipeline, :conditions) || %{}}
                      target={@myself}
                      proxy_user_options={@proxy_user_options}
                      editing_field="condition"
                    >
                      <:presence :let={{_key, condition}}>
                        <.condition_presence collab={@collab} condition={condition} />
                      </:presence>
                    </ConditionEditor.rows>
                    <.pipeline_body_matching_note
                      conditions={Map.get(@pipeline, :conditions, %{})}
                      enabled={@body_matching_enabled}
                      max_bytes={@body_match_max_bytes}
                      tenant_id={@tenant_id}
                    />
                  </div>
                </div>
              </div>

              <%!-- Right Column: the steps --%>
              <div id="pipeline-editor-column-pipeline" data-editor-column="pipeline" class="min-w-0">
                <.column_strip column="pipeline" label="Pipeline" icon="hero-chevron-double-left" />
                <div
                  id="pipeline-editor-pipeline-content"
                  data-editor-content="pipeline"
                  class="min-w-0 space-y-4"
                >
                  <.callout
                    :if={@session_form_errors != []}
                    id="editing-session-errors"
                    kind={:error}
                    size={:sm}
                  >
                    <p :for={message <- @session_form_errors}>{message}</p>
                  </.callout>
                  <.pipeline_sections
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
                    proxy_user_options={@proxy_user_options}
                    call_targets={@call_targets}
                    granted_proxy_users={@granted_proxy_users}
                    pipeline_id={@pipeline.id}
                    over_limit={@form[:over_limit].value}
                    collapsed_sections={@collapsed_sections}
                    variables_licensed?={@variables_licensed?}
                    site={@site}
                    myself={@myself}
                    var_refs={var_refs(assigns)}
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
                  />
                </div>
              </div>
            </fieldset>
            <%!-- The others' mouse pointers and text carets, drawn by the
                 EditingFocus hook over the form (relative to this layer). It
                 takes no clicks and patches leave it alone. Last child, so
                 the form's space-y leaves it no margin. --%>
            <div
              id="editing-cursors"
              phx-update="ignore"
              aria-hidden="true"
              class="pointer-events-none absolute inset-0 z-30 overflow-hidden"
              style="margin: 0"
            >
            </div>
          </form>
        </div>

        <aside
          id="pipeline-editor-preview-column"
          data-editor-column="preview"
          class="min-w-0 xl:max-h-[calc(100dvh-15rem)] xl:overflow-y-auto"
        >
          <.column_strip column="preview" label="Preview" icon="hero-chevron-double-left" />
          <div id="pipeline-editor-preview-content" data-editor-content="preview" class="min-w-0">
            <div class={[column_header_class(), "mb-4"]} data-editor-header>
              <PreviewPanel.selector
                :if={@pipeline.id && @preview_exchange_id}
                options={@preview_options}
                selected={@preview_kind}
                copy_at={@preview_copy_at}
                current_user={@current_user}
                target={@myself}
              />
              <.column_collapse
                column="preview"
                class="ml-auto"
                label="Preview"
                icon="hero-chevron-double-right"
              />
            </div>
            <p
              :if={@opened_exchange == :unavailable}
              id="pipeline-preview-opened-unavailable"
              class="mb-3 text-xs text-gray-600 dark:text-gray-300"
            >
              <.icon name="hero-information-circle" class="w-4 h-4 align-text-bottom" />
              The exchange you opened the editor from is not available: it is not recorded for this tenant, or you cannot read it.
            </p>
            <ReactiveDetailsView.details_empty
              :if={is_nil(@preview_exchange_id)}
              id="pipeline-preview-empty"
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
              descriptions={preview_descriptions(assigns)}
              streaming={step_streaming(@sections, @previous)}
              proxy_user_names={Map.new(@granted_proxy_users, &{&1.id, &1.display_name})}
              target={@myself}
              recorded_at={recorded_at(@preview_exchange)}
              recorded_by={PreviewPanel.recorded_by(@preview_exchange)}
              updating={@preview_running}
              failed={@preview_failed}
              sampling={if @preview_large, do: @preview_sampling}
              full_body={@preview_full}
              inputs={preview_input_rows(assigns)}
            />
          </div>
        </aside>
      </div>

      <EditingPanels.changes
        :if={@editing}
        items={@editing_changes}
        clients={@editing_clients}
        open={@editing_change_open}
        target={@myself}
      />

      <EditingPanels.activity
        :if={@editing}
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
    """
  end
end
