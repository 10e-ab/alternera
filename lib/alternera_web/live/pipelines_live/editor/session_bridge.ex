defmodule AlterneraWeb.PipelinesLive.Editor.SessionBridge do
  @moduledoc """
  The pipeline editor as a participant of the pipeline's editing session
  (`PipelinesLive.Editor`, `Alternera.Editing.Session`): it joins the
  session (`join_session/1`), sends the editor's changes as operations
  (`sync_session/1`), follows renames, shows refusals and resyncs, and
  takes in what the session tells it (`on_session_message/2`): the
  document (`show_document/2`), the others' operations, presence and
  cursors, the activity and the changes, the save check, the notes on
  folded sections and cards. The editor's `update/2` hands it the
  session's messages; `Editor.Events` calls it for the session's events.
  It logs through `Editor.log/2`, so a level the editor's tests set for
  the editor covers it, and tells the host through `Editor.notify_host/2`.

  ## Editing together

  The editor is a participant of the pipeline's editing session
  (`Alternera.Editing.Session`). The header (`#editing-presence`,
  `PipelinesLive.EditingPresence`) shows everyone in it. The
  `EditingFocus` hook on the form reports where this participant is
  (`editing_focus` with a node and a field or none, `editing_blur`): a
  click or focus anywhere in a node's card puts it in that node, and a
  field marked `data-editing-node` and `data-editing-field` puts it in
  that field. A node card shows the others in it, a solid chip each in
  their colour, with a left border and ring in the first one's colour
  (`<dom>-editing-participants`); a field shows the others in it and who is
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
  a folded section or card another participant's operation lands in says so
  for a few seconds (`<dom>-editing-note`, cleared by `send_update_after`).
  A branch or catch does the same on its header line, its chips open or
  folded. A card's subsections show who is in one of their fields on
  their heading line, open or closed (`<disclosure id>-editing`): Id &
  description (`step_id`, `description`), Advanced (`on_error`,
  `timeout_ms`), a plugin's Configuration (`settings`), a branch's Id &
  description. Header chips are the first participant and "+N" for the rest,
  names cut short, and give way to the title when the header is narrow.

  Presence never moves the page: field chips are drawn over it, a card's
  accent is a box shadow, header chips sit in one row of a fixed height,
  the draft note's line is kept from the start, and a step another participant
  renames keeps its key (and so its card, step editor and folding).

  The same hook draws the others' mouse pointers and text carets
  (`#editing-cursors`, an overlay over the form): it pushes
  `editing_cursor` `{kind, position}` (`"pointer"` with `node`, `field`,
  `rx`, `ry`: fractions of the box of the field, or else the node, under
  the mouse; `"caret"` with `node`, `field`, `offset` and `input`, the
  index of the text input among the field's; nil for none), which goes
  to the session as it is (`Session.cursor/4`), and gets the others' as
  the push event `"editing:cursor"`, with `"editing:participants"` (the ids
  still in the session) on every presence change. Nothing of it is kept
  in the assigns.

  Without the `:collaborative_editing` gate the session takes one editing
  user: a second one watches (`#editing-watching`, read-only), and gets
  *Start editing* once nobody else edits. The page's `read_only` (a member
  who may not write pipelines) is kept as `read_only_access`; `read_only`
  is that or watching.
  """

  import Phoenix.Component, only: [assign: 3, to_form: 1, update: 3]
  import Phoenix.LiveView, only: [connected?: 1]

  alias Alternera.Editing.Diff
  alias Alternera.Editing.Document
  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.Editing.SessionWatch
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Node
  alias Alternera.Pipelines.Step
  alias Alternera.Plugins.Configuration.StepDefaults
  alias AlterneraWeb.EditingFeedback
  alias AlterneraWeb.EditingPostedFields
  alias AlterneraWeb.Live.Shared.PipelineEditorHost
  alias AlterneraWeb.PipelinesLive.EditingInside
  alias AlterneraWeb.PipelinesLive.EditingPresence
  alias AlterneraWeb.PipelinesLive.Editor
  alias AlterneraWeb.PipelinesLive.Editor.Draft
  alias AlterneraWeb.PipelinesLive.Editor.PreviewRuntime
  alias AlterneraWeb.PipelinesLive.Editor.Save
  alias AlterneraWeb.PipelinesLive.Editor.TextMode
  alias AlterneraWeb.PipelinesLive.EditorSync
  alias AlterneraWeb.PipelinesLive.EditorTree
  alias AlterneraWeb.PipelinesLive.FlowRequestDraft

  # The Activity panel keeps as many entries as the session's snapshot
  # carries.
  @activity_kept 50

  # How long a folded section's or card's header shows what another
  # participant just did inside it.
  @note_ms 5_000

  @doc """
  Joins the pipeline's editing session once the editor is connected and
  knows its tenant; a socket already in one, or not connected yet, is
  returned as it is.
  """
  def join_session(socket) do
    cond do
      socket.assigns[:editing] -> socket
      not connected?(socket) -> socket
      is_nil(socket.assigns[:tenant_id]) -> socket
      true -> do_join_session(socket)
    end
  end

  defp do_join_session(socket) do
    %{tenant_id: tenant_id, given_pipeline: given} = socket.assigns

    # A new pipeline's draft is a session of its own under a random id; a
    # host that shows the editor again later (the Workbench's tab, after a
    # switch) names the one it started with (`new_document_id`).
    key =
      cond do
        given.id -> FlowRequestDraft.key(given)
        doc_id = socket.assigns[:new_document_id] -> Sessions.key(tenant_id, :pipeline, doc_id)
        true -> Sessions.new_key(tenant_id, :pipeline)
      end

    join_key(socket, key)
  end

  # Joins the session of `key`: the first join, or again under the same
  # key once the session went down (a new pipeline's draft keeps its key).
  defp join_key(socket, key) do
    %{current_user: user, given_pipeline: given} = socket.assigns

    mode = if socket.assigns.read_only_access, do: :watch, else: :edit

    # A session that idles out as it is joined is opened again
    # (`Sessions.with_session/3`).
    open_opts = open_opts(given, socket.assigns.tenant_id)

    # The host's own participant whose place this join takes (the flow's,
    # `FlowParallel.set_layout/3`), so the draft is never without one.
    replaces = socket.assigns[:hand_over]

    case Sessions.with_session(key, open_opts, &join_as(&1, user, mode, replaces)) do
      {:ok, pid, participant_id, snapshot, watching} ->
        SessionWatch.watch(pid, {:editing, key})

        socket
        |> assign(:editing, %{
          pid: pid,
          participant_id: participant_id,
          key: key,
          doc: snapshot.document,
          rev: snapshot.rev
        })
        |> assign(:editing_watching, watching)
        |> put_read_only()
        |> assign_snapshot_state(snapshot)
        |> show_document(snapshot.document)
        |> assign_session_errors(Map.get(snapshot, :errors, %{}))
        |> tell_new_draft(key)
        |> tell_session()

      {:error, {:draft_ended, info}} ->
        draft_ended(socket, key, info)

      error ->
        Editor.log(
          :error,
          "PipelinesLive.Editor: no editing session for #{inspect(key)}, editing without one: " <>
            inspect(error)
        )

        assign(socket, :editing, nil)
    end
  catch
    :exit, reason ->
      Editor.log(
        :error,
        "PipelinesLive.Editor: the editing session did not answer: #{inspect(reason)}"
      )

      assign(socket, :editing, nil)
  end

  # A new pipeline's draft that ended while this editor was not drawn (a
  # Workbench tab shown again): the host goes where it would have gone had
  # the editor been there, and nothing is opened under that key.
  defp draft_ended(socket, key, %{outcome: outcome}) do
    Editor.log(:warning, "PipelinesLive.Editor: draft #{inspect(key)} ended: #{inspect(outcome)}")

    case outcome do
      {:created, id} ->
        Save.created(socket, id, false, [])

      :discarded ->
        Editor.notify_host(socket, {:pipeline_draft_discarded, "This draft was discarded."})
    end

    assign(socket, :editing, nil)
  end

  # Joins in `mode`. Without the `:collaborative_editing` gate a session
  # takes one editing user: refused, the editor watches instead and names
  # who edits (`watching`, nil when editing).
  defp join_as(pid, user, mode, replaces) do
    case Session.join(pid, user, mode: mode, replaces: replaces) do
      {:ok, participant_id, snapshot} ->
        {:ok, pid, participant_id, snapshot, nil}

      {:error, {:editor_cap, names}} ->
        Editor.log(
          :warning,
          "PipelinesLive.Editor: #{Enum.join(names, ", ")} edits this pipeline and the licence allows one editor, watching"
        )

        case Session.join(pid, user, mode: :watch) do
          {:ok, participant_id, snapshot} -> {:ok, pid, participant_id, snapshot, names}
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
      do: Editor.notify_host(socket, {:pipeline_editor_watching, watching?})

    socket
    |> assign(:read_only, socket.assigns.read_only_access or watching?)
    |> assign(:editing_watching_told, watching?)
  end

  # A new pipeline has no id until it is saved; its draft's "new:<uuid>" is
  # what the page tells the assistant, so the agent can join the same draft.
  defp tell_new_draft(socket, {_tenant_id, :pipeline, "new:" <> _ = document_id}) do
    Editor.notify_host(socket, {:pipeline_editor_new_draft, document_id})
    socket
  end

  defp tell_new_draft(socket, _key), do: socket

  @doc """
  The session this editor is in, for the page: a live component has no
  unmount, so the page leaves it once it shows another editor or none
  (`Live.Shared.ModalEditorNav.release_session/2`).
  """
  def tell_session(%{assigns: %{editing: %{pid: pid, participant_id: participant_id}}} = socket) do
    Editor.notify_host(socket, {:pipeline_editor_session, socket.assigns.id, pid, participant_id})
    socket
  end

  def tell_session(socket), do: socket

  defp unsaved?(snapshot), do: snapshot.dirty and Map.get(snapshot, :changes, []) != []

  # Whether the draft has unsaved changes. The page, whose Close sits
  # outside the component and asks first while it has, hears when it
  # changes.
  defp put_dirty(socket, dirty?) do
    if socket.assigns[:editing_dirty_told] != dirty?,
      do: Editor.notify_host(socket, {:pipeline_editor_dirty, dirty?})

    socket
    |> assign(:editing_dirty, dirty?)
    |> assign(:editing_dirty_told, dirty?)
    |> tell_draft()
  end

  @doc """
  The Workbench's tab hears the draft when it changes (`draft_told`), so
  the editors open beside this one whose pipelines call it, or run inside
  it, preview on it (`Workbench.PipelineFlowItem`): the pipeline as the
  preview runs it and its name, nil while nothing is unsaved or it is not
  stored yet (nothing can name it). With it go the ids of the pipelines
  this one's preview runs on the way out (`PreviewInputs`' `outer`), so
  the tab knows whose drafts this preview takes. The flow page hosts
  one editor and hears none.
  """
  def tell_draft(%{assigns: %{host_tag: tag}} = socket) when not is_nil(tag) do
    draft =
      if socket.assigns[:editing_dirty] == true and is_binary(socket.assigns.pipeline.id) and
           Map.has_key?(socket.assigns, :sections) do
        pipeline = Save.preview_pipeline(socket)
        %{name: pipeline.name, pipeline: pipeline}
      end

    told = {draft, outer_ids(socket.assigns)}

    case socket.assigns do
      %{draft_told: ^told} ->
        socket

      _changed ->
        Editor.notify_host(socket, {:pipeline_editor_draft, draft, elem(told, 1)})
        assign(socket, :draft_told, told)
    end
  end

  def tell_draft(socket), do: socket

  defp outer_ids(assigns) do
    case assigns[:preview_inputs] do
      %{outer: [_ | _] = outer} -> Enum.map(outer, &to_string(Map.get(&1, :id)))
      _none -> []
    end
  end

  # What a pipeline not saved yet starts with: the fields the page gave the
  # editor (a seed from an exchange), the session's defaults for the rest.
  # What the session opens on when this join is the one that starts it: the
  # flow page opened it first (`FlowState.new_pipeline/4`), but a session
  # that idled out before this join is started again here, and a seeded
  # pipeline's draft has to start as it did, measured against a blank one,
  # or what the seed filled in stops being unsaved and Create is not
  # offered.
  defp open_opts(%{id: nil, name: nil} = given, _tenant_id), do: [seed: new_seed(given)]

  defp open_opts(%{id: nil} = given, tenant_id),
    do: [seed: new_seed(given), base_seed: blank_base(tenant_id)]

  defp open_opts(_given, _tenant_id), do: [seed: %{}]

  @doc """
  What a seeded new pipeline's changes are measured against: the tenant's
  blank pipeline's defaults (`blank_seed/1`).
  """
  @spec blank_base(String.t()) :: map()
  def blank_base(tenant_id), do: tenant_id |> PipelineEditorHost.blank_pipeline() |> blank_seed()

  @doc "A blank new pipeline's draft fields: its defaults and its steps."
  @spec blank_seed(map()) :: map()
  def blank_seed(blank) do
    blank
    |> Map.take([
      :priority,
      :enabled,
      :conditions,
      :deadline_ms,
      :over_limit,
      :failure_log_level,
      :request_body_index,
      :response_body_index | Flow.keys()
    ])
    |> Map.reject(fn {_field, value} -> is_nil(value) end)
  end

  @doc """
  What a new pipeline's draft opens on, from the pipeline it starts as (a
  blank one, or one seeded from a recorded exchange): its meta fields and
  its steps.
  """
  @spec new_seed(map()) :: map()
  def new_seed(given) do
    given
    |> Map.take(
      Enum.map(Document.meta_fields(), &String.to_existing_atom/1) ++
        [:conditions, :labels, :parameters, :context, :source_exchange_id | Flow.keys()]
    )
    |> Map.reject(fn {_field, value} -> is_nil(value) end)
  end

  @doc "An editing session's snapshot on the socket: whether the draft diverged, whether it is dirty, its participants and activity, any open confirmation cleared."
  def assign_snapshot_state(socket, snapshot) do
    socket
    |> assign(:editing_diverged, snapshot.diverged)
    |> assign(:editing_confirm, nil)
    |> assign(:editing_discard_confirm, false)
    |> put_dirty(unsaved?(snapshot))
    |> assign(:editing_participants, snapshot.participants)
    |> assign(:editing_activity, Map.get(snapshot, :activity, []))
    |> assign_changes(Map.get(snapshot, :changes, []))
    |> assign_can_start()
    |> tell_presence()
  end

  @doc """
  Tells the Workbench tab the editor is drawn in (`host_tag`) who is in
  the draft, `{:pipeline_editor_presence, participants, me}`, for its title row
  (`FlowComponents.frame_presence/1`); only when what the row draws
  changed, so a participant's typing or focus moving tells nothing. The flow
  page draws them in the editor's heading and hears none.
  """
  def tell_presence(%{assigns: %{host_tag: tag}} = socket) when not is_nil(tag) do
    participants = Enum.map(socket.assigns[:editing_participants] || [], &presence_fields/1)
    told = {participants, editing_me(socket)}

    case socket.assigns do
      %{presence_told: ^told} ->
        socket

      _changed ->
        Editor.notify_host(socket, {:pipeline_editor_presence, participants, elem(told, 1)})
        assign(socket, :presence_told, told)
    end
  end

  def tell_presence(socket), do: socket

  # What `EditingPresence.header/1` reads of a participant.
  defp presence_fields(participant),
    do: Map.take(participant, [:id, :name, :participant_kind, :mode, :remote])

  defp editing_me(%{assigns: %{editing: %{participant_id: id}}}), do: id
  defp editing_me(_socket), do: nil

  # A watcher may start editing once nobody else edits, here or on another
  # instance, unless it may not write pipelines at all.
  defp assign_can_start(socket) do
    me = socket.assigns.editing && socket.assigns.editing.participant_id

    can? =
      not is_nil(socket.assigns.editing_watching) and not socket.assigns.read_only_access and
        not Enum.any?(socket.assigns.editing_participants, fn participant ->
          participant.id != me and to_string(participant.mode) == "edit"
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
      |> Map.put(:parameters, Draft.parameter_rows(doc["parameters"]))
      |> Map.put(:context, Draft.context_rows(doc["context"]))

    socket
    |> assign(:pipeline, pipeline)
    |> assign(
      :sections,
      EditorTree.from_document(doc, socket.assigns.sections, &Draft.stored_skipped/3)
    )
    |> assign(:linked_exchange_id, doc["source_exchange_id"])
    |> assign(:form, to_form(Save.build_changeset(pipeline)))
    |> assign(:form_params, %{})
    |> Editor.assign_variable_warnings()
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
        parameters: Draft.stored_parameters(Map.get(socket.assigns.pipeline, :parameters)),
        context: Map.get(socket.assigns.pipeline, :context) || [],
        meta: form_meta(socket),
        linked_exchange_id: socket.assigns.linked_exchange_id,
        strip: &Draft.strip_direction/2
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
        |> show_step_defaults(doc, ops)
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
        Editor.log(
          :warning,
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
      case Session.apply(editing.pid, editing.participant_id, op) do
        {:ok, rev} ->
          {:cont, {:ok, rev, refused}}

        {:error, :gone = reason} ->
          Editor.log(
            :warning,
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

  # The session writes the pipeline's step defaults into a step it inserts
  # (`Editing.Document`, `Plugins.Configuration.StepDefaults`), and so does
  # `Diff.diff/2`, whose copy and operations come back with them; the
  # editor's tree still holds the step as it was built. When a step of a
  # plugin with defaults, or of one that continues on its own (Set), was
  # inserted, the editor shows the copy, so the new step's On error and
  # timeout read as stored; the Text layout's text is replaced too
  # (`TextMode.show_stamped/2`).
  defp show_step_defaults(socket, doc, ops) do
    defaults = StepDefaults.of_flow(doc)

    inserted =
      for %{"type" => "insert_node", "node" => %{} = node} <- ops,
          step <- node |> List.wrap() |> Node.steps_in(),
          kind = Node.step_kind(step),
          Map.has_key?(defaults, kind) or Step.initial_policy(kind) != "fail",
          do: Node.id(step)

    socket = if inserted == [], do: socket, else: show_document(socket, doc)
    TextMode.show_stamped(socket, Enum.filter(inserted, &is_binary/1))
  end

  defp doc_with(doc, ops) do
    Enum.reduce(ops, doc, fn op, doc ->
      case Document.apply(doc, op) do
        {:ok, doc, _applied} ->
          doc

        {:error, reason} ->
          Editor.log(
            :warning,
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

  # Where this participant is goes by the node's id: typing in its Id field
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
    |> assign_session_errors(Map.get(snapshot, :errors, %{}))
  catch
    :exit, reason ->
      Editor.log(
        :error,
        "PipelinesLive.Editor: the editing session is gone (#{inspect(reason)}), joining again"
      )

      rejoin(socket, editing.key)
  end

  defp resync(socket), do: socket

  # The session went down (`SessionWatch`) or stopped answering: joined
  # again under the same key, which starts a fresh session from the draft
  # row. Not connected or without a tenant, it is left to `join_session/1`.
  defp rejoin(socket, key) do
    socket = assign(socket, :editing, nil)

    if connected?(socket) and socket.assigns[:tenant_id],
      do: join_key(socket, key),
      else: socket
  end

  # The pipeline fields another participant set: a Save does not take them from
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

  # Another participant's values into the fields this page shows: LiveView leaves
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

  @doc """
  A message of the editing session, which the host forwards to the
  editor's `update/2`: the others' operations, a resync, a divergence,
  presence and cursors, activity, changes, the save check's errors, a
  commit or a discard. An editor that is not in a session ignores them
  all, and one that is ignores a message it does not know.
  """
  def on_session_message(%{assigns: %{editing: nil}} = socket, _message), do: socket

  def on_session_message(socket, {:ops, rev, entries}) do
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
                Editor.log(
                  :warning,
                  "PipelinesLive.Editor: another participant's #{inspect(op["type"])} does not apply to the copy: #{inspect(reason)}"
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
        # A step another participant renamed keeps its key (its card, its step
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
        |> PreviewRuntime.draft_changed()

      true ->
        socket |> resync() |> PreviewRuntime.draft_changed()
    end
  end

  def on_session_message(socket, {:resync, snapshot}) do
    before = socket.assigns.editing.doc
    # What changed against this copy, as the operations that would have
    # done it: the same marks and pushes as another participant's operations.
    %{ops: changed} = Diff.diff(before, snapshot.document)

    socket
    |> assign(:editing, %{socket.assigns.editing | doc: snapshot.document, rev: snapshot.rev})
    |> mark_stale(changed)
    |> assign_snapshot_state(snapshot)
    |> show_document(snapshot.document)
    |> assign_session_errors(Map.get(snapshot, :errors, %{}))
    |> push_field_values(
      EditorSync.field_values(before, snapshot.document, changed) ++
        condition_values(socket, before, snapshot.document, changed)
    )
    |> PreviewRuntime.draft_changed()
  end

  def on_session_message(socket, {:diverged, info}),
    do: socket |> assign(:editing_diverged, info) |> assign(:editing_confirm, nil)

  def on_session_message(socket, {:presence, participants}) do
    socket
    |> assign(:editing_participants, participants)
    |> assign_can_start()
    |> tell_presence()
    |> EditingFeedback.push("editing:participants", %{
      ids: Enum.map(participants, & &1.id),
      typing: for(participant <- participants, participant[:typing], do: participant.id)
    })
    |> EditingFeedback.after_presence(participants, socket.assigns.editing.doc)
  end

  # Another participant's pointer or caret: straight on to the EditingFocus
  # hook, which draws it. No assign, no render.
  def on_session_message(socket, {:cursor, info}) do
    EditingFeedback.push(socket, "editing:cursor", %{
      participant_id: info.participant_id,
      name: info.name,
      kind: info.kind,
      position: info.position,
      color: EditingPresence.solid_color(info.participant_id)
    })
  end

  def on_session_message(socket, {:activity, entries}),
    do: update(socket, :editing_activity, &Enum.take(&1 ++ entries, -@activity_kept))

  # Undone back to what is stored, the draft has nothing to save (the flow's
  # bar says the same, `FlowState`). The session's latest word decides, so
  # one that lands after a newer edit is put right by the next.
  def on_session_message(socket, {:changes, items}) do
    socket
    |> assign_changes(items)
    |> put_dirty(items != [])
  end

  def on_session_message(socket, {:errors, errors}), do: assign_session_errors(socket, errors)

  # A new pipeline saved by another member of its draft (the assistant, a
  # colleague): the session ended with the create, so the editor follows
  # it to the stored pipeline as after its own Save. Its own save has
  # already let go of `editing` by the time this arrives.
  def on_session_message(
        %{assigns: %{editing: %{key: {_tenant_id, :pipeline, "new:" <> _}}}} = socket,
        {:committed, %{created: true, pipeline_id: id}}
      ) do
    # Someone else's save: its warnings were theirs to see.
    Save.created(socket, id, false, [])

    socket
    |> put_dirty(false)
    |> assign(:editing, nil)
  end

  def on_session_message(socket, {:committed, _info}) do
    socket
    |> put_dirty(false)
    |> assign(:editing_confirm, nil)
    |> assign(:editing_discard_confirm, false)
  end

  def on_session_message(socket, :discarded) do
    socket
    |> assign(:editing, nil)
    |> assign(:form_error, "This pipeline was deleted, or its draft discarded, elsewhere.")
  end

  # The session this editor is in went down (`Editing.SessionWatch`): it
  # joins the same draft again. One about a session it already left, or
  # rejoined since, is old news.
  def on_session_message(
        %{assigns: %{editing: %{pid: pid, key: key}}} = socket,
        {:session_down, pid, reason}
      ) do
    Editor.log(
      :warning,
      "PipelinesLive.Editor: the editing session of #{inspect(key)} went down " <>
        "(#{inspect(reason)}), joining again"
    )

    rejoin(socket, key)
  end

  def on_session_message(socket, _message), do: socket

  # The fields the Access block shows the errors of.
  @access_fields ~w(access_groups access_scopes access_clients)

  # The session's save check, live: messages about a node go on its card
  # (by its key), the others above the steps, each with what it is about
  # (the check's own messages are as short as "is invalid"). They replace
  # the previous check's, never the refusals the editor itself shows. The
  # access fields' go to the Access block instead (`:session_access_errors`,
  # which shows them when the form has none of its own: a form rebuilt from
  # the draft, on joining it or after another's edit, has not checked them),
  # so they are left out above the steps (`:session_errors_above_steps`);
  # the Text layout, which has no Access block, keeps them
  # (`:session_form_errors`).
  defp assign_session_errors(socket, errors) do
    keys =
      socket.assigns.sections
      |> EditorTree.walk()
      |> Map.new(fn {node, _list, _index} -> {Map.get(node, :doc_id), node.key} end)

    {by_node, other} =
      Enum.reduce(errors, {%{}, []}, fn {where, messages}, {by_node, other} ->
        case Map.fetch(keys, where) do
          {:ok, key} -> {Map.put(by_node, key, messages), other}
          :error -> {by_node, other ++ Enum.map(messages, &about(where, &1))}
        end
      end)

    access =
      for {field, messages} <- errors,
          field in @access_fields,
          message <- messages,
          do: {String.to_existing_atom(field), message}

    socket
    |> assign(:session_errors, by_node)
    |> assign(:session_form_errors, other)
    |> assign(:session_access_errors, access)
    |> assign(
      :session_errors_above_steps,
      errors
      |> Enum.reject(fn {where, _} -> Map.has_key?(keys, where) or where in @access_fields end)
      |> Enum.flat_map(fn {where, messages} -> Enum.map(messages, &about(where, &1)) end)
    )
  end

  defp about("pipeline", message), do: message
  defp about(where, message), do: "#{where}: #{message}"

  # The draft's changes (`Editing.DraftDiff`); a diff left open stays open
  # while its item is still there.
  defp assign_changes(socket, items) when is_list(items) do
    keys = MapSet.new(items, & &1.key)

    socket
    |> assign(:editing_changes, items)
    |> update(:editing_change_open, &MapSet.intersection(&1, keys))
  end

  # Another participant's operations that land inside a folded section or card:
  # its header says so, in that participant's colour, for `@note_ms`. An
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
        color: EditingPresence.name_solid_color(entry[:by], socket.assigns.editing_participants)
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
  ── where this participant is ────────────────────────────────────────────────

  The `EditingFocus` hook reports the node this participant is in, and the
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
      Session.focus(editing.pid, editing.participant_id, node, field)
      assign(socket, :editing_focus, new)
    end
  end
end
