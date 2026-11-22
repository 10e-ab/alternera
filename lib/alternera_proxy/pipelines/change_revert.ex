defmodule AlterneraProxy.Pipelines.ChangeRevert do
  @moduledoc """
  A pipeline with some of its changes put back, for leaving them out of a
  release (`Releases.leave_out/5`). Pure: `old` and `new` are two revisions
  of one pipeline as stored, and the result is the attributes of `new` with
  each picked change undone as `old` has it, ready for the pipeline's
  `update`.

  A change is named as the comparison names it:

    * `"step:<id>"`, a step `new` holds: one `old` lacks is dropped, with
      what it holds; one both hold gets its own fields back from `old`
      while every list of steps inside it stays as `new` has it, so its
      inner steps are left out one by one;
    * `"removed:<id>"`, a step only `old` holds: put back in the list it
      was in, after the step before it there (or before the one after),
      else at its old place in that list; refused when that list is gone;
    * `"setting:<field>"`, one of `settings/0`; `"host"`, `"private"`,
      `"conditions"`.

  Steps are found by id at any depth: a step is a map with an `"id"` and a
  `"plugin"` or `"type"`, a container's steps any list of them inside it
  (`steps`, `catches[].steps`, a branch's lanes).
  """

  @sections ~w(before implementation after on_error)a

  @settings ~w(name description priority enabled deadline_ms body_max_bytes over_limit
               failure_log_level request_body_index response_body_index access_groups
               access_proxy_users access_scopes labels parameters context)a

  @doc "The settings a `\"setting:<field>\"` change may name."
  @spec settings() :: [atom()]
  def settings, do: @settings

  @doc """
  `new`'s attributes (`@sections`, settings and match) with `picks` undone:
  `{:ok, attrs}`, or `{:error, reason}` for a change that is no change of
  these two (`{:unknown_change, pick}`) or a removed step with no list to go
  back to (`{:no_place, id}`).
  """
  @spec revert(map(), map(), [String.t()]) :: {:ok, map()} | {:error, term()}
  def revert(old, new, picks) do
    attrs =
      Map.new(@sections ++ @settings ++ [:host_pattern, :private, :conditions], fn key ->
        {key, Map.get(new, key)}
      end)

    Enum.reduce_while(picks, {:ok, attrs}, fn pick, {:ok, attrs} ->
      case apply_pick(pick, old, attrs) do
        {:ok, attrs} -> {:cont, {:ok, attrs}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp apply_pick("host", old, attrs), do: {:ok, %{attrs | host_pattern: old.host_pattern}}
  defp apply_pick("private", old, attrs), do: {:ok, %{attrs | private: old.private}}
  defp apply_pick("conditions", old, attrs), do: {:ok, %{attrs | conditions: old.conditions}}

  defp apply_pick("setting:" <> field = pick, old, attrs) do
    case Enum.find(@settings, &(Atom.to_string(&1) == field)) do
      nil -> {:error, {:unknown_change, pick}}
      key -> {:ok, Map.put(attrs, key, Map.get(old, key))}
    end
  end

  defp apply_pick("step:" <> id = pick, old, attrs) do
    if find(sections(attrs), id) do
      {:ok, put_sections(attrs, revert_step(sections(attrs), id, find(sections(old), id)))}
    else
      {:error, {:unknown_change, pick}}
    end
  end

  defp apply_pick("removed:" <> id = pick, old, attrs) do
    with %{} = step <- find(sections(old), id) || {:error, {:unknown_change, pick}},
         nil <- find(sections(attrs), id) || nil,
         {:ok, tree} <- put_back(sections(old), sections(attrs), id, step) do
      {:ok, put_sections(attrs, tree)}
    else
      {:error, _reason} = error -> error
      %{} -> {:error, {:unknown_change, pick}}
    end
  end

  defp apply_pick(pick, _old, _attrs), do: {:error, {:unknown_change, pick}}

  # The sections as one map, so a walk sees them as one tree.
  defp sections(attrs), do: Map.new(@sections, &{Atom.to_string(&1), Map.get(attrs, &1) || []})

  defp put_sections(attrs, tree),
    do: Enum.reduce(@sections, attrs, &Map.put(&2, &1, Map.fetch!(tree, Atom.to_string(&1))))

  # ── Steps ──────────────────────────────────────────────────────────────

  defp step?(%{"id" => id} = map) when is_binary(id),
    do: Map.has_key?(map, "plugin") or Map.has_key?(map, "type")

  defp step?(_value), do: false

  defp find(value, id) do
    cond do
      step?(value) and value["id"] == id -> value
      is_map(value) -> Enum.find_value(Map.values(value), &find(&1, id))
      is_list(value) -> Enum.find_value(value, &find(&1, id))
      true -> nil
    end
  end

  # Added (no `old`): dropped. Changed: its own fields from `old`, its
  # inner steps as they are.
  defp revert_step(tree, id, old_step) do
    walk(tree, fn step ->
      cond do
        step["id"] != id -> step
        is_nil(old_step) -> :drop
        true -> keep_steps(old_step, step)
      end
    end)
  end

  defp walk(list, fun) when is_list(list) do
    Enum.flat_map(list, fn item ->
      case walk(item, fun) do
        :drop -> []
        item -> [item]
      end
    end)
  end

  defp walk(map, fun) when is_map(map) do
    map = Map.new(map, fn {key, value} -> {key, walk(value, fun)} end)
    if step?(map), do: fun.(map), else: map
  end

  defp walk(value, _fun), do: value

  # `old`'s fields, but whatever holds steps as `now` has it.
  defp keep_steps(old, now) when is_map(old) and is_map(now) do
    (Map.keys(old) ++ Map.keys(now))
    |> Enum.uniq()
    |> Enum.reduce(%{}, fn key, acc ->
      case pick_value(Map.fetch(old, key), Map.fetch(now, key)) do
        {:ok, value} -> Map.put(acc, key, value)
        :none -> acc
      end
    end)
  end

  defp pick_value(old, {:ok, now} = kept) do
    old_value = elem_ok(old)

    cond do
      not (holds_steps?(now) or holds_steps?(old_value)) -> old_or_none(old)
      is_map(old_value) and is_map(now) and not step?(now) -> {:ok, keep_steps(old_value, now)}
      lanes?(old_value, now) -> {:ok, Enum.zip_with(old_value, now, &keep_steps/2)}
      true -> kept
    end
  end

  defp pick_value(old, :error),
    do: if(holds_steps?(elem_ok(old)), do: :none, else: old_or_none(old))

  defp old_or_none({:ok, value}), do: {:ok, value}
  defp old_or_none(:error), do: :none

  defp elem_ok({:ok, value}), do: value
  defp elem_ok(:error), do: nil

  # Two lists of lanes (maps holding steps, not steps) of the same length.
  defp lanes?(old, now) when is_list(old) and is_list(now) and length(old) == length(now),
    do: Enum.all?(old ++ now, &(is_map(&1) and not step?(&1)))

  defp lanes?(_old, _now), do: false

  defp holds_steps?(value) do
    cond do
      step?(value) -> true
      is_map(value) -> Enum.any?(Map.values(value), &holds_steps?/1)
      is_list(value) -> Enum.any?(value, &holds_steps?/1)
      true -> false
    end
  end

  # ── Putting a removed step back ───────────────────────────────────────

  defp put_back(old_tree, tree, id, step) do
    case place(old_tree, id) do
      nil ->
        {:error, {:no_place, id}}

      {owner, path, index, before, later} ->
        list =
          case owner do
            nil -> get_path(tree, path)
            owner_id -> tree |> find(owner_id) |> get_path(path)
          end

        if is_list(list) do
          at = position(list, before, later, index)
          new_list = List.insert_at(list, at, step)
          {:ok, replace_list(tree, owner, path, new_list)}
        else
          {:error, {:no_place, id}}
        end
    end
  end

  # Where `id` is in `tree`: the step owning its list (nil for a section),
  # the path from that owner to the list, its index, and the ids before and
  # after it there, nearest first.
  defp place(tree, id), do: place(tree, id, nil, [])

  defp place(list, id, owner, path) when is_list(list) do
    case Enum.find_index(list, &(step?(&1) and &1["id"] == id)) do
      nil ->
        list
        |> Enum.with_index()
        |> Enum.find_value(fn {item, index} -> place(item, id, owner, path ++ [index]) end)

      index ->
        ids = Enum.map(list, &(is_map(&1) && &1["id"]))
        before = ids |> Enum.take(index) |> Enum.reverse() |> Enum.filter(&is_binary/1)
        later = ids |> Enum.drop(index + 1) |> Enum.filter(&is_binary/1)
        {owner, path, index, before, later}
    end
  end

  defp place(map, id, owner, path) when is_map(map) do
    {owner, path} = if step?(map), do: {map["id"], []}, else: {owner, path}

    Enum.find_value(map, fn {key, value} -> place(value, id, owner, path ++ [key]) end)
  end

  defp place(_value, _id, _owner, _path), do: nil

  defp position(list, before, later, index) do
    ids = Enum.map(list, &(is_map(&1) && &1["id"]))

    cond do
      i = Enum.find_value(before, &Enum.find_index(ids, fn id -> id == &1 end)) -> i + 1
      i = Enum.find_value(later, &Enum.find_index(ids, fn id -> id == &1 end)) -> i
      true -> min(index, length(list))
    end
  end

  defp get_path(value, []), do: value
  defp get_path(map, [key | rest]) when is_map(map), do: get_path(Map.get(map, key), rest)

  defp get_path(list, [index | rest]) when is_list(list) and is_integer(index),
    do: get_path(Enum.at(list, index), rest)

  defp get_path(_value, _path), do: nil

  defp replace_list(tree, nil, path, list), do: put_path(tree, path, list)

  defp replace_list(tree, owner, path, list) do
    walk(tree, fn step -> if step["id"] == owner, do: put_path(step, path, list), else: step end)
  end

  defp put_path(_value, [], new), do: new

  defp put_path(map, [key | rest], new) when is_map(map),
    do: Map.put(map, key, put_path(Map.get(map, key), rest, new))

  defp put_path(list, [index | rest], new) when is_list(list),
    do: List.update_at(list, index, &put_path(&1, rest, new))
end
