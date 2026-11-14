defmodule AlterneraProxyWeb.PipelinesLive.ExchangePairs do
  @moduledoc """
  Keeps a step that opens the rest of the exchange in Before and its
  Close in After paired while a pipeline is edited
  (`Pipelines.FlowCheck.opener_plugins/0`, `Constructs.Close`); what each
  pair's cards say comes from the opener's plugin
  (`Plugin.Provisional.Analysis.exchange_opener/0`). Every layout
  edits through this module: the Parallel cards on the editor's tree
  (`pair_sections/2`), the flow's canvas on the draft's document
  (`pair_ops/2`); Text is left as typed, and the save's check says what
  is wrong there.

  The rules, all decided by `plan/2` from the openers and Closes before
  and after an edit (`t:facts/0`):

    * an opener added (or one whose id was blank gets one) gets its Close
      at the top level of After, at its mirror place: the Closes of
      openers that come later in Before stand above it, those of earlier
      ones below it; with no other Close, at the top of After;
    * deleting an opener deletes its Close, and deleting a Close deletes
      its opener: a pair goes as one;
    * renaming an opener renames what its Close closes (`of`), and the
      Close's own id when it was `<old id>-close`;
    * after every edit the Closes keep the After places they stand at and
      are dealt out over them in the reverse order of their openers, so
      moving an opener in Before reorders the Closes with it.

  `check/2` refuses what the editor does not do to a pair: a Close moved
  off After's top level or past another Close, an opener moved where
  `FlowCheck` refuses it (outside Before, into a For each or a cache).
  """

  alias AlterneraProxy.Editing.Document
  alias AlterneraProxy.Pipelines.FlowCheck
  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.StepAnalysis
  alias AlterneraProxy.Pipelines.StepKinds
  alias AlterneraProxyWeb.PipelinesLive.EditorTree

  @close "close"

  @typedoc """
  What pairing needs of a pipeline: its openers in Before, in walk order,
  as `{ref, id}` (`ref` names the node across an edit: the editor's node
  key, the document's id), After's top level as `{ref, of}` (`of` the id
  a Close closes, nil for any other node), the Closes standing anywhere
  else, and the openers standing where `FlowCheck` refuses them.
  """
  @type facts :: %{
          openers: [{term(), String.t()}],
          after: [{term(), String.t() | nil}],
          closes_elsewhere: [term()],
          misplaced: [term()]
        }

  @type plan :: %{
          remove: [term()],
          retarget: [{term(), String.t(), String.t()}],
          after: [term() | {:new, String.t()}]
        }

  @doc "The plugin ids of the steps that open the rest of the exchange (`FlowCheck`)."
  @spec opener_plugins() :: [String.t()]
  def opener_plugins, do: FlowCheck.opener_plugins()

  @doc "Whether a plugin id opens the rest of the exchange."
  @spec opener?(term()) :: boolean()
  def opener?(nil), do: false
  def opener?(plugin), do: StepAnalysis.opener?(to_string(plugin))

  @doc "Whether a plugin id is Close."
  @spec close?(term()) :: boolean()
  def close?(plugin), do: to_string(plugin) == @close

  @doc "The plugin id of a Close."
  @spec close_plugin() :: String.t()
  def close_plugin, do: @close

  @doc "What a Close of a step of `kind` (its plugin id) does at its place."
  @spec close_does(String.t() | nil) :: String.t()
  def close_does(kind) do
    case opener(kind) do
      %{close_does: does} -> does
      nil -> "closes what it opened"
    end
  end

  @doc """
  The name of an opener's plugin (`"Throttle"`, `"Response cache"`), or
  nil for none or a plugin not installed.
  """
  @spec opener_name(term()) :: String.t() | nil
  def opener_name(nil), do: nil

  def opener_name(plugin) do
    case StepKinds.fetch(to_string(plugin)) do
      {:ok, module} -> StepKinds.meta(module).name
      :error -> nil
    end
  end

  @doc "The openers' names as one phrase: `Throttle, Circuit breaker or Response cache`."
  @spec opener_names() :: String.t()
  def opener_names, do: FlowCheck.opener_names()

  @doc """
  What an opener does when it refuses, from its settings' `on_refusal`
  (`Plugins.Throttle`, `Plugins.CircuitBreaker`): `"skip_to_after"` when
  set so, else `"fail"`, the default (a value the save refuses reads as the default).
  """
  @spec on_refusal(term()) :: String.t()
  def on_refusal(%{} = settings) do
    case Map.get(settings, "on_refusal") || Map.get(settings, :on_refusal) do
      "skip_to_after" -> "skip_to_after"
      _fail -> "fail"
    end
  end

  def on_refusal(_settings), do: "fail"

  @doc """
  What the Close of a step of `kind` adds about the exchanges that skip
  to it: what always does, as its opener says (a Response cache's hits);
  else its refusals when that step skips to After (`on_refusal/1`). Nil
  when the step fails instead.
  """
  @spec close_lands(String.t() | nil, String.t()) :: String.t() | nil
  def close_lands(kind, on_refusal) do
    case {opener(kind), on_refusal} do
      {%{lands: lands}, _on_refusal} ->
        lands

      {_opener, "skip_to_after"} ->
        "Refused exchanges skip to here: the steps below it run on the #{refusal_status(kind)}."

      _fails ->
        nil
    end
  end

  @doc """
  What a step of `kind` that opens the rest of the exchange says about
  what it holds, as its plugin says: a Response cache's hits skip to After
  below its Close; the others hold until their Close.
  """
  @spec opener_holds(String.t() | nil) :: String.t()
  def opener_holds(kind) do
    case opener(kind) do
      %{holds: holds} -> holds
      nil -> "Holds until its Close in After."
    end
  end

  @doc """
  Whether a step's On failure select is offered: not on a step that opens
  the rest of the exchange while it fails on failure (`nil` or `"fail"`),
  where On refusal (a Response cache's On miss) stands in for it and "go
  on" would get past the limit.
  A step that already holds another value keeps the select, so the value
  the save refuses can be put back.
  """
  @spec on_error_offered?(term(), term()) :: boolean()
  def on_error_offered?(plugin, on_error),
    do: not (opener?(plugin) and on_error in [nil, "fail"])

  @doc """
  The status a refusal of a step of `kind` answers with, as its plugin
  says: 429 for a Throttle, 503 for a Circuit breaker; `"refusal"` for a
  plugin that says none.
  """
  @spec refusal_status(String.t() | nil) :: String.t()
  def refusal_status(kind) do
    case opener(kind) do
      %{refusal_status: status} when is_binary(status) -> status
      _none -> "refusal"
    end
  end

  defp opener(nil), do: nil
  defp opener(kind), do: StepAnalysis.exchange_opener(to_string(kind))

  @doc "The label the add pickers give an opener in Before."
  @spec opener_label(module()) :: String.t()
  def opener_label(plugin), do: "#{StepKinds.meta(plugin).name}: the rest of the exchange"

  @doc """
  Whether an opener may stand in the list `list`, named as the flow names
  its lists (`FlowGraph`, `Node.flatten/2` paths: `before/1/branch:0`):
  in Before, not inside a For each (`each`) or a cache (`cache`).
  """
  @spec opener_place?(String.t()) :: boolean()
  def opener_place?(list) do
    # A wrapper's or callee's scope (`w0:`, `c1:`) is not part of the list.
    local =
      case Regex.run(~r/\A[wc]\d+:(.*)\z/s, list) do
        [_all, local] -> local
        nil -> list
      end

    case String.split(local, "/") do
      ["before" | rest] -> not Enum.any?(rest, &(&1 in ["each", "async", "cache"]))
      _elsewhere -> false
    end
  end

  @doc "The id a new Close of `of` gets: `<of>-close`, else the first free `<of>-close-<n>`."
  @spec close_id(String.t(), Enumerable.t()) :: String.t()
  def close_id(of, taken) do
    taken = MapSet.new(taken)

    ["#{of}-close"]
    |> Stream.concat(Stream.map(Stream.iterate(2, &(&1 + 1)), &"#{of}-close-#{&1}"))
    |> Enum.find(&(not MapSet.member?(taken, &1)))
  end

  # ── the decision ─────────────────────────────────────────────────────

  @doc """
  `:ok` when the edit from `old` to `new` keeps what the editor keeps of
  a pair, else `{:error, message}` saying why it is refused.
  """
  @spec check(facts(), facts()) :: :ok | {:error, String.t()}
  def check(old, new) do
    old_closes = for {ref, of} <- old.after, of != nil, do: ref
    new_closes = for {ref, of} <- new.after, of != nil, do: ref

    cond do
      Enum.any?(new.closes_elsewhere, &(&1 not in old.closes_elsewhere)) ->
        {:error, "A Close stands at the top level of After."}

      Enum.any?(new.misplaced, &(&1 not in old.misplaced)) ->
        {:error,
         "A #{opener_names()} step for the rest of the exchange stands in Before, " <>
           "not inside a For each or a cache."}

      Enum.filter(old_closes, &(&1 in new_closes)) != Enum.filter(new_closes, &(&1 in old_closes)) ->
        {:error,
         "A Close does not move past another Close: move its step in Before, and the Closes follow."}

      true ->
        :ok
    end
  end

  @doc """
  What pairing does after an edit from `old` to `new`: the nodes to
  remove (by ref), the Closes to point at a renamed opener (`{ref, old
  id, new id}`), and After's top level as it then stands, a new Close as
  `{:new, of}`.
  """
  @spec plan(facts(), facts()) :: plan()
  def plan(old, new) do
    old_ids = Map.new(old.openers)
    new_refs = MapSet.new(new.openers, &elem(&1, 0))

    renames = renamed_ids(new.openers, old_ids)

    new_after_refs = MapSet.new(new.after, &elem(&1, 0))

    # The Closes the edit deleted: their openers go with them.
    deleted_of =
      for {ref, of} <- old.after,
          of != nil,
          not MapSet.member?(new_after_refs, ref),
          ref not in new.closes_elsewhere,
          do: of

    remove_openers =
      for {ref, _id} <- new.openers,
          {:ok, was} <- [Map.fetch(old_ids, ref)],
          was != "" and was in deleted_of,
          do: ref

    remaining = Enum.reject(new.openers, fn {ref, _id} -> ref in remove_openers end)
    remaining_ids = Enum.map(remaining, &elem(&1, 1))

    # The openers the edit deleted: their Closes go with them.
    deleted_ids =
      for {ref, id} <- old.openers,
          not MapSet.member?(new_refs, ref),
          id != "",
          id not in remaining_ids,
          do: id

    remove_closes = for {ref, of} <- new.after, of != nil, of in deleted_ids, do: ref

    retarget =
      for {ref, of} <- new.after,
          of != nil,
          ref not in remove_closes,
          {:ok, id} <- [Map.fetch(renames, of)],
          do: {ref, of, id}

    targets = Map.new(retarget, fn {ref, _was, id} -> {ref, id} end)

    after_list =
      for {ref, of} <- new.after,
          ref not in remove_closes,
          do: {ref, if(of, do: Map.get(targets, ref, of))}

    # An opener new to the tree, or one whose id was blank, gets a Close
    # when none closes it.
    missing = unclosed_new_openers(remaining, old_ids, after_list)

    positions = remaining_ids |> Enum.with_index() |> Map.new()
    after_list = Enum.reduce(missing, after_list, &insert_close(&2, &1, positions))

    %{
      remove: remove_openers ++ remove_closes,
      retarget: retarget,
      after: after_list |> mirror_order(remaining_ids) |> Enum.map(&elem(&1, 0))
    }
  end

  # The openers whose id changed in the edit, old id => new id.
  defp renamed_ids(new_openers, old_ids) do
    for {ref, id} <- new_openers,
        {:ok, was} <- [Map.fetch(old_ids, ref)],
        was != id,
        into: %{},
        do: {was, id}
  end

  # The ids of the openers new to the tree (or whose id was blank) that no
  # Close in `after_list` closes.
  defp unclosed_new_openers(remaining, old_ids, after_list) do
    for {ref, id} <- remaining,
        id != "",
        Map.get(old_ids, ref, "") == "",
        not Enum.any?(after_list, &(elem(&1, 1) == id)),
        do: id
  end

  @doc "Whether `plan/2` changes nothing."
  @spec noop?(plan(), facts()) :: boolean()
  def noop?(plan, new),
    do:
      plan.remove == [] and plan.retarget == [] and
        plan.after == Enum.map(new.after, &elem(&1, 0))

  # A new Close at its mirror place: below the Closes of the openers after
  # its own, above those of the openers before it.
  defp insert_close(after_list, of, positions) do
    at = Map.fetch!(positions, of)

    placed =
      for {{_ref, close_of}, index} <- Enum.with_index(after_list),
          close_of != nil,
          {:ok, pos} <- [Map.fetch(positions, close_of)],
          do: {pos, index}

    index =
      case for({pos, index} <- placed, pos > at, do: index) do
        [_ | _] = later ->
          Enum.max(later) + 1

        [] ->
          case for({pos, index} <- placed, pos < at, do: index) do
            [_ | _] = earlier -> Enum.min(earlier)
            [] -> 0
          end
      end

    List.insert_at(after_list, index, {{:new, of}, of})
  end

  # The Closes of known openers dealt out over the places they stand at,
  # in the reverse order of their openers. Two Closes of one opener are
  # left as they stand: the save's check names them.
  defp mirror_order(after_list, opener_ids) do
    slots =
      for {{_ref, of}, index} <- Enum.with_index(after_list), of in opener_ids, do: {index, of}

    ofs = Enum.map(slots, &elem(&1, 1))

    if length(Enum.uniq(ofs)) == length(ofs) do
      by_of = Map.new(slots, fn {index, of} -> {of, Enum.at(after_list, index)} end)
      wanted = opener_ids |> Enum.reverse() |> Enum.filter(&Map.has_key?(by_of, &1))

      slots
      |> Enum.map(&elem(&1, 0))
      |> Enum.zip(wanted)
      |> Enum.reduce(after_list, fn {index, of}, acc ->
        List.replace_at(acc, index, Map.fetch!(by_of, of))
      end)
    else
      after_list
    end
  end

  # ── the editor's tree (Parallel) ──────────────────────────────────────

  @doc "The facts of the editor's sections (`EditorTree`), by node key."
  @spec sections_facts(EditorTree.sections()) :: facts()
  def sections_facts(sections) do
    walked =
      for name <- EditorTree.section_names(),
          {node, list, _index} <- EditorTree.walk(%{name => Map.get(sections, name, [])}),
          node.kind == :step,
          do: {node, name, list}

    allowed = MapSet.new(EditorTree.opener_lists(sections))

    %{
      openers:
        for(
          {node, "before", _list} <- walked,
          opener?(node.plugin),
          do: {node.key, typed_id(node)}
        ),
      after:
        for(
          node <- Map.get(sections, "after", []),
          do:
            {node.key,
             if(node.kind == :step and close?(node.plugin), do: close_of(node.settings))}
        ),
      closes_elsewhere:
        for(
          {node, section, list} <- walked,
          close?(node.plugin),
          not (section == "after" and list == "after"),
          do: node.key
        ),
      misplaced:
        for(
          {node, _section, list} <- walked,
          opener?(node.plugin),
          not MapSet.member?(allowed, list),
          do: node.key
        )
    }
  end

  @doc """
  The sections after an edit from `old` with every pair kept
  (`plan/2`), or `{:error, message}` for an edit `check/2` refuses.
  """
  @spec pair_sections(EditorTree.sections(), EditorTree.sections()) ::
          {:ok, EditorTree.sections()} | {:error, String.t()}
  def pair_sections(old, new) do
    old_facts = sections_facts(old)
    new_facts = sections_facts(new)

    with :ok <- check(old_facts, new_facts) do
      plan = plan(old_facts, new_facts)

      if noop?(plan, new_facts),
        do: {:ok, new},
        else: {:ok, apply_to_sections(new, plan)}
    end
  end

  defp apply_to_sections(sections, plan) do
    sections = Enum.reduce(plan.remove, sections, &EditorTree.remove(&2, &1))

    taken =
      for {node, _list, _index} <- EditorTree.walk(sections),
          id = Map.get(node, :step_id),
          is_binary(id) and id != "",
          do: id

    sections =
      Enum.reduce(plan.retarget, sections, fn {key, was, id}, acc ->
        EditorTree.update_node(acc, key, fn node ->
          node
          |> Map.put(:settings, Map.put(node.settings || %{}, "of", id))
          |> Map.put(:step_id, renamed_close_id(node.step_id, was, id, taken))
        end)
      end)

    nodes = Map.new(Map.get(sections, "after", []), &{&1.key, &1})

    {after_nodes, _taken} =
      Enum.map_reduce(plan.after, taken, fn
        {:new, of}, taken ->
          id = close_id(of, taken)
          {EditorTree.new_step(@close, %{"of" => of}, id), [id | taken]}

        key, taken ->
          {Map.fetch!(nodes, key), taken}
      end)

    Map.put(sections, "after", after_nodes)
  end

  @doc """
  Per node key, the pair a node belongs to, for its card: `%{role:
  :opener | :close, id: the opener's id, kind: the opener's plugin (nil
  for a Close whose opener is gone), on_refusal: the opener's
  (`on_refusal/1`), partner: the other node's key or nil,
  up?: / down?: whether a Close may move one place up or down}` (never
  past another Close).
  """
  @spec sections_pairs(EditorTree.sections()) :: %{String.t() => map()}
  def sections_pairs(sections) do
    openers =
      for {node, _list, _index} <- EditorTree.walk(%{"before" => Map.get(sections, "before", [])}),
          node.kind == :step and opener?(node.plugin),
          do: node

    after_nodes = Map.get(sections, "after", [])

    closes =
      for {node, index} <- Enum.with_index(after_nodes),
          node.kind == :step and close?(node.plugin),
          do: {node, index}

    Map.merge(opener_entries(openers, closes), close_entries(closes, openers, after_nodes))
  end

  defp opener_entries(openers, closes) do
    for node <- openers, id = typed_id(node), into: %{} do
      partner =
        Enum.find_value(closes, fn {close, _index} ->
          close_of(close.settings) == id && id != "" && close.key
        end)

      {node.key,
       %{
         role: :opener,
         id: id,
         kind: node.plugin,
         on_refusal: on_refusal(node.settings),
         partner: partner,
         up?: true,
         down?: true
       }}
    end
  end

  defp close_entries(closes, openers, after_nodes) do
    for {node, index} <- closes, into: %{} do
      of = close_of(node.settings)
      opener = Enum.find(openers, &(of != "" and typed_id(&1) == of))

      {node.key,
       %{
         role: :close,
         id: of,
         kind: opener && opener.plugin,
         on_refusal: on_refusal(opener && opener.settings),
         partner: opener && opener.key,
         up?: index > 0 and not close_at?(after_nodes, index - 1),
         down?: index < length(after_nodes) - 1 and not close_at?(after_nodes, index + 1)
       }}
    end
  end

  defp close_at?(after_nodes, index) do
    case Enum.at(after_nodes, index) do
      %{kind: :step, plugin: plugin} -> close?(plugin)
      _other -> false
    end
  end

  # ── the draft's document (flow canvas) ────────────────────────────────

  @doc """
  The facts of a draft document (`Editing.Document`), by node id; `renames`
  (old id => new id) names the old document's nodes as the new one does.
  """
  @spec document_facts(map(), %{String.t() => String.t()}) :: facts()
  def document_facts(doc, renames \\ %{}) do
    ref = &Map.get(renames, &1, &1)

    walked =
      for name <- ~w(before implementation after on_error),
          {node, path} <- Node.flatten(List.wrap(doc[name]), name),
          is_map(node),
          Node.type(node) == :step,
          do: {node, path}

    %{
      openers:
        for(
          {node, "before/" <> _rest} <- walked,
          opener?(Node.step_kind(node)),
          do: {ref.(node["id"]), node["id"] || ""}
        ),
      after:
        for(
          node <- List.wrap(doc["after"]),
          is_map(node),
          do:
            {ref.(node["id"]),
             if(Node.type(node) == :step and close?(Node.step_kind(node)),
               do: close_of(node["settings"])
             )}
        ),
      closes_elsewhere:
        for(
          {node, path} <- walked,
          close?(Node.step_kind(node)),
          not top_after?(path),
          do: ref.(node["id"])
        ),
      misplaced:
        for(
          {node, path} <- walked,
          opener?(Node.step_kind(node)),
          not opener_place?(parent_list(path)),
          do: ref.(node["id"])
        )
    }
  end

  @doc """
  The operations to send with `ops` so that applied to `doc` they keep
  every pair (`plan/2`): `{:ok, ops}`, the given ones as the document
  applies them (minted ids filled in) followed by pairing's own, or
  `{:error, message}` for an edit `check/2` refuses. Operations the
  document refuses are passed on as they are, for the session to refuse.
  """
  @spec pair_ops(map(), [map()]) :: {:ok, [map()]} | {:error, String.t()}
  def pair_ops(doc, ops) do
    case simulate(doc, ops) do
      {:ok, new_doc, applied} ->
        renames =
          for %{"type" => "set_node", "field" => "step_id", "id" => was, "value" => id} <- applied,
              is_binary(id),
              into: %{},
              do: {was, id}

        old_facts = document_facts(doc, renames)
        new_facts = document_facts(new_doc)

        with :ok <- check(old_facts, new_facts) do
          plan = plan(old_facts, new_facts)

          if noop?(plan, new_facts),
            do: {:ok, ops},
            else: {:ok, applied ++ document_ops(new_doc, plan)}
        end

      :refused ->
        {:ok, ops}
    end
  end

  defp simulate(doc, ops) do
    Enum.reduce_while(ops, {:ok, doc, []}, fn op, {:ok, doc, applied} ->
      case Document.apply(doc, op) do
        {:ok, doc, op} -> {:cont, {:ok, doc, applied ++ [op]}}
        {:error, _reason} -> {:halt, :refused}
      end
    end)
  end

  defp document_ops(doc, plan) do
    removes = Enum.map(plan.remove, &%{"type" => "remove_node", "id" => &1})
    taken = Node.ids(Enum.flat_map(~w(before implementation after on_error), &List.wrap(doc[&1])))
    taken = Enum.reject(taken, &(&1 in plan.remove))

    {retargets, ids} =
      Enum.flat_map_reduce(plan.retarget, %{}, fn {id, was, of}, ids ->
        renamed = renamed_close_id(id, was, of, taken)

        ops =
          [%{"type" => "set_settings", "id" => id, "settings" => %{"of" => of}}] ++
            if renamed != id,
              do: [%{"type" => "set_node", "id" => id, "field" => "step_id", "value" => renamed}],
              else: []

        {ops, Map.put(ids, id, renamed)}
      end)

    wanted =
      Enum.map(plan.after, fn ref -> if is_binary(ref), do: Map.get(ids, ref, ref), else: ref end)

    current =
      doc["after"]
      |> List.wrap()
      |> Enum.map(&Map.get(ids, &1["id"], &1["id"]))
      |> Enum.reject(&(&1 in plan.remove))

    removes ++ retargets ++ order_ops(current, wanted, taken ++ Map.values(ids))
  end

  # The inserts and moves that turn After's top level `current` into
  # `wanted`, one place at a time from the top.
  defp order_ops(current, wanted, taken) do
    {ops, _current, _taken} =
      wanted
      |> Enum.with_index()
      |> Enum.reduce({[], current, taken}, fn
        {{:new, of}, index}, {ops, current, taken} ->
          id = close_id(of, taken)

          op = %{
            "type" => "insert_node",
            "list" => "after",
            "index" => index,
            "node" => %{"id" => id, "plugin" => @close, "settings" => %{"of" => of}}
          }

          {ops ++ [op], List.insert_at(current, index, id), [id | taken]}

        {id, index}, {ops, current, taken} ->
          if Enum.at(current, index) == id do
            {ops, current, taken}
          else
            op = %{"type" => "move_node", "id" => id, "list" => "after", "index" => index}
            {ops ++ [op], current |> List.delete(id) |> List.insert_at(index, id), taken}
          end
      end)

    ops
  end

  # ── shared ────────────────────────────────────────────────────────────

  defp typed_id(node), do: node |> Map.get(:step_id) |> to_string() |> String.trim()

  defp close_of(%{} = settings) do
    case Map.get(settings, "of") || Map.get(settings, :of) do
      of when is_binary(of) -> of
      _none -> ""
    end
  end

  defp close_of(_settings), do: ""

  # A Close named after its opener follows the opener's new id.
  defp renamed_close_id(close_id, was, id, taken) do
    if close_id == "#{was}-close" and id != "" and "#{id}-close" not in taken,
      do: "#{id}-close",
      else: close_id
  end

  defp top_after?(path), do: match?(["after", _index], String.split(path, "/"))

  defp parent_list(path) do
    path |> String.split("/") |> Enum.drop(-1) |> Enum.join("/")
  end
end
