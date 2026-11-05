defmodule AlterneraProxy.Editing.RenamePlan do
  @moduledoc """
  What renaming a pipeline's input parameters changes in the tenant's other
  pipelines: the plan the save-time wizard puts to the person, one affected
  pipeline at a time (`AlterneraProxyWeb.PipelinesLive.RenameWizard`).

  `parameter_renames/2` says which input parameters a save renames: the
  stored list against the draft's, entry by entry by position, an entry
  whose kind (`input`) and type stayed and whose name changed from one it
  had (not an entry just added), the old name gone from the list and the
  new one not in it before. A parameter moved
  and renamed at once is not seen as a rename.

  `plan/3` reads the tenant's other pipelines and their open drafts and,
  for each that calls the edited pipeline (`Pipelines.Callers`), renames the
  input its Call and For each steps pass (`call_sites/3`, the `name` of an
  entry of `settings.inputs`, as a `Refs.Ref` of form `:call_input`). A
  Script that calls the pipeline (`pipeline.call`) passes a table the proxy
  cannot read: it is named in the item's notes and left as it is. A
  pipeline whose stored version passes nothing renamed but whose draft does
  is an item too, for the draft alone.

  Nothing is kept: the editor builds the plan when Save opens the wizard and
  again at the final save (`AlterneraProxy.Editing.RenameApply`).
  """

  require Ash.Query
  require Logger

  alias AlterneraProxy.Editing.Session
  alias AlterneraProxy.Editing.Sessions
  alias AlterneraProxy.Pipelines.Callers
  alias AlterneraProxy.Pipelines.CallInputs
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Refs
  alias AlterneraProxy.Pipelines.Refs.Ref
  alias AlterneraProxy.Pipelines.Refs.Rewrite
  alias AlterneraProxy.Pipelines.Refs.Walk
  alias AlterneraProxy.Pipelines.StepAnalysis
  alias AlterneraProxy.SystemActor

  @typedoc "An input parameter renamed: `{old, new}`."
  @type rename :: {String.t(), String.t()}

  @typedoc """
  One affected pipeline: `id` (nil for a pipeline not saved yet, known only
  by its draft), `name`, `stored` (its sections as stored, `lists`, and
  renamed, `renamed`, with the places `sites`; nil when the stored version
  passes nothing renamed), `draft` (its open draft with unsaved edits:
  `document_id`, `rev`, `editing` (who has it open), `last_editor`, the
  `document` renamed and the `sites`; nil without one, or when it passes
  nothing renamed), `notes` (what the plan leaves as it is, said in
  words) and `updated_at`, the stored version the plan was built on.
  """
  @type item :: %{
          id: String.t() | nil,
          name: String.t(),
          stored: map() | nil,
          draft: map() | nil,
          notes: [String.t()],
          updated_at: DateTime.t() | nil
        }

  @doc """
  The input parameters `later` renames of `before` (both a pipeline's
  `parameters`), as `{old, new}` in their order.
  """
  @spec parameter_renames(term(), term()) :: [rename()]
  def parameter_renames(before, later) do
    before = parameters(before)
    later = parameters(later)
    before_names = Enum.map(before, &name/1)
    later_names = Enum.map(later, &name/1)

    for {old, new} <- Enum.zip(before, later),
        kind(old) == "input" and kind(new) == "input",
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
        Walk.field(step, "plugin") in ["call", "for_each"],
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
  `lists` with every Call and For each step that calls `targets` passing
  the renamed inputs under their new names: `{lists, sites}`.
  """
  @spec rename_calls(map(), [String.t()], [rename()]) :: {map(), [Ref.t()]}
  def rename_calls(lists, targets, renames) do
    Enum.reduce(renames, {lists, []}, fn {old, new}, {lists, sites} ->
      found = call_sites(lists, targets, old)
      {lists, done, _left} = Rewrite.apply(lists, found, :input, old, new)
      {lists, sites ++ done}
    end)
  end

  @doc """
  The plan for renaming `renames` of `callee` (a stored pipeline, with
  `id`, `name` and `tenant_id`): `{:ok, [item]}`, callers first by name,
  or the read's error (logged). No renames, no items.
  """
  @spec plan(map(), [rename()], keyword()) :: {:ok, [item()]} | {:error, term()}
  def plan(callee, renames, opts \\ [])
  def plan(_callee, [], _opts), do: {:ok, []}
  def plan(%{id: nil}, _renames, _opts), do: {:ok, []}

  def plan(%{tenant_id: tenant_id} = callee, renames, _opts) do
    targets = Callers.targets(callee)

    with {:ok, pipelines} <- others(callee) do
      drafts = open_drafts(tenant_id, to_string(callee.id))
      stored_ids = MapSet.new(pipelines, &to_string(&1.id))

      stored_items =
        for pipeline <- pipelines,
            item = item(pipeline, Map.get(drafts, to_string(pipeline.id)), targets, renames),
            item != nil,
            do: item

      # A pipeline not saved yet, known only by its draft.
      new_items =
        for {document_id, draft} <- drafts,
            not MapSet.member?(stored_ids, document_id),
            String.starts_with?(document_id, "new:"),
            item = item(nil, draft, targets, renames),
            item != nil,
            do: item

      {:ok, Enum.sort_by(stored_items ++ new_items, &String.downcase(&1.name || ""))}
    end
  end

  @doc """
  The plan for saving the draft of `session` (an editing session's pid) as
  `actor`: `{:ok, callee, renames, items}`, the stored pipeline, the input
  parameters the draft renames and the affected pipelines; `:none` when the
  save renames no input another pipeline passes (or the draft is of a
  pipeline not saved yet, which nothing calls by id), or `{:error,
  message}` (logged).
  """
  @spec for_session(pid(), String.t(), term()) ::
          {:ok, map(), [rename()], [item()]} | :none | {:error, String.t()}
  def for_session(session, tenant_id, actor) do
    with {:ok, document_id, document} <- draft_of(session),
         {:ok, callee} <- stored(document_id, tenant_id, actor),
         renames when renames != [] <-
           parameter_renames(callee.parameters, document["parameters"]),
         {:ok, [_ | _] = items} <- plan(callee, renames) do
      {:ok, callee, renames, items}
    else
      {:error, message} when is_binary(message) -> {:error, message}
      {:error, _logged} -> {:error, "The pipelines that call this one could not be read."}
      _none -> :none
    end
  end

  defp draft_of(session) do
    case Session.snapshot(session) do
      %{document_id: "new:" <> _} -> :none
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

  # -- one pipeline -----------------------------------------------------------------

  defp item(pipeline, draft, targets, renames) do
    stored = pipeline && stored_part(pipeline, targets, renames)
    draft_part = draft && draft_part(draft, targets, renames)
    notes = notes(pipeline, draft, targets)

    if stored == nil and draft_part == nil and notes == [] do
      nil
    else
      %{
        id: pipeline && to_string(pipeline.id),
        name: (pipeline && pipeline.name) || draft_name(draft),
        stored: stored,
        draft: draft_part,
        notes: notes,
        updated_at: pipeline && pipeline.updated_at
      }
    end
  end

  defp stored_part(pipeline, targets, renames) do
    lists = Map.new(Flow.keys(), &{&1, Flow.get(pipeline, &1)})

    case rename_calls(lists, targets, renames) do
      {_lists, []} -> nil
      {renamed, sites} -> %{lists: lists, renamed: renamed, sites: sites}
    end
  end

  defp draft_part(draft, targets, renames) do
    document = draft.document || %{}
    lists = Map.new(Flow.names(), &{&1, List.wrap(document[&1])})

    case rename_calls(lists, targets, renames) do
      {_lists, []} ->
        nil

      {renamed, sites} ->
        %{
          document_id: draft.document_id,
          rev: draft.rev,
          last_editor: draft.last_editor,
          editing: draft.editing,
          lists: lists,
          document: Map.merge(document, renamed),
          sites: sites
        }
    end
  end

  # The steps that call the pipeline in a way the plan cannot follow: a
  # script's `pipeline.call` passes a table the proxy does not read.
  defp notes(pipeline, draft, targets) do
    sources =
      [pipeline && Map.new(Flow.keys(), &{&1, Flow.get(pipeline, &1)}), draft && draft.document]
      |> Enum.reject(&is_nil/1)

    sources
    |> Enum.flat_map(fn lists ->
      for {_path, step} <- Walk.steps(lists),
          Walk.field(step, "plugin") not in ["call", "for_each"],
          Enum.any?(StepAnalysis.pipelines_called(stringify(step)) || [], &(&1 in targets)),
          do: Walk.step_id(step) || "a step"
    end)
    |> Enum.uniq()
    |> Enum.map(
      &"Step #{&1} calls this pipeline from its script; the inputs it passes are not renamed."
    )
  end

  defp draft_name(%{document: %{"name" => name}}) when is_binary(name) and name != "", do: name
  defp draft_name(_draft), do: "A new pipeline"

  # -- reading ------------------------------------------------------------------------

  defp others(%{id: id, tenant_id: tenant_id}) do
    Pipeline
    |> Ash.Query.filter(tenant_id == ^tenant_id and id != ^id)
    |> Ash.Query.select([:id, :name, :updated_at | Flow.keys()])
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

  defp parameters(list) when is_list(list), do: Enum.filter(list, &is_map/1)
  defp parameters(_other), do: []

  defp kind(parameter), do: field(parameter, "kind") || "input"
  defp name(parameter), do: trimmed(field(parameter, "name"))

  defp field(map, key), do: Walk.field(map, key)

  defp trimmed(text) when is_binary(text), do: String.trim(text)
  defp trimmed(_other), do: nil

  # `Callers.calls_step?/2` and `StepAnalysis` read string keys.
  defp stringify(step) do
    Map.new(step, fn {key, value} -> {to_string(key), value} end)
  end
end
