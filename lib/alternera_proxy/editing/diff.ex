defmodule AlterneraProxy.Editing.Diff do
  @moduledoc """
  The operations (`Editing.Document`) that turn one document into another.

  `diff/2` takes the document a session holds and the document a client
  wants, both with the same ids for what they share: a node's `"id"`, a
  branch's, catch's or condition's `"_eid"`. Whatever the wanted document
  has that the current one does not (an id or `"_eid"` it has never seen)
  is new and is inserted or added with that id, so the client knows every
  id before any operation is sent. A node the client renamed carries its
  current id in `"id"` and the new one in `"_rename"`.

  Each operation is applied to a working copy as it is produced, so
  positions are computed against the document as it will be, and an
  operation the reducer refuses (a taken or malformed id, a plugin not
  allowed where it was put) is reported instead of sent. The result's
  `doc` is the working copy: what the session holds once it has applied
  `ops`.

  A new container that holds nodes the document already has (a node
  wrapped in a container) is inserted without them and they are moved in;
  a container removed around nodes the wanted document keeps has them
  moved out first, to where it stood. Neither is inserted twice nor lost.

  A step the wanted document adds takes the pipeline's step defaults
  (`Plugins.Configuration.StepDefaults.stamp_new/2`) before the diff, as
  `Document` gives them to a node it inserts, so the diff does not undo
  them with a `set_node` back to the client's value.

  The editor sends one user action at a time, so a diff is usually one
  operation; nothing here depends on that.
  """

  alias AlterneraProxy.Editing.Document
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.Step
  alias AlterneraProxy.Plugins.Configuration.StepDefaults

  @type result :: %{
          ops: [Document.op()],
          refused: [{Document.op(), Document.reason()}],
          doc: Document.t()
        }

  @step_fields %{
    "description" => nil,
    "enabled" => true,
    "on_error" => "fail",
    "timeout_ms" => nil
  }

  @doc "The operations from `current` to `wanted`, the refused ones apart."
  @spec diff(Document.t(), map()) :: result()
  def diff(current, wanted) do
    wanted = StepDefaults.stamp_new(wanted, current)

    %{ops: [], refused: [], doc: current}
    |> meta(wanted)
    |> labels(wanted)
    |> parameters(wanted)
    |> context(wanted)
    |> linked_exchange(wanted)
    |> conditions("match", current["conditions"] || [], wanted["conditions"] || [])
    |> removals(wanted)
    |> parts(wanted)
    |> loops(wanted)
    |> lists(wanted)
    |> unloops(wanted)
    |> fields(wanted)
    |> renames(wanted)
    |> then(&%{&1 | ops: Enum.reverse(&1.ops), refused: Enum.reverse(&1.refused)})
  end

  # ── steps of the diff ───────────────────────────────────────────────────

  defp meta(acc, wanted) do
    Enum.reduce(Document.meta_fields(), acc, fn field, acc ->
      if Map.has_key?(wanted, field) and wanted[field] != acc.doc[field],
        do: step(acc, %{"type" => "set_meta", "field" => field, "value" => wanted[field]}),
        else: acc
    end)
  end

  defp labels(acc, %{"labels" => wanted}) when is_map(wanted) do
    current = acc.doc["labels"] || %{}

    acc =
      Enum.reduce(Map.keys(current) -- Map.keys(wanted), acc, fn key, acc ->
        step(acc, %{"type" => "remove_label", "key" => key})
      end)

    Enum.reduce(wanted, acc, fn {key, value}, acc ->
      if Map.get(current, key) == value and Map.has_key?(current, key),
        do: acc,
        else: step(acc, %{"type" => "set_label", "key" => key, "value" => value})
    end)
  end

  defp labels(acc, _wanted), do: acc

  # The declaration travels whole (`set_parameters`).
  defp parameters(acc, %{"parameters" => wanted}) when is_list(wanted) do
    if wanted == (acc.doc["parameters"] || []),
      do: acc,
      else: step(acc, %{"type" => "set_parameters", "parameters" => wanted})
  end

  defp parameters(acc, _wanted), do: acc

  # The context declaration travels whole (`set_context`).
  defp context(acc, %{"context" => wanted}) when is_list(wanted) do
    if wanted == (acc.doc["context"] || []),
      do: acc,
      else: step(acc, %{"type" => "set_context", "context" => wanted})
  end

  defp context(acc, _wanted), do: acc

  defp linked_exchange(acc, wanted) do
    if Map.has_key?(wanted, "source_exchange_id") and
         wanted["source_exchange_id"] != acc.doc["source_exchange_id"],
       do:
         step(acc, %{
           "type" => "set_linked_exchange",
           "exchange_id" => wanted["source_exchange_id"]
         }),
       else: acc
  end

  # The conditions of one owner ("match", or a branch's or catch's eid),
  # matched by `_eid`.
  defp conditions(acc, owner, current, wanted) do
    current_by = Map.new(current, &{&1["_eid"], &1})
    wanted_eids = MapSet.new(wanted, & &1["_eid"])

    acc =
      Enum.reduce(current, acc, fn condition, acc ->
        if MapSet.member?(wanted_eids, condition["_eid"]),
          do: acc,
          else: step(acc, %{"type" => "remove_condition", "id" => condition["_eid"]})
      end)

    Enum.reduce(wanted, acc, fn condition, acc ->
      case Map.fetch(current_by, condition["_eid"]) do
        :error ->
          step(acc, %{"type" => "add_condition", "owner" => owner, "condition" => condition})

        {:ok, ^condition} ->
          acc

        {:ok, _changed} ->
          step(acc, %{
            "type" => "replace_condition",
            "id" => condition["_eid"],
            "condition" => condition
          })
      end
    end)
  end

  defp removals(acc, wanted) do
    keep = MapSet.new(all_ids(wanted))

    Enum.reduce(Document.ids(acc.doc), acc, fn id, acc ->
      cond do
        MapSet.member?(keep, id) -> acc
        # Inside a node removed before it.
        Document.find(acc.doc, id) == nil -> acc
        true -> acc |> lift_kept(id, keep) |> step(%{"type" => "remove_node", "id" => id})
      end
    end)
  end

  # A container going away may hold nodes the wanted document keeps (the
  # editor took a node out of its container and dropped the container, as
  # "Remove the cache" does): those move out first, to where the container
  # stands, so the removal does not take them with it; `lists/2` then puts
  # them where they belong.
  defp lift_kept(acc, id, keep) do
    case {Document.find(acc.doc, id), position(acc.doc, id)} do
      {%{} = node, {path, index}} ->
        node
        |> kept_inside(keep)
        |> Enum.with_index(index)
        |> Enum.reduce(acc, fn {kept_id, at}, acc ->
          step(acc, %{"type" => "move_node", "id" => kept_id, "list" => path, "index" => at})
        end)

      _gone ->
        acc
    end
  end

  # The outermost nodes inside `node` that `keep` names, in walk order.
  defp kept_inside(node, keep) do
    Enum.flat_map(Node.children(node), fn {_segment, nodes} ->
      Enum.flat_map(nodes, fn child ->
        if MapSet.member?(keep, Node.id(child)),
          do: [Node.id(child)],
          else: kept_inside(child, keep)
      end)
    end)
  end

  # Branches, otherwise and catches of the containers both documents have.
  defp parts(acc, wanted) do
    wanted
    |> containers()
    |> Enum.reduce(acc, fn node, acc ->
      case Document.find(acc.doc, node["id"]) do
        nil -> acc
        current -> container_parts(acc, current, node)
      end
    end)
  end

  # A For each that holds steps now: its list is there before `lists/2`
  # fills it. The settings carry the editor's `"inline"` mark, which
  # `Document` reads to give the loop its list (and never keeps).
  defp loops(acc, wanted) do
    wanted
    |> all_nodes()
    |> Enum.filter(&Node.inline_scope?/1)
    |> Enum.reduce(acc, fn node, acc ->
      case Document.find(acc.doc, node["id"]) do
        %{"steps" => steps} when is_list(steps) ->
          acc

        %{} ->
          step(acc, %{
            "type" => "set_settings",
            "id" => node["id"],
            "settings" => Map.put(node["settings"] || %{}, "inline", true)
          })

        nil ->
          acc
      end
    end)
  end

  # A For each that holds no steps any more, and the list it held gone
  # with them: what they were moved to, or removed, is done by now.
  defp unloops(acc, wanted) do
    wanted
    |> all_nodes()
    |> Enum.reject(&Node.inline_scope?/1)
    |> Enum.reduce(acc, fn node, acc ->
      current = Document.find(acc.doc, node["id"])

      if current && Node.inline_scope?(current),
        do: step(acc, %{"type" => "drop_steps", "id" => node["id"]}),
        else: acc
    end)
  end

  defp container_parts(acc, current, wanted) do
    id = wanted["id"]

    case Node.type(wanted) do
      :choice ->
        acc
        |> part_list(id, current["branches"], wanted["branches"], "branch")
        |> otherwise(id, current, wanted)

      :try ->
        part_list(acc, id, current["catches"], wanted["catches"], "catch")

      _step_or_cache ->
        acc
    end
  end

  defp part_list(acc, id, current, wanted, kind) do
    current_eids = Enum.map(List.wrap(current), & &1["_eid"])
    wanted_eids = Enum.map(List.wrap(wanted), & &1["_eid"])

    acc =
      Enum.reduce(current_eids -- wanted_eids, acc, fn eid, acc ->
        step(acc, %{"type" => "remove_#{kind}", "id" => id, kind => eid})
      end)

    Enum.reduce(wanted_eids -- current_eids, acc, fn eid, acc ->
      step(acc, %{"type" => "add_#{kind}", "id" => id, kind => eid})
    end)
  end

  defp otherwise(acc, id, current, wanted) do
    case {is_list(current["otherwise"]), is_list(wanted["otherwise"])} do
      {false, true} -> step(acc, %{"type" => "add_otherwise", "id" => id})
      {true, false} -> step(acc, %{"type" => "remove_otherwise", "id" => id})
      _same -> acc
    end
  end

  # Every list of the wanted document, in walk order: a node it has that
  # the working copy does not is inserted where it stands; one at another
  # place is moved there.
  defp lists(acc, wanted) do
    Enum.reduce(Document.lists(wanted), acc, fn path, acc ->
      if Document.list(acc.doc, path) == nil do
        # The list of a container inserted whole above.
        acc
      else
        nodes = Document.list(wanted, path)
        ids = Enum.map(nodes, & &1["id"])

        nodes
        |> Enum.with_index()
        |> Enum.reduce(acc, fn {node, index}, acc -> place(acc, path, ids, index, node) end)
      end
    end)
  end

  # Positions count only the nodes that belong in the list: one that is
  # still there but is going elsewhere is moved out when its own list
  # comes, so it costs no move here.
  defp place(acc, path, ids, index, node) do
    id = node["id"]
    list = Document.list(acc.doc, path)
    belonging = list |> Enum.map(&Node.id/1) |> Enum.filter(&(&1 in ids))

    cond do
      position(acc.doc, id) == nil ->
        step(acc, %{
          "type" => "insert_node",
          "list" => path,
          "index" => target(list, ids, index),
          "node" => node |> without_known(acc.doc) |> clean()
        })

      Enum.at(belonging, index) == id and Enum.any?(list, &(Node.id(&1) == id)) ->
        acc

      true ->
        step(acc, %{
          "type" => "move_node",
          "id" => id,
          "list" => path,
          "index" => target(list, ids, index)
        })
    end
  end

  # The index in the list as it is now that puts a node right after the
  # `index - 1`th node that belongs there.
  defp target(_list, _ids, 0), do: 0

  defp target(list, ids, index) do
    previous = Enum.at(ids, index - 1)

    case Enum.find_index(list, &(Node.id(&1) == previous)) do
      nil -> index
      at -> at + 1
    end
  end

  defp fields(acc, wanted) do
    wanted
    |> all_nodes()
    |> Enum.reduce(acc, fn node, acc ->
      case Document.find(acc.doc, node["id"]) do
        nil -> acc
        current -> node_fields(acc, current, node)
      end
    end)
  end

  defp node_fields(acc, current, wanted) do
    id = wanted["id"]

    fields =
      if Node.type(wanted) == :step,
        do: @step_fields,
        else: Map.take(@step_fields, ~w(description enabled))

    acc =
      Enum.reduce(fields, acc, fn {field, default}, acc ->
        if field_value(current, field, default) == field_value(wanted, field, default),
          do: acc,
          else:
            step(acc, %{
              "type" => "set_node",
              "id" => id,
              "field" => field,
              "value" => field_value(wanted, field, default)
            })
      end)

    kind_fields(acc, Node.type(wanted), id, current, wanted)
  end

  # A step's error policy as it acts (`Step.policy/1`): `"fail"` stored or
  # not stored are the same.
  defp field_value(node, "on_error", _default), do: Step.policy(node)
  defp field_value(node, field, default), do: Map.get(node, field, default)

  # What a node of each kind holds besides the common fields.
  defp kind_fields(acc, :step, id, current, wanted) do
    if current["settings"] == wanted["settings"],
      do: acc,
      else:
        step(acc, %{
          "type" => "set_settings",
          "id" => id,
          "settings" => wanted["settings"] || %{}
        })
  end

  defp kind_fields(acc, :choice, id, _current, wanted) do
    Enum.reduce(List.wrap(wanted["branches"]), acc, fn branch, acc ->
      current_branch = find_part(acc.doc, id, "branches", branch["_eid"])
      branch_fields(acc, id, current_branch, branch)
    end)
  end

  defp kind_fields(acc, :try, id, _current, wanted) do
    Enum.reduce(List.wrap(wanted["catches"]), acc, fn handler, acc ->
      current_catch = find_part(acc.doc, id, "catches", handler["_eid"])
      catch_fields(acc, id, current_catch, handler)
    end)
  end

  defp kind_fields(acc, :cache, id, current, wanted),
    do: container_fields(acc, "set_cache", Document.cache_fields(), id, current, wanted)

  defp kind_fields(acc, kind, id, current, wanted) when kind in [:throttle, :circuit_breaker],
    do: container_fields(acc, "set_guard", Document.guard_fields(kind), id, current, wanted)

  # A container's own settings, one operation per field that differs.
  defp container_fields(acc, type, fields, id, current, wanted) do
    Enum.reduce(fields, acc, fn field, acc ->
      {now, then} = {Node.settings(current)[field], Node.settings(wanted)[field]}

      if now == then,
        do: acc,
        else: step(acc, %{"type" => type, "id" => id, "field" => field, "value" => then})
    end)
  end

  defp branch_fields(acc, _id, nil, _branch), do: acc

  defp branch_fields(acc, id, current, wanted) do
    eid = wanted["_eid"]

    acc =
      Enum.reduce([{"step_id", "id"}, {"description", "description"}], acc, fn {field, key},
                                                                               acc ->
        if current[key] == wanted[key],
          do: acc,
          else:
            step(acc, %{
              "type" => "set_branch",
              "id" => id,
              "branch" => eid,
              "field" => field,
              "value" => wanted[key]
            })
      end)

    conditions(acc, eid, List.wrap(current["when"]), List.wrap(wanted["when"]))
  end

  defp catch_fields(acc, _id, nil, _handler), do: acc

  defp catch_fields(acc, id, current, wanted) do
    eid = wanted["_eid"]
    wanted_errors = List.wrap(wanted["errors"])
    wanted_then = wanted["then"] || "continue"

    acc =
      if List.wrap(current["errors"]) == wanted_errors,
        do: acc,
        else:
          step(acc, %{
            "type" => "set_catch",
            "id" => id,
            "catch" => eid,
            "field" => "errors",
            "value" => wanted_errors
          })

    acc =
      if (current["then"] || "continue") == wanted_then,
        do: acc,
        else:
          step(acc, %{
            "type" => "set_catch",
            "id" => id,
            "catch" => eid,
            "field" => "then",
            "value" => wanted_then
          })

    conditions(acc, eid, List.wrap(current["when"]), List.wrap(wanted["when"]))
  end

  defp renames(acc, wanted) do
    wanted
    |> all_nodes()
    |> Enum.reduce(acc, fn node, acc ->
      id = node["id"]

      case node["_rename"] do
        new when is_binary(new) and new != "" and new != id ->
          step(acc, %{"type" => "set_node", "id" => id, "field" => "step_id", "value" => new})

        _ ->
          acc
      end
    end)
  end

  # ── helpers ─────────────────────────────────────────────────────────────

  defp step(acc, op) do
    case Document.apply(acc.doc, op) do
      {:ok, doc, applied} -> %{acc | doc: doc, ops: [applied | acc.ops]}
      {:error, reason} -> %{acc | refused: [{op, reason} | acc.refused]}
    end
  end

  defp position(doc, id) do
    Enum.find_value(Document.lists(doc), fn path ->
      case Enum.find_index(Document.list(doc, path), &(Node.id(&1) == id)) do
        nil -> nil
        index -> {path, index}
      end
    end)
  end

  defp find_part(doc, id, key, eid) do
    case Document.find(doc, id) do
      nil -> nil
      node -> Enum.find(List.wrap(node[key]), &(&1["_eid"] == eid))
    end
  end

  defp all_nodes(doc) do
    Enum.flat_map(Flow.names(), fn name ->
      doc |> Map.get(name, []) |> List.wrap() |> Node.flatten(name) |> Enum.map(&elem(&1, 0))
    end)
  end

  defp all_ids(doc), do: doc |> all_nodes() |> Enum.map(&Node.id/1) |> Enum.reject(&is_nil/1)

  defp containers(doc), do: Enum.filter(all_nodes(doc), &Node.container?/1)

  # A new container may hold nodes the document already has (the editor
  # wrapped a node in a new container, as "Cache its response" does): it is
  # inserted without them, and each is moved into it when its list comes
  # in `lists/2`, which walks a container's lists after the list holding
  # it. Inserting them again would refuse their ids as taken.
  defp without_known(node, doc) do
    known = MapSet.new(all_ids(doc))
    [node] = Node.map_tree([node], "", fn node, _path -> drop_known(node, known) end)
    node
  end

  defp drop_known(node, known) do
    if Node.container?(node) or Node.inline_scope?(node) do
      unknown = fn
        list when is_list(list) -> Enum.reject(list, &MapSet.member?(known, Node.id(&1)))
        other -> other
      end

      in_parts = fn
        parts when is_list(parts) -> Enum.map(parts, &update_key(&1, "steps", unknown))
        other -> other
      end

      node
      |> update_key("steps", unknown)
      |> update_key("otherwise", unknown)
      |> update_key("branches", in_parts)
      |> update_key("catches", in_parts)
    else
      node
    end
  end

  defp update_key(map, key, fun) when is_map(map) and is_map_key(map, key),
    do: Map.update!(map, key, fun)

  defp update_key(other, _key, _fun), do: other

  # A node as inserted: no rename markers, at any depth. A new node's id is
  # already the one the client chose for it.
  defp clean(node) do
    [node] =
      Node.map_tree([node], "", fn node, _path -> Map.delete(node, "_rename") end)

    node
  end
end
