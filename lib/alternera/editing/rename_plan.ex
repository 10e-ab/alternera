defmodule Alternera.Editing.RenamePlan do
  @moduledoc """
  What renaming a pipeline's declared names changes in the tenant's other
  pipelines: the plan the save-time wizard puts to the person, one affected
  pipeline at a time (`AlterneraWeb.PipelinesLive.RenameWizard`).

  `changes/2` says which names a save renames, as `{kind, old, new}`: the
  stored declarations against the draft's, entry by entry by position, an
  entry whose type stayed and whose name changed from one it had (not an
  entry just added), the old name gone from the list and the new one not in
  it before. A name moved and renamed at once is not seen as a rename. A
  store a step writes is renamed in that step's settings
  (`write_renames/4`). Four kinds reach other pipelines:

    * `:input`, an input parameter (`parameter_renames/3`, kind `input`):
      each pipeline that calls the edited one (`Pipelines.Callers`) passes
      it by name in its Call and For each steps (`call_sites/3`, the `name`
      of an entry of `settings.inputs`, form `:call_input`). A Script that
      calls the pipeline (`pipeline.call`) passes a table the proxy cannot
      read: it is named in the item's notes and left as it is;
    * `:inner`, an inner parameter of a wrapper (kind `inner`): the
      endpoints that can run inside it (`Nesting.inner/2`) fill it with a
      To row or a step's target `{"in": "outer"}` (`Nesting.outer_sites/1`);
    * `:context`, a context name the edited pipeline declares
      (`context_renames/2`): the pipelines inside it (`Nesting.inside/2`)
      and the pipelines they call, at any depth, read it
      (`ContextRefs.sites/1`);
    * `:store`, a store a Store step puts or updates: every other pipeline
      that reads or writes it (`StoreRefs.sites/1`). The values kept under
      the old name, and its store settings, stay there
      (`general_notes/2`).

  A variable a step writes under a new name is renamed in the pipeline
  alone (`write_renames/4` for the editors): a pipeline's variables are its
  own, and the save refuses a read of one it does not write.

  Nesting is decided on the edited pipeline as its draft has it (`subject/2`)
  and on each other pipeline as its draft has it, else as stored. A
  pipeline whose match only overlaps the wrapper's (`:may_match`), one that
  reads the context because a pipeline inside calls it, and one inside a
  second wrapper that declares the same name are items with a note: the
  person decides. A place the rewrite leaves (a script it cannot rewrite
  safely, a script reading the whole `context`) is a note too.

  A pipeline whose stored version uses nothing renamed but whose draft does
  is an item too, for the draft alone. Callers come first, then the
  pipelines around and inside, each group by name.

  Nothing is kept: the editor builds the plan when Save opens the wizard and
  again at the final save (`Alternera.Editing.RenameApply`).
  """

  require Ash.Query
  require Logger

  alias Alternera.Editing.Document
  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.Pipelines.Callers
  alias Alternera.Pipelines.CallInputs
  alias Alternera.Pipelines.Declarations
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Nesting
  alias Alternera.Pipelines.Node
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Refs
  alias Alternera.Pipelines.Refs.Ref
  alias Alternera.Pipelines.Refs.Rewrite
  alias Alternera.Pipelines.Refs.Walk
  alias Alternera.Pipelines.StepAnalysis
  alias Alternera.Pipelines.Store
  alias Alternera.Pipelines.StoreConfig
  alias Alternera.Pipelines.StoreRefs
  alias Alternera.Pipelines.VarRefs
  alias Alternera.SystemActor

  @typedoc "A declared name renamed: `{old, new}`."
  @type rename :: {String.t(), String.t()}

  @typedoc "The kinds of name a rename carries into other pipelines."
  @type kind :: :input | :inner | :context | :var | :store

  @typedoc "A declared name of `kind` renamed: `{kind, old, new}`."
  @type change :: {kind(), String.t(), String.t()}

  @typedoc """
  One affected pipeline: `id` (nil for a pipeline not saved yet, known only
  by its draft), `name`, `stored` (its sections as stored, `lists`, and
  renamed, `renamed`, with the places `sites`; nil when the stored version
  uses nothing renamed), `draft` (its open draft with unsaved edits:
  `document_id`, `rev`, `editing` (who has it open), `last_editor`, the
  `document` renamed and the `sites`; nil without one, or when it uses
  nothing renamed), `notes` (what the plan leaves as it is or is not sure
  of, said in words) and `updated_at`, the stored version the plan was
  built on.
  """
  @type item :: %{
          id: String.t() | nil,
          name: String.t(),
          stored: map() | nil,
          draft: map() | nil,
          notes: [String.t()],
          updated_at: DateTime.t() | nil
        }

  @subject_fields [
    :id,
    :name,
    :tenant_id,
    :host_pattern,
    :priority,
    :enabled,
    :private,
    :conditions,
    :parameters,
    :context
  ]

  # -- what a save renames ----------------------------------------------------------

  @doc """
  The parameters of kind `kind` (`"input"`, the default, or `"inner"`) that
  `later` renames of `before` (both a pipeline's `parameters`), as `{old,
  new}` in their order.
  """
  @spec parameter_renames(term(), term(), String.t()) :: [rename()]
  def parameter_renames(before, later, kind \\ "input") do
    declaration_renames(entries(before), entries(later), &(Declarations.kind(&1) == kind))
  end

  @doc """
  The parameters `later` renames of `before` that the pipeline reads as
  `input.<name>` itself: its input and its inner parameters.
  """
  @spec own_renames(term(), term()) :: [rename()]
  def own_renames(before, later),
    do: parameter_renames(before, later, "input") ++ parameter_renames(before, later, "inner")

  @doc "The context names `later` renames of `before` (both a pipeline's `context`)."
  @spec context_renames(term(), term()) :: [rename()]
  def context_renames(before, later),
    do: declaration_renames(entries(before), entries(later), fn _entry -> true end)

  @doc """
  What saving `document` (a draft) over `stored` (the pipeline as stored)
  renames that other pipelines use: input and inner parameters, context
  names, then the stores its steps write (`write_renames/4`, each step
  paired by its id). A variable is not among them: a pipeline's variables
  are its own (the save refuses a read of one no step of the pipeline
  writes), so a renamed one has no other pipeline to reach.
  """
  @spec changes(map(), map()) :: [change()]
  def changes(stored, document) do
    tag(:input, parameter_renames(Map.get(stored, :parameters), document["parameters"])) ++
      tag(
        :inner,
        parameter_renames(Map.get(stored, :parameters), document["parameters"], "inner")
      ) ++
      tag(:context, context_renames(Map.get(stored, :context), document["context"])) ++
      for(
        {:store, _old, _new} = change <-
          steps_write_renames(lists_of(stored), document_lists(document)),
        do: change
      )
  end

  defp steps_write_renames(before_lists, later_lists) do
    before_steps =
      for {_path, step} <- Walk.steps(before_lists),
          id = Walk.step_id(step),
          into: %{},
          do: {id, step}

    for {_path, step} <- Walk.steps(later_lists),
        before = Map.get(before_steps, Walk.step_id(step)),
        before != nil,
        change <- write_renames(before, step, before_lists, later_lists),
        uniq: true,
        do: change
  end

  @doc """
  The variables and stores `later` (a step's new form) renames of what
  `before` (the same step) writes, as `{kind, old, new}`: a place the step
  writes (a To row or target `{"in": "vars"}`, a Store step's store when
  it puts or updates) whose name changed, when `later_lists` (the
  pipeline's sections with `later`) write the old name nowhere else, and
  `before_lists` (with `before`) use the new one nowhere yet, so a rename
  never merges two names. A name typed into a script is not a place: the
  script's text says what it reads.
  """
  @spec write_renames(map(), map(), map(), map()) :: [change()]
  def write_renames(before, later, before_lists, later_lists) do
    for kind <- [:var, :store],
        {old, new} <- step_write_renames(before, later, kind),
        old not in written(later_lists, kind),
        new not in Refs.names(Refs.sites(before_lists, kind)),
        valid_name?(kind, new),
        do: {kind, old, new}
  end

  # The written places of `kind` in the step, paired by their path in it.
  # An editor may store a step's places in another shape when it saves (a
  # Script step's one To row kept in `targets` becomes `target`), so the
  # one place left over on each side, its path changed, is paired too.
  defp step_write_renames(before, later, kind) do
    before_names = step_writes(before, kind)
    after_names = step_writes(later, kind)

    in_place =
      for {path, old} <- before_names,
          Map.has_key?(after_names, path),
          do: {old, Map.fetch!(after_names, path)}

    reshaped =
      case {left_over(before_names, after_names), left_over(after_names, before_names)} do
        {[old], [new]} -> [{old, new}]
        _none_or_many -> []
      end

    for {old, new} <- in_place ++ reshaped,
        old != "" and is_binary(new) and new != "" and new != old,
        uniq: true,
        do: {old, new}
  end

  defp left_over(names, others), do: names |> Map.drop(Map.keys(others)) |> Map.values()

  defp step_writes(step, :var) do
    for %Ref{role: :write, form: :location, name: name, path: path} <- VarRefs.sites(step),
        into: %{},
        do: {path, name}
  end

  defp step_writes(step, :store) do
    for %Ref{role: :write, form: :location, name: name, path: path} <-
          StoreRefs.sites([stringify(step)]),
        into: %{},
        do: {path, name}
  end

  defp written(lists, kind) do
    for %Ref{role: :write, name: name} <- Refs.sites(lists, kind),
        is_binary(name),
        uniq: true,
        do: name
  end

  defp valid_name?(:var, name), do: CallInputs.name?(name)
  defp valid_name?(:store, name), do: Store.valid_name?(name)

  defp tag(kind, renames), do: for({old, new} <- renames, do: {kind, old, new})

  @doc """
  The edited pipeline as its save will store it, for the plan: `stored`'s
  id, name and tenant with `document`'s match, declarations and sections.
  The name stays the stored one: the callers that name it use that one.
  """
  @spec subject(map(), map()) :: map()
  def subject(stored, document) do
    document
    |> Document.to_stored()
    |> Map.take(@subject_fields ++ Flow.keys())
    |> Map.merge(Map.take(stored, [:id, :name, :tenant_id]))
  end

  defp declaration_renames(before, later, kept?) do
    before_names = Enum.map(before, &name/1)
    later_names = Enum.map(later, &name/1)

    for {old, new} <- Enum.zip(before, later),
        kept?.(old) and kept?.(new),
        field(old, "type") == field(new, "type"),
        old_name = name(old),
        new_name = name(new),
        # An entry just added has no name yet: naming it renames nothing.
        is_binary(old_name) and old_name != "" and is_binary(new_name) and old_name != new_name,
        CallInputs.name?(new_name),
        old_name not in later_names,
        new_name not in before_names,
        do: {old_name, new_name}
  end

  # -- the places, in one pipeline --------------------------------------------------

  @doc """
  The places in `lists` (a pipeline's sections, stored or a draft's) where a
  Call or For each step that calls the pipeline named by `targets`
  (`Callers.targets/1`) passes the input `old`: the entry of its
  `settings.inputs`, form `:call_input`.
  """
  @spec call_sites(map(), [String.t()], String.t()) :: [Ref.t()]
  def call_sites(lists, targets, old) when is_map(lists) do
    index = Walk.index(lists)

    for {path, step} <- Walk.steps(lists),
        Walk.field(step, "plugin") in Node.pipeline_steps(),
        Callers.calls_step?(stringify(step), targets),
        settings = Walk.fetch_settings(step),
        inputs_key = Walk.key_in(settings, "inputs"),
        {%{} = input, at} <- Enum.with_index(List.wrap(Walk.field(settings, "inputs"))),
        trimmed(Walk.field(input, "name")) == old,
        do:
          Refs.place(
            %Ref{
              kind: :input,
              name: old,
              path: path ++ [Walk.settings_key(step), inputs_key, at],
              form: :call_input,
              role: :write
            },
            index
          )
  end

  @doc """
  `lists` with `changes` made: the Call and For each steps that call
  `targets` pass the renamed inputs under their new names, and the inner
  parameters and context names they fill and read follow
  (`Refs.rename/5`): `{lists, sites, left}`, `left` the places left as they
  were, each `{:uncertain, reason}`.
  """
  @spec rename(map(), [String.t()], [change()]) :: {map(), [Ref.t()], [Ref.t()]}
  def rename(lists, targets, changes) do
    Enum.reduce(changes, {lists, [], []}, fn
      {:input, old, new}, {lists, sites, left} ->
        found = call_sites(lists, targets, old)
        {lists, done, more} = Rewrite.apply(lists, found, :input, old, new)
        {lists, sites ++ done, left ++ more}

      {kind, old, new}, {lists, sites, left} ->
        case Refs.rename(lists, kind, old, new) do
          {:ok, lists, done} -> {lists, sites ++ done, left}
          {:partial, lists, done, more} -> {lists, sites ++ done, left ++ more}
        end
    end)
  end

  # -- the plan -----------------------------------------------------------------------

  @doc """
  The plan for `changes` of `edited` (`subject/2`, or a stored pipeline):
  `{:ok, [item]}`, or the read's error (logged). No changes, no items.
  """
  @spec plan(map(), [change()], keyword()) :: {:ok, [item()]} | {:error, term()}
  def plan(edited, changes, opts \\ [])
  def plan(_edited, [], _opts), do: {:ok, []}
  def plan(%{id: nil}, _changes, _opts), do: {:ok, []}

  def plan(%{tenant_id: tenant_id} = edited, changes, _opts) do
    with {:ok, pipelines} <- others(edited) do
      drafts = open_drafts(tenant_id, to_string(edited.id))
      stored_ids = MapSet.new(pipelines, &to_string(&1.id))

      entries =
        Enum.map(pipelines, &entry(&1, Map.get(drafts, to_string(&1.id)))) ++
          for {document_id, draft} <- drafts,
              not MapSet.member?(stored_ids, document_id),
              String.starts_with?(document_id, "new:"),
              do: entry(nil, draft)

      # The edited pipeline's call targets, read once for every entry.
      reach =
        edited |> reach(entries, changes) |> Map.put(:targets, Callers.targets(edited))

      items =
        for entry <- entries,
            item = item(entry, edited, changes, reach),
            item != nil,
            do: item

      {:ok, Enum.sort_by(items, &{group(&1, reach), String.downcase(&1.name || "")})}
    end
  end

  @doc """
  The plan for saving the draft of `session` (an editing session's pid) as
  `actor`: `{:ok, edited, changes, items}`, the edited pipeline as the save
  stores it (`subject/2`), the names the draft renames and the affected
  pipelines; `:none` when the save renames nothing another pipeline uses
  (or the draft is of a pipeline not saved yet, which nothing names, or a
  request's draft), or
  `{:error, message}` (logged).
  """
  @spec for_session(pid(), String.t(), term()) ::
          {:ok, map(), [change()], [item()]} | :none | {:error, String.t()}
  def for_session(session, tenant_id, actor) do
    with {:ok, document_id, document} <- draft_of(session),
         {:ok, stored} <- stored(document_id, tenant_id, actor),
         changes when changes != [] <- changes(stored, document),
         edited = subject(stored, document),
         {:ok, [_ | _] = items} <- plan(edited, changes) do
      {:ok, edited, changes, items}
    else
      {:error, message} when is_binary(message) -> {:error, message}
      {:error, _logged} -> {:error, "The pipelines this rename reaches could not be read."}
      _none -> :none
    end
  end

  defp draft_of(session) do
    case Session.snapshot(session) do
      %{document_id: "new:" <> _} -> :none
      # Nothing calls a request's draft: the others follow when it is built.
      %{kind: :request_draft} -> :none
      %{document_id: id, document: %{} = document} -> {:ok, id, document}
      _other -> :none
    end
  catch
    :exit, reason ->
      Logger.error("Rename plan: the editing session did not answer: #{inspect(reason)}")
      {:error, "The draft did not answer. Try again."}
  end

  defp stored(id, tenant_id, actor) do
    case Ash.get(Pipeline, id, actor: actor, tenant: tenant_id) do
      {:ok, pipeline} ->
        {:ok, pipeline}

      {:error, error} ->
        Logger.error("Rename plan: pipeline #{id} not read: #{inspect(error)}")
        {:error, "The pipeline could not be read."}
    end
  end

  @doc "How many places the plan's `item` renames, its stored version's and its draft's."
  @spec count(item()) :: non_neg_integer()
  def count(item) do
    length((item.stored && item.stored.sites) || []) +
      length((item.draft && item.draft.sites) || [])
  end

  # -- who the changes reach ----------------------------------------------------------

  # One other pipeline: its stored version, its open draft, and how it
  # nests, as its draft has it when it has one.
  defp entry(pipeline, draft) do
    view =
      case {pipeline, draft} do
        {pipeline, nil} ->
          pipeline

        {nil, draft} ->
          draft_view(draft) |> Map.put(:id, draft.document_id)

        {pipeline, draft} ->
          Map.merge(pipeline, Map.drop(draft_view(draft), [:id, :name]))
      end

    %{key: to_string(view.id), pipeline: pipeline, draft: draft, view: view}
  end

  defp draft_view(draft) do
    draft.document
    |> Document.to_stored()
    |> Map.take(@subject_fields ++ Flow.keys())
  end

  # The pipelines the inner and context changes reach, by key: `inner`
  # the endpoints inside the edited wrapper (`%{key => class}`), `context`
  # the pipelines inside it (`{:inside, class}`) and the ones those call,
  # at any depth (`{:called, caller names}`).
  defp reach(edited, entries, changes) do
    kinds = MapSet.new(changes, &elem(&1, 0))
    views = Enum.map(entries, & &1.view)

    %{
      inner:
        if(MapSet.member?(kinds, :inner),
          do: Map.new(Nesting.inner(edited, views), &{to_string(&1.pipeline.id), &1.class}),
          else: %{}
        ),
      context: if(MapSet.member?(kinds, :context), do: context_reach(edited, views), else: %{}),
      views: views
    }
  end

  defp context_reach(edited, views) do
    inside =
      Map.new(Nesting.inside(edited, views), &{to_string(&1.pipeline.id), {:inside, &1.class}})

    called(edited, views, inside)
  end

  # The pipelines called by the edited one or by one already reached, until
  # no more are found.
  defp called(edited, views, reached) do
    within = [edited | Enum.filter(views, &Map.has_key?(reached, to_string(&1.id)))]

    found =
      for view <- views,
          key = to_string(view.id),
          not Map.has_key?(reached, key),
          callers = Callers.callers_in(view, within),
          callers != [],
          into: %{},
          do: {key, {:called, Enum.map(callers, & &1.name)}}

    if found == %{}, do: reached, else: called(edited, views, Map.merge(reached, found))
  end

  # The changes that apply to `entry`: an input to every pipeline (only a
  # caller passes it), an inner parameter and a context name to the ones
  # the edited pipeline reaches, and a store to every one.
  defp applying(changes, entry, reach) do
    Enum.filter(changes, fn
      {:input, _old, _new} -> true
      {:inner, _old, _new} -> Map.has_key?(reach.inner, entry.key)
      {:context, _old, _new} -> Map.has_key?(reach.context, entry.key)
      {:store, _old, _new} -> true
    end)
  end

  defp lists_of(pipeline), do: Map.new(Flow.keys(), &{&1, Flow.get(pipeline, &1)})

  defp document_lists(document),
    do: Map.new(Flow.names(), &{&1, List.wrap((document || %{})[&1])})

  # Callers first, then the pipelines around and inside, then the ones
  # sharing a store.
  defp group(%{id: id, draft: draft} = item, reach) do
    key = id || (draft && draft.document_id)
    kinds = item |> sites() |> MapSet.new(& &1.kind)

    cond do
      MapSet.member?(kinds, :input) -> 0
      Map.has_key?(reach.inner, key) or Map.has_key?(reach.context, key) -> 1
      MapSet.member?(kinds, :store) -> 2
      # Reached some other way (a Script step's `pipeline.call` note):
      # shown with the callers, which is where such a call belongs.
      true -> 0
    end
  end

  defp sites(item),
    do: ((item.stored && item.stored.sites) || []) ++ ((item.draft && item.draft.sites) || [])

  # -- one pipeline -----------------------------------------------------------------

  defp item(entry, edited, changes, reach) do
    changes = applying(changes, entry, reach)
    targets = reach.targets
    stored = entry.pipeline && stored_part(entry.pipeline, targets, changes)
    draft = entry.draft && draft_part(entry.draft, targets, changes)
    left = left_notes(stored, draft)
    calls = script_calls(entry, targets, changes)

    if stored == nil and draft == nil and left == [] and calls == [] do
      nil
    else
      entry
      |> identity()
      |> Map.merge(%{
        stored: without_left(stored),
        draft: without_left(draft),
        notes: calls ++ reach_notes(entry, edited, changes, reach) ++ left
      })
    end
  end

  # An item's pipeline: its id, name and the stored version the plan read;
  # a pipeline not saved yet by its draft's name.
  defp identity(%{pipeline: nil, draft: draft}),
    do: %{id: nil, name: draft_name(draft), updated_at: nil}

  defp identity(%{pipeline: pipeline}),
    do: %{id: to_string(pipeline.id), name: pipeline.name, updated_at: pipeline.updated_at}

  defp without_left(nil), do: nil
  defp without_left(part), do: Map.delete(part, :left)

  defp stored_part(pipeline, targets, changes) do
    lists = Map.new(Flow.keys(), &{&1, Flow.get(pipeline, &1)})

    case rename(lists, targets, changes) do
      {_lists, [], []} -> nil
      {renamed, sites, left} -> %{lists: lists, renamed: renamed, sites: sites, left: left}
    end
  end

  defp draft_part(draft, targets, changes) do
    document = draft.document || %{}
    lists = Map.new(Flow.names(), &{&1, List.wrap(document[&1])})

    case rename(lists, targets, changes) do
      {_lists, [], []} ->
        nil

      {renamed, sites, left} ->
        %{
          document_id: draft.document_id,
          rev: draft.rev,
          last_editor: draft.last_editor,
          editing: draft.editing,
          lists: lists,
          document: Map.merge(document, renamed),
          sites: sites,
          left: left
        }
    end
  end

  # The places the rewrite left, once each: a script it could not rewrite
  # safely, one reading the whole `context`.
  defp left_notes(stored, draft) do
    [stored, draft]
    |> Enum.flat_map(&((&1 && &1.left) || []))
    |> Enum.map(fn %Ref{node: node, certainty: certainty} ->
      reason =
        case certainty do
          {:uncertain, reason} -> reason
          _certain -> "it could not be rewritten"
        end

      "Step #{node || "a step"}: #{reason}; it is left as it is."
    end)
    |> Enum.uniq()
  end

  # The steps that call the pipeline in a way the plan cannot follow: a
  # script's `pipeline.call` passes a table the proxy does not read.
  defp script_calls(entry, targets, changes) do
    if Enum.any?(changes, &match?({:input, _old, _new}, &1)) do
      [
        entry.pipeline && Map.new(Flow.keys(), &{&1, Flow.get(entry.pipeline, &1)}),
        entry.draft && entry.draft.document
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.flat_map(fn lists ->
        for {_path, step} <- Walk.steps(lists),
            Walk.field(step, "plugin") not in Node.pipeline_steps(),
            Enum.any?(StepAnalysis.pipelines_called(stringify(step)) || [], &(&1 in targets)),
            do: Walk.step_id(step) || "a step"
      end)
      |> Enum.uniq()
      |> Enum.map(
        &"Step #{&1} calls this pipeline from its script; the inputs it passes are not renamed."
      )
    else
      []
    end
  end

  # What the plan is not sure of about how the pipeline nests.
  defp reach_notes(entry, edited, changes, reach) do
    inner = for {:inner, old, _new} <- changes, do: old
    context = for {:context, old, _new} <- changes, do: old

    inner_notes(entry, edited, inner, reach) ++ context_notes(entry, edited, context, reach)
  end

  defp inner_notes(_entry, _edited, [], _reach), do: []

  defp inner_notes(entry, edited, olds, reach) do
    others =
      for %{pipeline: wrapper, parameters: parameters} <-
            Nesting.wrappers(entry.view, reach.views),
          name <- olds,
          name in Declarations.names(parameters),
          do:
            "Also runs inside #{wrapper.name}, which has an inner parameter #{name} too: " <>
              "renamed, this pipeline no longer fills it there."

    may_match(Map.get(reach.inner, entry.key), edited) ++ others
  end

  defp context_notes(_entry, _edited, [], _reach), do: []

  defp context_notes(entry, edited, olds, reach) do
    how =
      case Map.get(reach.context, entry.key) do
        {:inside, class} ->
          may_match(class, edited)

        {:called, callers} ->
          [
            "Reads the context because #{Enum.join(callers, ", ")} calls it; a pipeline " <>
              "that calls it from elsewhere gives the context around that one."
          ]
      end

    others =
      for %{pipeline: wrapper, context: declared} <- Nesting.wrappers(entry.view, reach.views),
          name <- olds,
          name in declared,
          do: "Also runs inside #{wrapper.name}, which declares context #{name} too."

    how ++ others
  end

  defp may_match(:may_match, edited),
    do: [
      "May run inside #{edited.name}: their matches overlap, but not every request this " <>
        "pipeline takes passes #{edited.name}."
    ]

  defp may_match(_class, _edited), do: []

  defp draft_name(%{document: %{"name" => name}}) when is_binary(name) and name != "", do: name
  defp draft_name(_draft), do: "A new pipeline"

  @doc """
  What `changes` of `edited` leave as they are whatever the person answers:
  the values stored under a renamed store's old name stay there, and so do
  its store settings (`StoreConfig`). One sentence each; `[]` without a
  store renamed.
  """
  @spec general_notes(map(), [change()]) :: [String.t()]
  def general_notes(edited, changes) do
    stores = for {:store, old, new} <- changes, do: {old, new}

    if stores == [] do
      []
    else
      configured = configured_stores(edited.tenant_id)

      Enum.flat_map(stores, fn {old, new} ->
        [
          "The values stored under #{old} stay there: store #{new} starts empty."
          | if(old in configured,
              do: ["The store settings of #{old} stay under that name: set #{new} on its own."],
              else: []
            )
        ]
      end)
    end
  end

  defp configured_stores(tenant_id) do
    case StoreConfig.list_for_tenant(tenant_id, authorize?: false, tenant: tenant_id) do
      {:ok, rows} ->
        Enum.map(rows, & &1.name)

      {:error, error} ->
        Logger.error(
          "Rename plan: store settings of tenant #{tenant_id} not read: #{inspect(error)}"
        )

        []
    end
  end

  # -- reading ------------------------------------------------------------------------

  defp others(%{id: id, tenant_id: tenant_id}) do
    Pipeline
    |> Ash.Query.filter(tenant_id == ^tenant_id and id != ^id)
    |> Ash.Query.select([:updated_at | @subject_fields] ++ Flow.keys())
    |> Ash.read(actor: SystemActor.new(), tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, pipelines} ->
        {:ok, pipelines}

      {:error, error} ->
        Logger.error("Rename plan: pipelines of tenant #{tenant_id} not read: #{inspect(error)}")
        {:error, error}
    end
  end

  # The tenant's drafts with unsaved edits, but the edited pipeline's own,
  # with their documents: `%{document_id => draft}`.
  defp open_drafts(tenant_id, own_id) do
    tenant_id
    |> Sessions.drafts(:pipeline)
    |> Map.delete(own_id)
    |> Enum.reduce(%{}, fn {document_id, info}, acc ->
      case Sessions.draft(Sessions.key(tenant_id, :pipeline, document_id)) do
        {:ok, %{document: %{} = document, rev: rev}} ->
          Map.put(acc, document_id, %{
            document_id: document_id,
            document: document,
            rev: rev,
            last_editor: info.last_editor,
            editing: info.editing
          })

        _none_or_logged ->
          acc
      end
    end)
  end

  # -- small helpers --------------------------------------------------------------------

  defp entries(list) when is_list(list), do: Enum.filter(list, &is_map/1)
  defp entries(_other), do: []

  defp name(entry), do: trimmed(field(entry, "name"))

  defp field(map, key), do: Walk.field(map, key)

  defp trimmed(text) when is_binary(text), do: String.trim(text)
  defp trimmed(_other), do: nil

  # `Callers.calls_step?/2` and `StepAnalysis` read string keys.
  defp stringify(step) do
    Map.new(step, fn {key, value} -> {to_string(key), value} end)
  end
end
