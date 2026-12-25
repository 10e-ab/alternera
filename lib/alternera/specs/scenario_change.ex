defmodule Alternera.Specs.ScenarioChange do
  @moduledoc """
  Changes to a spec's scenarios that were written somewhere else, as a
  list of rows, and are brought into the spec: what a request that names
  a spec does when it is built, beside its landscape (`Specs.Change`).
  The spec side knows nothing of requests: it is handed the rows
  (`Alternera.Specs.ScenarioRows` has their form), the number to stamp
  on the ones it writes and a reason to write on the versions.

  ## Which rows

  A row with `"landed_build"` was written by an earlier call and says the
  same since: it is left alone. Every other row is written, in the order
  of the list.

  ## The rules, per row

  The row's scenario is the spec's scenario with its `"scenario_id"`, if
  the spec still has it.

    * **added**, no scenario: its feature is added to the spec, last, when
      the spec has none of that name (whatever its case); the scenario is
      added last under it. A row without a feature is refused, with
      nothing written.
    * **reworded** (and an added row that landed before and was changed
      since), with its scenario: the scenario says what the row says, and
      moves last under the row's feature when the row moved it
      (`ScenarioRows.moved?/1`: it names another feature than the one
      the scenario was under). A row that did not move it leaves it
      where the spec has it now, so a feature renamed in the spec since
      is not brought back under its old name. When the spec changed what
      the scenario says since the row last met it (`"was"`), the row
      still wins, and that is said.
    * **reworded**, its scenario gone from the spec: the scenario comes
      back as the row has it, under the row's feature (else the one it was
      under), and that is said.
    * **removed**, with its scenario: the scenario is removed, unless the
      spec changed what it says since `"was"` (the feature it sits under
      does not count): then it stays, that is said, and the
      row is not stamped, so it is still a change of the request.
    * **removed**, its scenario gone: nothing to do.

  These are the rules of `Specs.Change` for a row changed on both sides:
  a change of wording wins over the spec's, a removal does not.

  The row's tests are linked to the scenario it wrote. A test proves only
  a scenario of a spec that links its pipeline
  (`Validations.TestOfLinkedPipeline`), so a pipeline the spec does not
  link yet is linked first: the request built it for this spec. Tests the
  scenario already had stay, and a test that is gone is said and left
  out.

  ## What comes back

  `apply/6` writes in one transaction, the spec locked, past the policies
  (who marks a request built need not be allowed to edit specs) and
  stamped with the actor and the reason (`request_id`, `request_name`),
  so the history says who and why (`Specs.History`). It gives
  `%{added:, reworded:, removed:, kept:, features:, rows:}`: the
  scenarios it added, reworded and removed (`%{id, scenario_id, text,
  feature}`, `id` the row's), a sentence for each thing that went another
  way than the row said, the features it added, and the whole list of
  rows as it is afterwards: each written row with `"landed_build"`, the
  scenario it wrote as `"scenario_id"` and what that scenario says now as
  `"was"`.
  """

  require Ash.Query

  alias Alternera.Specs.Link
  alias Alternera.Specs.Scenario
  alias Alternera.Specs.ScenarioRows
  alias Alternera.Specs.ScenarioTest
  alias Alternera.Specs.Spec
  alias Alternera.Specs.Writing
  alias Alternera.Testing.PipelineTest

  @typedoc "One scenario the call wrote: the row's `id`, the scenario, its sentence and feature."
  @type item :: %{
          id: String.t(),
          scenario_id: String.t(),
          text: String.t(),
          feature: String.t() | nil
        }

  @type summary :: %{
          added: [item()],
          reworded: [item()],
          removed: [item()],
          kept: [String.t()],
          features: [String.t()],
          rows: [map()]
        }

  @doc """
  Writes the rows that have not landed into the spec (see the module
  doc): `{:ok, summary}`, `{:error, :not_found}` when the tenant has no
  such spec, or `{:error, sentence | error}`; nothing is written on an
  error. `build` is stamped on each written row and `reason` is
  `%{request_id:, request_name:}`.
  """
  @spec apply(String.t(), term(), String.t(), [map()], pos_integer(), map()) ::
          {:ok, summary()} | {:error, term()}
  def apply(tenant_id, actor, spec_id, rows, build, reason) do
    opts = [actor: actor, authorize?: false, context: %{paper_trail_metadata: metadata(reason)}]
    rows = List.wrap(rows)

    with {:ok, spec} <- spec(tenant_id, spec_id) do
      if Enum.all?(rows, &ScenarioRows.landed?/1) do
        {:ok, %{added: [], reworded: [], removed: [], kept: [], features: [], rows: rows}}
      else
        Writing.transaction(fn ->
          with {:ok, spec} <- Writing.locked(spec),
               {:ok, state} <- state(spec, rows, build, opts),
               {:ok, state} <- write_all(state, rows) do
            {:ok,
             %{
               added: Enum.reverse(state.added),
               reworded: Enum.reverse(state.reworded),
               removed: Enum.reverse(state.removed),
               kept: Enum.reverse(state.kept),
               features: state.spec.features -- spec.features,
               rows: Enum.reverse(state.rows)
             }}
          end
        end)
      end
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

  # What the writes go by: the spec's scenarios, the pipelines it links,
  # and the tests the rows name.
  defp state(spec, rows, build, opts) do
    read = [tenant: spec.tenant_id, authorize?: false]
    test_ids = rows |> Enum.flat_map(&List.wrap(&1["test_ids"])) |> Enum.uniq()

    with {:ok, scenarios} <- Scenario |> Ash.Query.filter(spec_id == ^spec.id) |> Ash.read(read),
         {:ok, links} <-
           Link
           |> Ash.Query.filter(spec_id == ^spec.id and kind == :pipeline)
           |> Ash.read(read),
         {:ok, tests} <- tests(test_ids, read),
         {:ok, pairs} <-
           ScenarioTest
           |> Ash.Query.filter(scenario.spec_id == ^spec.id)
           |> Ash.Query.select([:scenario_id, :pipeline_test_id])
           |> Ash.read(read) do
      {:ok,
       %{
         spec: spec,
         build: build,
         opts: opts,
         scenarios: Map.new(scenarios, &{&1.id, &1}),
         pipelines: MapSet.new(links, &to_string(&1.target_id)),
         tests: Map.new(tests, &{to_string(&1.id), &1}),
         pairs: MapSet.new(pairs, &{&1.scenario_id, to_string(&1.pipeline_test_id)}),
         added: [],
         reworded: [],
         removed: [],
         kept: [],
         rows: []
       }}
    end
  end

  defp tests([], _read), do: {:ok, []}

  defp tests(ids, read) do
    PipelineTest
    |> Ash.Query.filter(id in ^ids)
    |> Ash.Query.select([:id, :name, :pipeline_id])
    |> Ash.read(read)
  end

  # ── the writes ─────────────────────────────────────────────────────

  defp write_all(state, rows) do
    Enum.reduce_while(rows, {:ok, state}, fn row, {:ok, state} ->
      result = if ScenarioRows.landed?(row), do: {:ok, keep(state, row)}, else: write(state, row)

      case result do
        {:ok, state} -> {:cont, {:ok, state}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  defp keep(state, row), do: %{state | rows: [row | state.rows]}

  defp write(state, %{"kind" => "removed"} = row) do
    case target(state, row) do
      nil ->
        {:ok, keep(state, landed(row, state))}

      scenario ->
        if ScenarioRows.changed_since?(row, scenario) do
          sentence =
            "The scenario #{quoted(scenario.text)} was changed in the spec since, so it stays, " <>
              "though the request removed it."

          {:ok, keep(%{state | kept: [sentence | state.kept]}, row)}
        else
          with :ok <- Ash.destroy(scenario, state.opts) do
            state = %{
              state
              | scenarios: Map.delete(state.scenarios, scenario.id),
                removed: [item(row, scenario) | state.removed]
            }

            {:ok, keep(state, landed(row, state))}
          end
        end
    end
  end

  defp write(state, row) do
    case target(state, row) do
      nil -> add(state, row)
      scenario -> revise(state, row, scenario)
    end
  end

  defp target(state, row), do: row["scenario_id"] && Map.get(state.scenarios, row["scenario_id"])

  # A scenario the spec does not have: a new one, or one that is back.
  defp add(state, row) do
    feature = row["feature"] || get_in(row, ["was", "feature"])
    back? = row["scenario_id"] != nil

    with :ok <- placed(feature, row),
         {:ok, state, feature} <- feature(state, feature),
         attrs = %{spec_id: state.spec.id, feature: feature, position: last(state, feature)},
         {:ok, scenario} <-
           Ash.create(
             Scenario,
             Map.merge(content(row), attrs),
             [action: :add, tenant: state.spec.tenant_id] ++ state.opts
           ),
         {:ok, state} <- link_tests(state, row, scenario) do
      kept =
        if back?,
          do: [
            "The scenario #{quoted(row["text"])} was removed from the spec since; the request " <>
              "changed it, so it is back as the request has it."
            | state.kept
          ],
          else: state.kept

      state = %{
        state
        | scenarios: Map.put(state.scenarios, scenario.id, scenario),
          added: [item(row, scenario) | state.added],
          kept: kept
      }

      {:ok, keep(state, landed(row, state, scenario))}
    end
  end

  defp placed(nil, row),
    do:
      {:error,
       "The scenario #{quoted(row["text"])} has no feature yet: place it under a feature first."}

  defp placed(_feature, _row), do: :ok

  defp revise(state, row, scenario) do
    feature = if ScenarioRows.moved?(row), do: row["feature"], else: scenario.feature
    changed? = ScenarioRows.changed_since?(row, scenario)

    with {:ok, state, feature} <- feature(state, feature),
         {:ok, edited} <- edit(scenario, content(row), state.opts),
         {:ok, moved} <- move(state, edited, feature),
         {:ok, state} <- link_tests(state, row, moved) do
      kept =
        if changed? and moved != scenario,
          do: [
            "The scenario #{quoted(scenario.text)} was changed in the spec since; the request " <>
              "reworded it, so it says what the request has."
            | state.kept
          ],
          else: state.kept

      state = %{
        state
        | scenarios: Map.put(state.scenarios, moved.id, moved),
          reworded:
            if(moved != scenario, do: [item(row, moved) | state.reworded], else: state.reworded),
          kept: kept
      }

      {:ok, keep(state, landed(row, state, moved))}
    end
  end

  defp edit(scenario, attrs, opts) do
    if Enum.all?(attrs, fn {key, value} -> Map.fetch!(scenario, key) == value end),
      do: {:ok, scenario},
      else: Ash.update(scenario, attrs, [action: :edit] ++ opts)
  end

  defp move(_state, %Scenario{feature: feature} = scenario, feature), do: {:ok, scenario}

  defp move(state, scenario, feature) do
    attrs = %{feature: feature, position: last(state, feature)}
    Ash.update(scenario, attrs, [action: :move] ++ state.opts)
  end

  # The spec's own spelling of the feature, added last when it has none.
  defp feature(state, name) do
    folded = String.downcase(name)

    case Enum.find(state.spec.features, &(String.downcase(&1) == folded)) do
      nil ->
        with {:ok, spec} <-
               Ash.update(state.spec, %{features: state.spec.features ++ [name]}, state.opts),
             do: {:ok, %{state | spec: spec}, name}

      held ->
        {:ok, state, held}
    end
  end

  # The place after the last scenario under the feature.
  defp last(state, feature) do
    state.scenarios
    |> Map.values()
    |> Enum.filter(&(&1.feature == feature))
    |> Enum.map(& &1.position)
    |> Enum.max(fn -> -1 end)
    |> Kernel.+(1)
  end

  defp content(row) do
    said = ScenarioRows.said(row)

    %{
      text: said["text"],
      given: said["given"],
      when: said["when"],
      then: said["then"],
      question: said["question"]
    }
  end

  # The row's tests on the scenario; the pipeline of a test is linked to
  # the spec first when it is not.
  defp link_tests(state, row, scenario) do
    Enum.reduce_while(List.wrap(row["test_ids"]), {:ok, state}, fn id, {:ok, state} ->
      case link_test(state, scenario, id, Map.get(state.tests, id)) do
        {:ok, state} -> {:cont, {:ok, state}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  defp link_test(state, scenario, _id, nil) do
    sentence =
      "A test that proves #{quoted(scenario.text)} is gone, so it is not linked to the scenario."

    {:ok, %{state | kept: [sentence | state.kept]}}
  end

  defp link_test(state, scenario, id, test) do
    pipeline_id = to_string(test.pipeline_id)
    create = [tenant: state.spec.tenant_id] ++ state.opts

    with {:ok, state} <- link_pipeline(state, pipeline_id, create) do
      if MapSet.member?(state.pairs, {scenario.id, id}) do
        {:ok, state}
      else
        attrs = %{scenario_id: scenario.id, pipeline_test_id: id}

        with {:ok, _pair} <- Ash.create(ScenarioTest, attrs, create),
             do: {:ok, %{state | pairs: MapSet.put(state.pairs, {scenario.id, id})}}
      end
    end
  end

  defp link_pipeline(state, pipeline_id, create) do
    if MapSet.member?(state.pipelines, pipeline_id) do
      {:ok, state}
    else
      attrs = %{spec_id: state.spec.id, kind: :pipeline, target_id: pipeline_id}

      with {:ok, _link} <- Ash.create(Link, attrs, create),
           do: {:ok, %{state | pipelines: MapSet.put(state.pipelines, pipeline_id)}}
    end
  end

  # ── the rows afterwards ────────────────────────────────────────────

  defp landed(row, state), do: Map.put(row, "landed_build", state.build)

  defp landed(row, state, scenario) do
    was = scenario |> ScenarioRows.said_by() |> Map.reject(fn {_key, value} -> is_nil(value) end)

    Map.merge(row, %{
      "landed_build" => state.build,
      "scenario_id" => scenario.id,
      "was" => was
    })
  end

  defp item(row, scenario),
    do: %{id: row["id"], scenario_id: scenario.id, text: scenario.text, feature: scenario.feature}

  defp quoted(text), do: "\"" <> text <> "\""
end
