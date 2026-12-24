defmodule Alternera.Specs.Change do
  @moduledoc """
  A change to a spec's landscape (its systems with their roles, its flows
  and its data rows) that was made somewhere else on a copy of it, and is
  brought back: what a request that names a spec does when it is built.
  The spec side knows nothing of requests: it is handed three lists, the
  base they were copied from and a reason to write on the versions.

  ## The three sides

    * the spec **now** (its system links, `flows`, `data_rows`);
    * the **copy** as it is now, `%{systems:, flows:, data_rows:}` under
      atom or string keys, the rows as `Alternera.Landscape.FlowRows` has
      them (`systems` as `%{"id", "role"}`);
    * the **base**, a map under string keys: the spec's `"systems"`,
      `"flows"` and `"data_rows"` when the copy last met the spec, and
      under `"request"` the copy's own three lists at that time (left out:
      the same as the spec's, which is so when the copy was just made).

  A row is matched by its `"id"`, a system by its registry id. What the
  copy changed is the copy against the base's `"request"` lists; what the
  spec changed since is the spec now against the base's spec lists.

  ## The rules, per row

    * added on the copy: added to the spec (last);
    * changed on the copy: replaces the spec's row, also when the spec
      changed it since (the copy wins); a row the spec removed since comes
      back as the copy has it, and that is said;
    * removed on the copy: removed from the spec, unless the spec changed
      the row since: then it stays, and that is said;
    * untouched on the copy: the spec's row stays as the spec has it, and
      so does every row the spec gained since.

  Systems follow the same rules with the role as the content (no role and
  `other` are the same): a system added is linked, a changed role is set,
  a removed system is unlinked. A removed system stays, and that is said,
  when the spec changed its role since or when a flow the spec has after
  the change still names it: unlinking here never takes a flow along
  (`Specs.Writing.unlink/5` does, on the spec's own page, after asking).

  `plan/4` works this out without writing; `apply/6` writes it in one
  transaction: systems linked and roles set first, then the rows, then the
  systems unlinked. The writes skip the policies (who marks a request
  built need not be allowed to edit specs) and carry the actor, so the
  versions say who, and `request_id` and `request_name` from the reason,
  so the history says why (`Specs.History`).
  """

  require Ash.Query

  alias Alternera.Landscape.FlowRows
  alias Alternera.Specs.Link
  alias Alternera.Specs.Rows
  alias Alternera.Specs.Spec
  alias Alternera.Specs.Targets
  alias Alternera.Specs.Writing

  @parts [:systems, :flows, :data_rows]
  @row_fields %{flows: {"flow", "name"}, data_rows: {"data row", "what"}}

  @typedoc "Three lists of rows under the string keys systems, flows and data_rows."
  @type landscape :: %{String.t() => [map()]}

  @typedoc "One row that the change adds, changes or removes: its part, id and name."
  @type item :: %{part: :systems | :flows | :data_rows, id: String.t(), name: String.t()}

  @typedoc """
  What `plan/4` works out: per part the rows the change adds, changes and
  removes, `kept` (a sentence for each thing that stays against the copy),
  and, for `apply/6`, the lists the spec ends with and the link steps.
  """
  @type plan :: %{
          added: [item()],
          changed: [item()],
          removed: [item()],
          kept: [String.t()],
          flows: [map()],
          data_rows: [map()],
          links: [{:link | :role | :unlink, String.t(), String.t() | nil}]
        }

  @typedoc "What `apply/6` did: the plan's `added`, `changed`, `removed` and `kept`, and the spec's `landscape` after it."
  @type summary :: %{
          added: [item()],
          changed: [item()],
          removed: [item()],
          kept: [String.t()],
          landscape: landscape()
        }

  @doc """
  The spec's landscape as a copy takes it: `{:ok, %{"systems", "flows",
  "data_rows"}}`, the systems as `%{"id", "role"}` (a link without a role
  is `other`), or `{:error, :not_found}` when the tenant has no such spec.
  Read within the tenant, past the policies: every member reads specs.
  """
  @spec landscape(String.t(), String.t()) :: {:ok, landscape()} | {:error, term()}
  def landscape(tenant_id, spec_id) do
    with {:ok, spec} <- spec(tenant_id, spec_id),
         {:ok, links} <- links(spec),
         do: {:ok, landscape_of(spec, links)}
  end

  defp landscape_of(spec, links) do
    %{
      "systems" =>
        Enum.map(links, &%{"id" => to_string(&1.target_id), "role" => &1.role || "other"}),
      "flows" => spec.flows,
      "data_rows" => spec.data_rows
    }
  end

  @doc """
  What bringing `copy` back would do to a spec that is `now` (a
  `landscape/2`), given `base` (see the module doc; nil: nothing was
  copied, so every row of the copy is new). `names` is system id to name,
  for the sentences. Writes nothing.
  """
  @spec plan(landscape(), map(), map() | nil, %{String.t() => String.t()}) :: plan()
  def plan(now, copy, base, names \\ %{}) do
    copy = tidy(copy)
    base = base || %{}
    theirs = tidy(base)
    own = tidy(base["request"] || base)

    flows = rows(:flows, now["flows"], copy.flows, own.flows, theirs.flows)
    data = rows(:data_rows, now["data_rows"], copy.data_rows, own.data_rows, theirs.data_rows)

    systems =
      systems(roles(now["systems"]), copy.systems, own.systems, theirs.systems, flows.rows, names)

    %{
      added: systems.added ++ flows.added ++ data.added,
      changed: systems.changed ++ flows.changed ++ data.changed,
      removed: systems.removed ++ flows.removed ++ data.removed,
      kept: systems.kept ++ flows.kept ++ data.kept,
      flows: flows.rows,
      data_rows: data.rows,
      links: systems.links
    }
  end

  @doc """
  `plan/4` for the spec as it is now, read within the tenant: `{:ok,
  plan}`, or `{:error, :not_found}` when the spec is gone.
  """
  @spec pending(String.t(), String.t(), map(), map() | nil) :: {:ok, plan()} | {:error, term()}
  def pending(tenant_id, spec_id, copy, base) do
    with {:ok, spec} <- spec(tenant_id, spec_id),
         {:ok, links} <- links(spec),
         {:ok, names} <- names(tenant_id, links, copy, base) do
      {:ok, plan(landscape_of(spec, links), copy, base, names)}
    end
  end

  @doc """
  Brings `copy` back into the spec (see the module doc) in one
  transaction: `{:ok, summary}`, `{:error, :not_found}` when the tenant
  has no such spec (nothing is written), or `{:error, sentence | error}`
  with nothing written. `reason` is `%{request_id:, request_name:}`.
  """
  @spec apply(String.t(), term(), String.t(), map(), map() | nil, map()) ::
          {:ok, summary()} | {:error, term()}
  def apply(tenant_id, actor, spec_id, copy, base, reason) do
    opts = [actor: actor, authorize?: false, context: %{paper_trail_metadata: metadata(reason)}]

    # The spec is read under a lock, in the transaction: the plan is made
    # from what is written over, not from what was there a moment before.
    with {:ok, spec} <- spec(tenant_id, spec_id) do
      Writing.transaction(fn ->
        with {:ok, spec} <- Writing.locked(spec),
             {:ok, links} <- links(spec),
             {:ok, names} <- names(tenant_id, links, copy, base),
             plan = plan(landscape_of(spec, links), copy, base, names),
             :ok <- link(spec, links, plan.links, opts),
             {:ok, spec} <- put_rows(spec, plan, opts),
             :ok <- unlink(links, plan.links, opts),
             {:ok, links} <- links(spec) do
          {:ok,
           plan
           |> Map.take([:added, :changed, :removed, :kept])
           |> Map.put(:landscape, landscape_of(spec, links))}
        end
      end)
    end
  end

  defp metadata(reason) do
    %{
      request_id: reason[:request_id] || reason["request_id"],
      request_name: reason[:request_name] || reason["request_name"]
    }
  end

  # ── reading ────────────────────────────────────────────────────────

  defp spec(tenant_id, spec_id) do
    with true <- is_binary(spec_id),
         {:ok, id} <- Ecto.UUID.cast(spec_id),
         {:ok, %Spec{} = spec} <-
           Ash.get(Spec, id, tenant: tenant_id, authorize?: false, not_found_error?: false) do
      {:ok, spec}
    else
      {:error, error} -> {:error, error}
      _none -> {:error, :not_found}
    end
  end

  defp links(spec) do
    Link
    |> Ash.Query.filter(spec_id == ^spec.id and kind == :system)
    |> Ash.Query.sort(inserted_at: :asc, id: :asc)
    |> Ash.read(tenant: spec.tenant_id, authorize?: false)
  end

  # The names of every system a sentence may name: the spec's and the
  # copy's.
  defp names(tenant_id, links, copy, base) do
    kept = Map.new(links, &{to_string(&1.target_id), &1.target_name})
    base = base || %{}

    ids =
      for list <- [tidy(copy).systems, tidy(base).systems, tidy(base["request"] || %{}).systems],
          {id, _role} <- list,
          uniq: true,
          do: id

    case Targets.names(tenant_id, :system, Enum.uniq(Map.keys(kept) ++ ids)) do
      {:ok, names} -> {:ok, Map.merge(kept, names)}
      {:error, error} -> {:error, error}
    end
  end

  # ── the plan ───────────────────────────────────────────────────────

  # The three lists of a copy or a base: rows by the shared rules, the
  # systems as id to role.
  defp tidy(lists) when is_map(lists) do
    %{
      systems: roles(part(lists, :systems)),
      flows: FlowRows.normalize(:flows, part(lists, :flows), ids: true),
      data_rows: FlowRows.normalize(:data_rows, part(lists, :data_rows), ids: true)
    }
  end

  defp tidy(_none), do: tidy(%{})

  defp part(lists, part) when part in @parts,
    do: Map.get(lists, part) || Map.get(lists, Atom.to_string(part)) || []

  # System id to role, in order; no role is `other`.
  defp roles(systems) do
    for %{"id" => id} = row <- FlowRows.normalize(:systems, systems), uniq: true do
      {id, row["role"] || "other"}
    end
  end

  defp rows(field, now, copy, own, theirs) do
    {word, main} = Map.fetch!(@row_fields, field)
    now = List.wrap(now)
    now_by = by_id(now)
    own_by = by_id(own)
    theirs_by = by_id(theirs)
    copy_ids = MapSet.new(copy, & &1["id"])
    item = &%{part: field, id: &1["id"], name: &1[main]}

    # What the copy holds: added, changed or as it was.
    written =
      Enum.reduce(copy, %{put: %{}, added: [], changed: [], kept: []}, fn row, acc ->
        case written(row, own_by[row["id"]], now_by[row["id"]]) do
          :same ->
            acc

          :added ->
            %{acc | put: Map.put(acc.put, row["id"], row), added: [item.(row) | acc.added]}

          :back ->
            sentence =
              "The #{word} #{row[main]} was removed from the spec since; " <>
                "the request changed it, so it is back as the request has it."

            %{
              acc
              | put: Map.put(acc.put, row["id"], row),
                added: [item.(row) | acc.added],
                kept: [sentence | acc.kept]
            }

          :changed ->
            %{acc | put: Map.put(acc.put, row["id"], row), changed: [item.(row) | acc.changed]}
        end
      end)

    # What the copy no longer holds: removed, unless the spec changed it.
    {removed, stays} =
      own
      |> Enum.reject(&(&1["id"] in copy_ids))
      |> Enum.filter(&is_map_key(now_by, &1["id"]))
      |> Enum.split_with(&(now_by[&1["id"]] == (theirs_by[&1["id"]] || &1)))

    gone = MapSet.new(removed, & &1["id"])

    kept =
      for row <- stays do
        "The #{word} #{now_by[row["id"]][main]} was changed in the spec since, so it stays, " <>
          "though the request removed it."
      end

    replaced = for row <- now, row["id"] not in gone, do: Map.get(written.put, row["id"], row)
    new = for row <- copy, is_map_key(written.put, row["id"]), now_by[row["id"]] == nil, do: row

    %{
      rows: replaced ++ new,
      added: Enum.reverse(written.added),
      changed: Enum.reverse(written.changed),
      removed: Enum.map(removed, &item.(now_by[&1["id"]])),
      kept: Enum.reverse(written.kept) ++ kept
    }
  end

  # What a row of the copy is to the spec: `was` the row in the copy's
  # base, `is` the spec's row now.
  defp written(row, was, is) when was == row or is == row, do: :same
  defp written(_row, nil, nil), do: :added
  defp written(_row, _was, nil), do: :back
  defp written(_row, _was, _is), do: :changed

  defp by_id(rows), do: Map.new(rows, &{&1["id"], &1})

  defp systems(now, copy, own, theirs, flows_after, names) do
    now_by = Map.new(now)
    own_by = Map.new(own)
    theirs_by = Map.new(theirs)
    copy_ids = MapSet.new(copy, &elem(&1, 0))
    item = &%{part: :systems, id: &1, name: names[&1] || "A system"}
    start = %{links: [], added: [], changed: [], removed: [], kept: []}

    acc =
      Enum.reduce(copy, start, fn {id, role}, acc ->
        case written(role, own_by[id], now_by[id]) do
          :same ->
            acc

          :changed ->
            %{acc | links: [{:role, id, role} | acc.links], changed: [item.(id) | acc.changed]}

          _added_or_back ->
            %{acc | links: [{:link, id, role} | acc.links], added: [item.(id) | acc.added]}
        end
      end)

    acc =
      own
      |> Enum.reject(fn {id, _role} -> id in copy_ids or not is_map_key(now_by, id) end)
      |> Enum.reduce(acc, fn {id, role}, acc ->
        changed? = now_by[id] != (theirs_by[id] || role)

        case stays(changed?, Rows.flows_using(flows_after, id), item.(id).name) do
          nil ->
            %{acc | links: [{:unlink, id, nil} | acc.links], removed: [item.(id) | acc.removed]}

          sentence ->
            %{acc | kept: [sentence | acc.kept]}
        end
      end)

    Map.new(acc, fn {key, list} -> {key, Enum.reverse(list)} end)
  end

  # Why a system the copy removed stays in the spec, or nil when it goes.
  defp stays(true, _using, name),
    do:
      "The role of #{name} was changed in the spec since, so the system stays, " <>
        "though the request removed it."

  defp stays(false, [], _name), do: nil

  defp stays(false, using, name),
    do:
      "The system #{name} stays, though the request removed it: " <>
        "#{flow_words(using)} still #{if length(using) == 1, do: "names", else: "name"} it."

  defp flow_words([flow]), do: "the spec's flow #{flow["name"]}"
  defp flow_words(flows), do: "the spec's flows #{Enum.map_join(flows, ", ", & &1["name"])}"

  # ── the writes ─────────────────────────────────────────────────────

  defp link(spec, links, steps, opts) do
    by_target = Map.new(links, &{to_string(&1.target_id), &1})

    Writing.each(steps, fn
      {:link, id, role} ->
        attrs = %{spec_id: spec.id, kind: :system, target_id: id, role: role}
        Ash.create(Link, attrs, [tenant: spec.tenant_id] ++ opts)

      {:role, id, role} ->
        Ash.update(Map.fetch!(by_target, id), %{role: role}, opts)

      {:unlink, _id, _role} ->
        {:ok, :later}
    end)
  end

  defp unlink(links, steps, opts) do
    by_target = Map.new(links, &{to_string(&1.target_id), &1})

    Writing.each(steps, fn
      {:unlink, id, _role} ->
        with :ok <- Ash.destroy(Map.fetch!(by_target, id), opts), do: {:ok, :unlinked}

      _linked ->
        {:ok, :done}
    end)
  end

  defp put_rows(%Spec{flows: flows, data_rows: data} = spec, %{flows: flows, data_rows: data}, _),
    do: {:ok, spec}

  defp put_rows(spec, plan, opts) do
    Ash.update(
      spec,
      %{flows: plan.flows, data_rows: plan.data_rows},
      [action: :set_landscape] ++ opts
    )
  end
end
