defmodule Alternera.Specs.History.Undo do
  @moduledoc """
  Puts back what one entry of a spec's history changed
  (`Specs.History`), as `actor` and through `Specs.Writing`, so it needs
  the rights of an edit and is itself a change that the history shows.

  The whole entry is put back in one transaction or not at all. A change
  is put back only while the spec still is as that change left it: a
  scenario that was changed again, a topic that is gone or a link whose
  target no longer exists refuses the undo with a sentence, and the later
  change is undone first.

  A flow or a data row returns with the id it had, in its old place. A
  flow that names a system the spec no longer links to is refused as any
  save of it is: link the system again first (undoing the unlink that
  took the flow puts both back, the system first).

  What cannot come back is said in the notes of the result: a removed
  scenario returns as a new scenario without its links to tests, and a
  pipeline linked again does not get back the tests its unlinking took off
  scenarios (`ScenarioTest` is not versioned).
  """

  require Ash.Query

  alias Alternera.Specs.History
  alias Alternera.Specs.Link
  alias Alternera.Specs.Rows
  alias Alternera.Specs.Scenario
  alias Alternera.Specs.Spec
  alias Alternera.Specs.Targets
  alias Alternera.Specs.Writing

  # What is put back first: topics that return, then scenarios, then what
  # is removed, a topic last (it must be empty). A system is linked again
  # before the flows that name it return, and a flow that was added goes
  # before the system it names is unlinked.
  @order ~w(heading_removed heading_renamed headings_reordered name_changed summary_changed
    scenario_removed scenario_moved scenarios_reordered scenario_reworded scenario_detail_changed
    question_asked question_cleared question_changed scenario_added heading_added unlinked
    flow_removed data_row_removed flow_changed data_row_changed flow_added data_row_added linked
    role_changed spec_created)a

  @type context :: %{tenant_id: String.t(), actor: term(), spec_id: String.t()}

  @doc "Puts back the entry's changes: `{:ok, notes}`, or `{:error, sentence | error}` with nothing changed."
  @spec run(String.t(), term(), String.t(), History.entry()) ::
          {:ok, [String.t()]} | {:error, term()}
  def run(tenant_id, actor, spec_id, %{changes: changes}) do
    context = %{tenant_id: tenant_id, actor: actor, spec_id: spec_id}

    case changes |> Enum.reject(&(&1.kind == :spec_created)) |> Enum.sort_by(&rank/1) do
      [] ->
        {:error, "Creating the spec is not undone: delete the spec instead."}

      changes ->
        Writing.transaction(fn ->
          Enum.reduce_while(changes, {:ok, []}, &step(&1, &2, context))
        end)
    end
  end

  defp rank(change), do: Enum.find_index(@order, &(&1 == change.kind))

  defp step(change, {:ok, notes}, context) do
    case back(change.kind, change.data, context) do
      {:ok, more} -> {:cont, {:ok, notes ++ more}}
      {:error, error} -> {:halt, {:error, error}}
    end
  end

  # ── the spec and its topics ────────────────────────────────────────

  defp back(kind, %{from: from, to: to}, context)
       when kind in [:name_changed, :summary_changed] do
    field = if kind == :name_changed, do: :name, else: :summary

    with {:ok, spec} <- spec(context),
         :ok <- still(Map.fetch!(spec, field) == to, "The #{field} was changed again since.") do
      done(Writing.update(context.tenant_id, context.actor, spec.id, %{field => from}))
    end
  end

  defp back(:heading_added, %{name: name}, context),
    do:
      context.tenant_id
      |> Writing.remove_heading(context.actor, context.spec_id, name)
      |> topic_words()
      |> done()

  defp back(:heading_removed, %{name: name, index: index}, context) do
    with {:ok, spec} <- spec(context),
         :ok <- still(name not in spec.headings, "The topic #{name} is there again.") do
      at = min(index || length(spec.headings), length(spec.headings))
      done(Writing.add_heading(context.tenant_id, context.actor, spec.id, name, at))
    end
  end

  defp back(:heading_renamed, %{from: from, to: to}, context) do
    with {:ok, spec} <- spec(context),
         :ok <- still(to in spec.headings, "The topic #{to} is gone or was renamed again."),
         :ok <- still(from not in spec.headings, "There is a topic #{from} again.") do
      done(Writing.rename_heading(context.tenant_id, context.actor, spec.id, to, from))
    end
  end

  defp back(:headings_reordered, %{from: from, to: to}, context) do
    with {:ok, spec} <- spec(context),
         :ok <- still(spec.headings == to, "The topics were changed again since.") do
      done(Writing.reorder_headings(context.tenant_id, context.actor, spec.id, from))
    end
  end

  # ── scenarios ──────────────────────────────────────────────────────

  defp back(:scenario_added, %{id: id, snapshot: snapshot}, context) do
    with {:ok, scenario} <- scenario(context, id),
         :ok <- still(History.content(scenario) == History.content(snapshot), changed_again()) do
      done(Writing.remove_scenario(context.tenant_id, context.actor, scenario.id))
    end
  end

  defp back(:scenario_removed, %{snapshot: snapshot}, context) do
    with {:ok, spec} <- spec(context),
         :ok <- still(snapshot.heading in spec.headings, topic_gone(snapshot.heading)),
         {:ok, _scenario} <-
           Writing.add_scenario(context.tenant_id, context.actor, spec.id, snapshot) do
      {:ok,
       [
         "The scenario is back as a new scenario. Its links to tests are not kept in the history: link its tests again."
       ]}
    end
  end

  defp back(:scenario_moved, %{id: id, from: from, to: to}, context) do
    with {:ok, spec} <- spec(context),
         {:ok, scenario} <- scenario(context, id),
         :ok <- still(scenario.heading == to.heading, "The scenario was moved again since."),
         :ok <- still(from.heading in spec.headings, topic_gone(from.heading)) do
      context.tenant_id
      |> Writing.move_scenario(context.actor, scenario.id, from.heading, from.position)
      |> done()
    end
  end

  defp back(:scenarios_reordered, %{items: items}, context) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, []} ->
      with {:ok, scenario} <- scenario(context, item.id),
           :ok <- still(scenario.position == item.to, "The order was changed again since."),
           {:ok, _moved} <- Writing.move(scenario, context.actor, %{position: item.from}) do
        {:cont, {:ok, []}}
      else
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  defp back(kind, %{id: id, fields: fields}, context)
       when kind in ~w(scenario_reworded scenario_detail_changed question_asked question_cleared
              question_changed)a do
    with {:ok, scenario} <- scenario(context, id),
         now = History.content(scenario),
         :ok <-
           still(
             Enum.all?(fields, fn {field, {_from, to}} -> now[field] == to end),
             changed_again()
           ) do
      attrs = Map.new(fields, fn {field, {from, _to}} -> {field, from} end)
      done(Writing.update_scenario(context.tenant_id, context.actor, scenario.id, attrs))
    end
  end

  # ── flows and data rows ────────────────────────────────────────────

  defp back(kind, %{field: field, id: id, row: row}, context)
       when kind in [:flow_added, :data_row_added] do
    with {:ok, spec} <- spec(context),
         :ok <- still(Rows.find(Map.fetch!(spec, field), id) == row, row_changed(field)) do
      done(Writing.remove_row(context.tenant_id, context.actor, spec.id, field, id))
    end
  end

  defp back(kind, %{field: field, row: row, index: index}, context)
       when kind in [:flow_removed, :data_row_removed] do
    with {:ok, spec} <- spec(context),
         rows = Map.fetch!(spec, field),
         :ok <-
           still(is_nil(Rows.find(rows, row["id"])), "The #{row_word(field)} is there again.") do
      at = min(index, length(rows))
      done(Writing.put_row(context.tenant_id, context.actor, spec.id, field, row, at))
    end
  end

  defp back(kind, %{field: field, id: id, from: from, to: to}, context)
       when kind in [:flow_changed, :data_row_changed] do
    with {:ok, spec} <- spec(context),
         :ok <- still(Rows.find(Map.fetch!(spec, field), id) == to, row_changed(field)) do
      done(Writing.put_row(context.tenant_id, context.actor, spec.id, field, from, nil))
    end
  end

  # ── links ──────────────────────────────────────────────────────────

  defp back(:linked, %{kind: kind, target_id: target, name: name}, context) do
    with :ok <- unused(Targets.parse_kind(kind), target, name, context) do
      case Writing.unlink(context.tenant_id, context.actor, context.spec_id, kind, target) do
        {:error, :not_found} -> {:error, "#{name} is not linked any more."}
        result -> done(result)
      end
    end
  end

  defp back(:unlinked, %{kind: kind, target_id: target, role: role}, context) do
    opts = if role, do: [role: role], else: []

    with {:ok, names} <- Targets.names(context.tenant_id, kind, [target]),
         :ok <- still(is_map_key(names, target), "The #{Targets.word(kind)} no longer exists."),
         {:ok, _link} <-
           Writing.link(context.tenant_id, context.actor, context.spec_id, kind, target, opts) do
      {:ok, relinked_notes(kind)}
    end
  end

  defp back(:role_changed, %{kind: kind, target_id: target, name: name} = data, context) do
    with {:ok, link} <- link(context, kind, target),
         :ok <- still(not is_nil(link), "#{name} is not linked any more."),
         :ok <- still(link.role == data.to, "The role of #{name} was changed again since.") do
      done(Ash.update(link, %{role: data.from}, actor: context.actor))
    end
  end

  defp relinked_notes(:pipeline),
    do: [
      "The pipeline is linked again. The tests its unlinking took off scenarios are not kept in the history: link them again."
    ]

  defp relinked_notes(_kind), do: []

  # ── shared ─────────────────────────────────────────────────────────

  defp spec(context), do: Writing.fetch(Spec, context.tenant_id, context.actor, context.spec_id)

  defp scenario(context, id) do
    case Writing.fetch(Scenario, context.tenant_id, context.actor, id) do
      {:error, :not_found} -> {:error, "The scenario is gone."}
      result -> result
    end
  end

  defp link(context, kind, target) do
    Link
    |> Ash.Query.filter(spec_id == ^context.spec_id and kind == ^kind and target_id == ^target)
    |> Ash.read_one(actor: context.actor, tenant: context.tenant_id)
  end

  # Unlinking a system takes the flows and data rows that use it along
  # (`Writing.unlink/5`). The ones this entry added are gone by now (they
  # are put back first); any left came later, and an undo does not take a
  # later change with it.
  defp unused(:system, target, name, context) do
    with {:ok, spec} <- spec(context),
         {:ok, using} <- Writing.using(spec, %{target_id: target, target_name: name}) do
      rows =
        Enum.map(using.flows, &"the flow #{&1["name"]}") ++
          Enum.map(using.data, &"the data row #{&1["what"]}")

      still(
        rows == [],
        "#{name} is used by #{Enum.join(rows, ", ")}, added or changed since: " <>
          "remove or change that first."
      )
    end
  end

  defp unused(_kind, _target, _name, _context), do: :ok

  defp row_word(:flows), do: "flow"
  defp row_word(:data_rows), do: "data row"

  defp row_changed(field),
    do: "The #{row_word(field)} was changed again or is gone: undo the later change first."

  defp still(true, _sentence), do: :ok
  defp still(false, sentence), do: {:error, sentence}

  defp changed_again,
    do: "The scenario was changed again since: undo the later change first."

  defp topic_gone(name), do: "The topic #{name} is gone: add it again first."

  # `Writing` says heading; what a person reads says topic.
  defp topic_words({:error, sentence}) when is_binary(sentence),
    do:
      {:error,
       sentence |> String.replace("heading", "topic") |> String.replace("Heading", "Topic")}

  defp topic_words(result), do: result

  defp done(:ok), do: {:ok, []}
  defp done({:ok, _record}), do: {:ok, []}
  defp done({:error, error}), do: {:error, error}
end
