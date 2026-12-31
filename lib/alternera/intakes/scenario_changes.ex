defmodule Alternera.Intakes.ScenarioChanges do
  @moduledoc """
  What a request changes in the scenarios of its spec
  (`Intake.scenario_changes`, rows as `Alternera.Specs.ScenarioRows`
  has them): the scenarios it adds, rewords and removes, feature by
  feature, each with why and with the pipeline tests that prove it. A
  move to `:built` writes them into the spec (`Changes.LandInSpec`,
  rules in `Alternera.Specs.ScenarioChange`). A request that names no
  spec keeps the same list for itself: it can only add scenarios, and
  nothing is written anywhere when it is built.

  ## Reading

  `view/2` is the request's changes laid over its spec as the spec is
  now, for a page; `summary/1` what the request would still change, for a
  list; `test_ids/1` every test its rows name.

  ## Writing

  `add/3`, `reword/4`, `remove/4`, `update/4`, `drop/3`, `set_proof/4`
  and `put_all/3` each work out the new list and write it once, as
  `actor`, the way the rest of the request is written:

    * a change of what the request asks for (a row added or dropped, its
      kind, feature, wording, scenario or why) is written as the request's
      landscape is: directly while it is a draft (`:edit`), and after its
      first submit through `Intakes.Versions.write/4` (`:apply_version`),
      so it is kept in the request's history under the key
      `_scenario_changes` and the builder of a built request gets the
      task to bring it up to date;
    * a change of proof alone (a row's tests and note) is the builder's
      work and is written through `:plan`, without a revision.

  Each gives `{:ok, request}` or `{:error, sentence | error}`
  (`error_message/1` makes either a sentence). A refusal is logged as a
  warning, a failure as an error. Refused here: a scenario that is not
  one of the request's spec, a reword that says what the scenario already
  says, a second change of one scenario, and a test that is not a test of
  a pipeline linked to the request.

  A row that already landed and is changed again is a change again
  (`ScenarioRows`): the next build writes it.
  """

  require Logger

  alias Alternera.ErrorMessage
  alias Alternera.Intakes.Built
  alias Alternera.Intakes.Changes.LandInSpec
  alias Alternera.Intakes.Intake
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.TestAgreements
  alias Alternera.Intakes.Versions
  alias Alternera.Specs.Library
  alias Alternera.Specs.Proof
  alias Alternera.Specs.ScenarioRows

  @said ~w(feature text given when then question)
  @proof ~w(test_ids note)
  @not_content ["landed_build" | @proof]

  @typedoc """
  One scenario under a feature of `view/2`:

    * `kind`: `:unchanged` (a scenario of the spec the request leaves
      alone), `:added`, `:reworded` or `:removed`;
    * `id`: the row's id (nil for `:unchanged`); `scenario_id`: the spec's
      scenario (nil for an added row that has not landed);
    * `scenario`: the spec's `Specs.Scenario` as it is now, nil when the
      spec has none (not landed, removed, gone);
    * `text`, `given`, `when`, `then`, `question`: what it says with the
      request's change (for `:removed`: what is removed);
    * `was`: what the spec's scenario said when the row last met it
      (`%{"text", "given", "when", "then", "question", "feature"}`), nil
      for `:unchanged` and for an added row that has not landed;
    * `why`, `note`: the row's;
    * `tests`: the tests that prove it, each `%{id, name, pipeline_id,
      pipeline, enabled, outcome, why}` (`why` it could not run, in words, nil
      for one that did; a test that is gone has a nil `name`):
      the row's, and for a scenario the spec has, the ones linked there;
    * `proof`: `Specs.Proof.state/2` of the question and those tests; nil
      for `:removed`;
    * `landed_build`: the build that wrote the row into the spec, nil
      while it is still to be written;
    * `standing`: `proof`, or, for a row the rule on tests is about, where
      it is by that rule (`TestAgreements.judge/3`, which adds `agreement`,
      `changed`, `reworded?` and `seen`);
    * `stale?`: the spec's scenario was changed since `was`, or is gone
      though the row rewords it (what a build then does:
      `Specs.ScenarioChange`).
  """
  @type entry :: map()

  @typedoc """
  `view/2`: `spec` (`%{id, name}` or nil), `features` in the spec's order
  with the ones the request adds after them (`new?: true`) and, last, the
  rows not placed yet under `name: nil`, each `%{name, new?, scenarios:
  [entry]}`, and `totals`: `changed` (every row), `added`, `reworded`,
  `removed`, `pending` (rows a build would still write), `landed`,
  `unplaced`, `proven`, and `states`, how many of the added and reworded
  rows are in each proof state (`Specs.Proof.states/0`), and `standings`,
  the same of `standing`, which `proven` counts by.
  """
  @type view :: %{spec: map() | nil, features: [map()], totals: map()}

  # ── reading ────────────────────────────────────────────────────────

  @doc "Every test the request's scenario changes name, once each."
  @spec test_ids(Intake.t()) :: [String.t()]
  def test_ids(%Intake{scenario_changes: rows}),
    do: rows |> List.wrap() |> Enum.flat_map(&List.wrap(&1["test_ids"])) |> Enum.uniq()

  @doc """
  What building the request would still write to the spec's scenarios:
  the sentences of the rows that have not landed, by kind, and how many
  there are (`pending`) of how many rows in all (`total`). Reads nothing.
  """
  @spec summary(Intake.t()) :: %{
          added: [String.t()],
          reworded: [String.t()],
          removed: [String.t()],
          pending: non_neg_integer(),
          total: non_neg_integer()
        }
  def summary(%Intake{scenario_changes: rows}) do
    rows = List.wrap(rows)
    pending = Enum.reject(rows, &ScenarioRows.landed?/1)
    texts = fn kind -> for %{"kind" => ^kind, "text" => text} <- pending, do: text end

    %{
      added: texts.("added"),
      reworded: texts.("reworded"),
      removed: texts.("removed"),
      pending: length(pending),
      total: length(rows)
    }
  end

  @doc """
  The request's scenario changes over its spec as the spec is now (see
  `t:view/0`), the spec read as `actor`. For a request without a spec (or
  whose spec is gone): only its own rows, under their feature names in
  the order they first appear.
  """
  @spec view(Intake.t(), term()) :: {:ok, view()} | {:error, term()}
  def view(%Intake{} = request, actor) do
    rows = List.wrap(request.scenario_changes)

    with {:ok, spec} <- spec_view(request, actor),
         tests = Built.tests_by_id(request.tenant_id, test_ids(request)),
         {:ok, features, _read} <- judge(features(spec, rows, tests), request) do
      entries = Enum.flat_map(features, & &1.scenarios)

      {:ok,
       %{
         spec: spec && %{id: spec.spec.id, name: spec.spec.name},
         features: features,
         totals: totals(rows, Enum.reject(entries, &(&1.kind == :unchanged)))
       }}
    end
    |> logged("read the scenario changes", request)
  end

  @doc """
  The rows a build must find proven (`TestAgreements.row?/1`), as entries of
  `view/2` judged by the rule whether or not the request is under it, and
  the tests they were judged by. Read as the system: what is proven does
  not depend on who asks.
  """
  @spec judged(Intake.t()) :: {:ok, [entry()], map()} | {:error, term()}
  def judged(%Intake{} = request) do
    with {:ok, spec} <- spec_view(request, Alternera.SystemActor.new()),
         tests = Built.tests_by_id(request.tenant_id, test_ids(request)),
         features = features(spec, List.wrap(request.scenario_changes), tests),
         {:ok, features, read} <- judge(features, %{request | tests_first: true}) do
      {:ok, for(%{scenarios: entries} <- features, %{agreement: _} = e <- entries, do: e), read}
    end
    |> logged("judge the scenario changes", request)
  end

  # Every entry with its `standing`: by the rule for one it is about, else
  # its proof alone.
  defp judge(features, request) do
    about? = &(&1.kind in [:added, :reworded] and &1.landed_build == nil)

    ids =
      if TestAgreements.applies?(request),
        do: for(%{scenarios: all} <- features, e <- all, about?.(e), t <- e.tests, do: t.id),
        else: []

    with {:ok, read} <- TestAgreements.read_tests(request.tenant_id, ids) do
      judged =
        for feature <- features do
          scenarios =
            for entry <- feature.scenarios do
              if TestAgreements.applies?(request) and about?.(entry),
                do: TestAgreements.judge(entry, request, read),
                else: Map.put(entry, :standing, entry.proof)
            end

          %{feature | scenarios: scenarios}
        end

      {:ok, judged, read}
    end
  end

  defp totals(rows, changed) do
    proofs = for %{proof: proof} <- changed, proof != nil, do: proof
    standings = for %{standing: standing} <- changed, standing != nil, do: standing
    count = fn kind -> Enum.count(rows, &(&1["kind"] == kind)) end
    landed = Enum.count(rows, &ScenarioRows.landed?/1)

    %{
      changed: length(rows),
      added: count.("added"),
      reworded: count.("reworded"),
      removed: count.("removed"),
      pending: length(rows) - landed,
      landed: landed,
      unplaced: LandInSpec.unplaced(rows),
      proven: Enum.count(standings, &TestAgreements.proven?/1),
      states: Proof.counts(proofs),
      standings: Enum.frequencies(standings)
    }
  end

  # The spec's features with their scenarios, each scenario under the
  # request's change of it; then the rows the spec has no scenario for.
  defp features(spec, rows, tests) do
    by_scenario = for %{"scenario_id" => id} = row <- rows, into: %{}, do: {id, row}
    held = if spec, do: spec.features, else: []
    names = Enum.map(held, & &1.name)

    scenario_ids =
      for feature <- held, %{scenario: scenario} <- feature.scenarios, do: scenario.id

    # Where each row with a scenario of the spec is drawn: a reworded
    # scenario under the feature the row moves it to.
    {moved, in_place} =
      held
      |> Enum.flat_map(fn feature ->
        for item <- feature.scenarios do
          row = Map.get(by_scenario, item.scenario.id)
          {place(row, feature.name, names), entry(item, row, tests)}
        end
      end)
      |> Enum.split_with(fn {name, entry} -> name != entry.scenario.feature end)

    loose =
      for row <- rows, row["scenario_id"] not in scenario_ids do
        {place(row, get_in(row, ["was", "feature"]), names), loose_entry(row, tests)}
      end

    listed(in_place ++ moved ++ loose, names)
  end

  # The placed entries as the view's features: the spec's in its order,
  # then the ones only the request names, then what is not placed.
  defp listed(placed, names) do
    new = for {name, _entry} <- placed, name != nil, name not in names, uniq: true, do: name

    listed =
      for {name, new?} <- Enum.map(names, &{&1, false}) ++ Enum.map(new, &{&1, true}) do
        %{name: name, new?: new?, scenarios: for({^name, entry} <- placed, do: entry)}
      end

    case for({nil, entry} <- placed, do: entry) do
      [] -> listed
      unplaced -> listed ++ [%{name: nil, new?: false, scenarios: unplaced}]
    end
  end

  # The feature a row is drawn under: its own, in the spec's spelling,
  # else where its scenario is (or was).
  defp place(nil, feature, _names), do: feature
  defp place(%{"kind" => "removed"}, feature, _names), do: feature

  defp place(row, feature, names) do
    case row["feature"] do
      nil ->
        feature

      name ->
        # A row that landed, or that does not move its scenario, is
        # drawn where the scenario is now.
        if (ScenarioRows.landed?(row) or not ScenarioRows.moved?(row)) and feature != nil,
          do: feature,
          else: Enum.find(names, name, &(String.downcase(&1) == String.downcase(name)))
    end
  end

  defp entry(%{scenario: scenario} = item, nil, _tests) do
    %{
      kind: :unchanged,
      id: nil,
      scenario_id: scenario.id,
      scenario: scenario,
      text: scenario.text,
      given: scenario.given,
      when: scenario.when,
      then: scenario.then,
      question: scenario.question,
      was: nil,
      why: nil,
      note: nil,
      tests: Enum.map(item.tests, &spec_test/1),
      proof: item.proof,
      landed_build: nil,
      stale?: false
    }
  end

  defp entry(%{scenario: scenario} = item, row, tests) do
    linked = Enum.map(item.tests, &spec_test/1)
    own = row_tests(row, tests)

    row
    |> row_entry(Enum.uniq_by(linked ++ own, & &1.id))
    |> Map.merge(%{
      scenario: scenario,
      stale?: not ScenarioRows.landed?(row) and ScenarioRows.changed_since?(row, scenario)
    })
  end

  # A row the spec has no scenario for: an added one that has not landed,
  # a removed one that has, or one whose scenario is gone from the spec.
  defp loose_entry(row, tests) do
    gone? = row["scenario_id"] != nil and not ScenarioRows.landed?(row)

    row
    |> row_entry(row_tests(row, tests))
    |> Map.merge(%{scenario: nil, stale?: gone? and row["kind"] != "removed"})
  end

  defp row_entry(row, tests) do
    said = ScenarioRows.said(row)
    kind = String.to_existing_atom(row["kind"])

    %{
      kind: kind,
      id: row["id"],
      scenario_id: row["scenario_id"],
      text: said["text"],
      given: said["given"],
      when: said["when"],
      then: said["then"],
      question: said["question"],
      was: row["was"],
      why: row["why"],
      note: row["note"],
      tests: if(kind == :removed, do: [], else: tests),
      proof: if(kind == :removed, do: nil, else: Proof.state(said["question"], tests)),
      landed_build: row["landed_build"]
    }
  end

  defp row_tests(row, tests) do
    for id <- List.wrap(row["test_ids"]) do
      Map.get(tests, id) ||
        %{
          id: id,
          name: nil,
          pipeline_id: nil,
          pipeline: nil,
          enabled: false,
          outcome: nil,
          why: nil
        }
    end
  end

  defp spec_test(test) do
    %{
      id: to_string(test.id),
      name: test.name,
      pipeline_id: to_string(test.pipeline_id),
      pipeline: test.pipeline,
      enabled: test.enabled,
      outcome: test.outcome,
      why: test.why
    }
  end

  # The spec as `Specs.Library.get/3` gives it; nil for a request without
  # one, or whose spec is gone.
  defp spec_view(%Intake{spec_id: nil}, _actor), do: {:ok, nil}

  defp spec_view(%Intake{} = request, actor),
    do: Library.get(request.tenant_id, actor, request.spec_id)

  # ── writing ────────────────────────────────────────────────────────

  @doc """
  Adds a scenario to the request: `text`, and `feature` (left out: not
  placed yet; it may be one the spec does not have), `given`, `when`,
  `then`, `question`, `why`, `test_ids` and `note` when there are any,
  under atom or string keys. It goes last.
  """
  @spec add(Intake.t(), term(), map()) :: {:ok, Intake.t()} | {:error, term()}
  def add(%Intake{} = request, actor, attrs),
    do: change(request, actor, "add a scenario", &added(&1, &2, keyed(attrs)))

  @doc """
  Rewords the spec's scenario `scenario_id`: the keys of `attrs` among
  `text`, `given`, `when`, `then`, `question` and `feature` (another
  feature moves it) replace what it says, the others stay; `why`,
  `test_ids` and `note` as in `add/3`. What the scenario says now is kept
  as the row's `"was"`. A scenario the request already rewords is
  reworded further; one it marked removed is refused.
  """
  @spec reword(Intake.t(), term(), String.t(), map()) :: {:ok, Intake.t()} | {:error, term()}
  def reword(%Intake{} = request, actor, scenario_id, attrs),
    do: change(request, actor, "reword a scenario", &reworded(&1, &2, scenario_id, keyed(attrs)))

  @doc "Marks the spec's scenario `scenario_id` as removed by the request, with `why` when given."
  @spec remove(Intake.t(), term(), String.t(), map()) :: {:ok, Intake.t()} | {:error, term()}
  def remove(%Intake{} = request, actor, scenario_id, attrs \\ %{}),
    do: change(request, actor, "remove a scenario", &removed(&1, &2, scenario_id, keyed(attrs)))

  @doc """
  Changes the row `row_id`: the keys of `attrs` (as in `add/3`) replace
  the row's, the others stay. A removed row takes only `why`.
  """
  @spec update(Intake.t(), term(), String.t(), map()) :: {:ok, Intake.t()} | {:error, term()}
  def update(%Intake{} = request, actor, row_id, attrs),
    do: change(request, actor, "change a scenario change", &updated(&1, &2, row_id, keyed(attrs)))

  @doc """
  Takes the row `row_id` off the request: the request no longer changes
  that scenario. What an earlier build wrote into the spec stays there.
  """
  @spec drop(Intake.t(), term(), String.t()) :: {:ok, Intake.t()} | {:error, term()}
  def drop(%Intake{} = request, actor, row_id),
    do: change(request, actor, "drop a scenario change", &dropped(&1, &2, row_id))

  @doc """
  Sets what proves the row `row_id`: `test_ids` (tests of the pipelines
  linked to the request) and `note`, each when given.
  """
  @spec set_proof(Intake.t(), term(), String.t(), map()) :: {:ok, Intake.t()} | {:error, term()}
  def set_proof(%Intake{} = request, actor, row_id, attrs) do
    proof = attrs |> keyed() |> Map.take(@proof)
    change(request, actor, "set a scenario's proof", &updated(&1, &2, row_id, proof))
  end

  @doc """
  Several changes in one write, in order, each a map under atom or string
  keys:

    * `%{id:, drop: true}`: `drop/3`;
    * `%{id:, ...}`: `update/4` of that row;
    * `%{kind: "reworded", scenario:, ...}`: `reword/4`;
    * `%{kind: "removed", scenario:, why:}`: `remove/4`;
    * anything else: `add/3`.

  `tests` is read as `test_ids` and `scenario` as `scenario_id`. Nothing
  is written when one of them is refused.
  """
  @spec put_all(Intake.t(), term(), [map()]) :: {:ok, Intake.t()} | {:error, term()}
  def put_all(%Intake{} = request, actor, items) when is_list(items) do
    change(request, actor, "change the scenarios", fn rows, context ->
      Enum.reduce_while(items, {:ok, rows}, fn item, {:ok, rows} ->
        case put_one(rows, context, keyed(item)) do
          {:ok, rows} -> {:cont, {:ok, rows}}
          {:error, message} -> {:halt, {:error, message}}
        end
      end)
    end)
  end

  defp put_one(rows, context, %{"id" => id} = item) when is_binary(id) and id != "" do
    if item["drop"] in [true, "true"],
      do: dropped(rows, context, id),
      else: updated(rows, context, id, item)
  end

  defp put_one(rows, context, %{"kind" => "reworded"} = item),
    do: reworded(rows, context, item["scenario_id"], item)

  defp put_one(rows, context, %{"kind" => "removed"} = item),
    do: removed(rows, context, item["scenario_id"], item)

  defp put_one(_rows, _context, %{"scenario_id" => id}) when is_binary(id) and id != "",
    do: {:error, "Say what happens to scenario #{id}: kind reworded or removed."}

  defp put_one(rows, context, item), do: added(rows, context, item)

  @doc "An error of this module as a sentence for a person or the assistant."
  @spec error_message(term()) :: String.t()
  def error_message(message) when is_binary(message), do: message
  def error_message(:not_found), do: "The spec this request changes is gone."
  def error_message(error), do: ErrorMessage.human(error)

  # ── the list, changed ──────────────────────────────────────────────

  defp added(rows, context, attrs) do
    row = attrs |> Map.take(@said ++ @proof ++ ["why"]) |> Map.put("kind", "added")

    with :ok <- allowed(context, row["test_ids"], []), do: {:ok, rows ++ [row]}
  end

  defp reworded(rows, context, scenario_id, attrs) do
    with {:ok, scenario} <- scenario(context, scenario_id) do
      now = ScenarioRows.said_by(scenario)

      case Enum.find(rows, &(&1["scenario_id"] == scenario.id)) do
        nil ->
          put_reword(rows, context, %{"scenario_id" => scenario.id}, now, now, attrs)

        %{"kind" => "removed"} = row ->
          if ScenarioRows.landed?(row),
            do: put_reword(rows, context, row, now, now, attrs),
            else: {:error, "The request removes this scenario: drop that change first."}

        row ->
          if ScenarioRows.landed?(row),
            do: put_reword(rows, context, row, now, now, attrs),
            else: put_reword(rows, context, row, row["was"] || now, ScenarioRows.said(row), attrs)
      end
    end
  end

  # `held` is the row before (or only its scenario), `was` what the spec's
  # scenario said when the row met it, `said` what the row says before
  # `attrs` are laid over it.
  defp put_reword(rows, context, held, was, said, attrs) do
    row =
      held
      |> Map.take(["id", "scenario_id", "why" | @proof])
      |> Map.merge(said)
      |> Map.merge(Map.take(attrs, @said ++ @proof ++ ["why"]))
      |> Map.merge(%{"kind" => "reworded", "was" => was})

    if ScenarioRows.said(row) == ScenarioRows.said(was) do
      {:error, "The scenario already says this: nothing is reworded."}
    else
      with :ok <- allowed(context, row["test_ids"], held["test_ids"]),
           do: {:ok, put_row(rows, row)}
    end
  end

  defp removed(rows, context, scenario_id, attrs) do
    with {:ok, scenario} <- scenario(context, scenario_id) do
      now = ScenarioRows.said_by(scenario)
      held = Enum.find(rows, &(&1["scenario_id"] == scenario.id))

      if held && held["kind"] == "removed" && not ScenarioRows.landed?(held) do
        {:error, "The request already removes this scenario."}
      else
        row =
          (held || %{})
          |> Map.take(["id", "why"])
          |> Map.merge(Map.take(attrs, ["why"]))
          |> Map.merge(%{
            "kind" => "removed",
            "scenario_id" => scenario.id,
            "text" => now["text"],
            "feature" => now["feature"],
            "was" => now
          })

        {:ok, put_row(rows, row)}
      end
    end
  end

  defp updated(rows, context, row_id, attrs) do
    case Enum.find(rows, &(&1["id"] == row_id)) do
      nil ->
        {:error, "The request has no such scenario change."}

      %{"kind" => "removed"} = row ->
        {:ok, put_row(rows, Map.merge(row, Map.take(attrs, ["why"])))}

      row ->
        changed = Map.merge(row, Map.take(attrs, @said ++ @proof ++ ["why"]))

        if undone?(row, changed) do
          {:error,
           "The scenario would say what the spec's already says: drop the change instead."}
        else
          with :ok <- allowed(context, changed["test_ids"], row["test_ids"]),
               do: {:ok, put_row(rows, changed)}
        end
    end
  end

  # A reword that is put back to what the spec's scenario said.
  defp undone?(row, changed) do
    row["kind"] == "reworded" and is_map(row["was"]) and not ScenarioRows.landed?(row) and
      ScenarioRows.said(changed) == ScenarioRows.said(row["was"])
  end

  defp dropped(rows, _context, row_id) do
    if Enum.any?(rows, &(&1["id"] == row_id)),
      do: {:ok, Enum.reject(rows, &(&1["id"] == row_id))},
      else: {:error, "The request has no such scenario change."}
  end

  # A row in the place of the one with its id, or last.
  defp put_row(rows, %{"id" => id} = row) when is_binary(id) do
    if Enum.any?(rows, &(&1["id"] == id)),
      do: Enum.map(rows, &if(&1["id"] == id, do: row, else: &1)),
      else: rows ++ [row]
  end

  defp put_row(rows, row), do: rows ++ [row]

  defp scenario(%{scenarios: nil}, _id),
    do: {:error, "The request names no spec: it can only add scenarios."}

  defp scenario(%{scenarios: scenarios}, id) do
    case is_binary(id) && Map.get(scenarios, id) do
      %{} = scenario -> {:ok, scenario}
      _none -> {:error, "This is not a scenario of the spec the request changes."}
    end
  end

  # Tests new to a row are tests of the pipelines linked to the request.
  defp allowed(context, ids, held) do
    new = Enum.uniq(List.wrap(ids)) -- List.wrap(held)

    cond do
      new == [] ->
        :ok

      bad = Enum.find(new, &(not is_binary(&1) or Ecto.UUID.cast(&1) == :error)) ->
        {:error, "#{inspect(bad)} is not a test id."}

      bad = Enum.find(new, &(&1 not in context.tests.())) ->
        {:error,
         "#{bad} is not a test of a pipeline linked to this request: link the pipeline first."}

      true ->
        :ok
    end
  end

  # ── the write ──────────────────────────────────────────────────────

  # Reads what the change goes by, works out the new list with `fun` and
  # writes it.
  defp change(request, actor, what, fun) do
    with {:ok, context} <- context(request, actor),
         {:ok, rows} <- fun.(List.wrap(request.scenario_changes), context),
         {:ok, rows} <- ScenarioRows.normalize(rows, request.scenario_changes) do
      save(request, actor, rows)
    end
    |> logged(what, request)
  end

  defp context(request, actor) do
    with {:ok, spec} <- spec_view(request, actor) do
      scenarios =
        if spec do
          for feature <- spec.features, %{scenario: scenario} <- feature.scenarios, into: %{} do
            {scenario.id, scenario}
          end
        end

      {:ok, %{scenarios: scenarios, tests: fn -> choice_ids(request) end}}
    end
  end

  defp choice_ids(%Intake{links: links} = request) when is_list(links),
    do: Built.choice_ids(request, Submissions.resolve_links(request))

  defp choice_ids(%Intake{} = request) do
    case Ash.load(request, :links, authorize?: false, tenant: request.tenant_id) do
      {:ok, loaded} ->
        choice_ids(loaded)

      {:error, error} ->
        Logger.error("Intakes: failed to read the links of #{request.id}: #{inspect(error)}")
        []
    end
  end

  defp save(request, actor, rows) do
    held = List.wrap(request.scenario_changes)

    cond do
      rows == held ->
        {:ok, request}

      content(rows) == content(held) ->
        Submissions.plan(request, actor, %{scenario_changes: rows})

      (request.version || 0) >= 1 ->
        with {:ok, %{intake: saved}} <-
               Versions.write(request, actor, %{"_scenario_changes" => rows}),
             do: {:ok, saved}

      true ->
        Ash.update(request, %{scenario_changes: rows},
          action: :edit,
          actor: actor,
          tenant: request.tenant_id
        )
    end
  end

  defp content(rows), do: Enum.map(rows, &Map.drop(&1, @not_content))

  # Attributes under string keys, with the names a tool gives them.
  defp keyed(attrs) when is_map(attrs) do
    attrs = Map.new(attrs, fn {key, value} -> {to_string(key), value} end)

    attrs
    |> rename("tests", "test_ids")
    |> rename("scenario", "scenario_id")
  end

  defp keyed(_other), do: %{}

  defp rename(attrs, from, to) do
    case Map.pop(attrs, from) do
      {nil, attrs} -> attrs
      {value, attrs} -> Map.put_new(attrs, to, value)
    end
  end

  defp logged({:error, error} = result, what, request) do
    message = "Intakes: could not #{what} of request #{request.id}: #{inspect(error)}"

    if is_binary(error) or is_struct(error, Ash.Error.Invalid) or
         is_struct(error, Ash.Error.Forbidden),
       do: Logger.warning(message),
       else: Logger.error(message)

    result
  end

  defp logged(result, _what, _request), do: result
end
