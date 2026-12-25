defmodule Alternera.ExportImport.SpecRecords do
  @moduledoc """
  The tenant's specs (`Alternera.Specs`) in an export, format version 29:
  each spec under `specs/<name>.yaml`.

  ## The document

  A spec carries its `name`, `summary`, `version` and `headings` in order;
  its `scenarios`, each with its `heading`, `position` under it (from 0),
  `text`, `given`, `when`, `then`, `question` and `added_in_version`; its
  `links`; and its landscape, `flows` and `data_rows`, as a request's
  travel (`ExportImport.FlowDocs`): a flow names its systems by key and
  the pipeline that runs it by name (`pipeline`). No id travels.

  What a spec points at travels as the other kinds name it: a system by
  its `key` (with its `name`, for the reader), a pipeline and an API
  definition by `name`; a system's link carries its `role`. A link whose
  object is gone is written with the name it had when linked and nothing
  else. A scenario's `tests` name each pipeline test that proves it by
  its `pipeline` and the `test`'s name.

  A value the spec does not have is left out of the document, and an
  import under an update mode reads a key that is left out as cleared.

  ## The import

  It runs last, after the systems, API definitions, pipelines and their
  tests it may name. A spec is matched by its name, whatever its case, a
  scenario by its text within its spec.

    * Create only writes the specs the tenant lacks and leaves the others
      as they are.
    * Update existing also brings a spec the tenant has up to the file:
      its name's spelling, summary, version and headings (the file's
      first, the tenant's other headings after them), each scenario of
      the file (changed in place, or added), its links (added, a
      system's role set or cleared), its scenarios' tests (added) and
      its flows and data rows (one of the file replaces the spec's of
      that name, a flow by its `name` and a data row by its `what`, and
      keeps its id; the others are added last). Nothing is removed.
    * Overwrite all also removes what the file does not list: the spec's
      other headings, scenarios, links, flows, data rows and its
      scenarios' other tests.

  A link whose system, pipeline or API definition is in neither the
  tenant nor the file is left out with a warning that names it, and so is
  a test whose pipeline is not there, is not linked by the spec, or has
  no test of that name; the spec is still written. A link of the tenant
  whose object is gone is kept when the file names it too. A flow that
  names a system the spec does not link once it is written is left out
  with a warning too (the spec refuses such a flow), and one whose
  pipeline is not there is written as planned, with a warning.

  The specs are written as the importing actor under the resources'
  policies, so each change is kept as a version in their name; an import
  the proxy runs itself (no actor) writes as the system actor. Writing a
  spec needs the tenant admin or the developer role, as
  `Specs.Library` does: for anyone else every spec of the file is skipped
  with one warning, in the preview and in the apply alike.

  `version` and a stored scenario's `added_in_version` have no action
  that accepts them (a release sets them), so they are forced onto the
  action's changeset here.

  ## Proof across a pipeline import

  An import that writes a pipeline replaces its tests
  (`Testing.PipelineTests.import_tests/6`), and a scenario's link to a
  test goes with the test. `proofs/1` reads, before the pipelines are
  written, which test proves which scenario by pipeline and test name,
  and `restore_proofs/2` links the tests of those names again afterwards:
  a scenario keeps its proof whether or not the file carries its spec.
  """

  require Logger

  alias Alternera.Accounts.EffectiveRole
  alias Alternera.ErrorMessage
  alias Alternera.ExportImport.FlowDocs
  alias Alternera.ExportImport.Format
  alias Alternera.Landscape.ExternalSystem
  alias Alternera.Landscape.FlowRows
  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Repo
  alias Alternera.Specs.Link
  alias Alternera.Specs.Scenario
  alias Alternera.Specs.ScenarioTest
  alias Alternera.Specs.Spec
  alias Alternera.SystemActor
  alias Alternera.Testing.PipelineTest

  @groups [:specs]
  @empty_group %{
    created: 0,
    updated: 0,
    unchanged: 0,
    skipped: 0,
    failed: 0,
    errors: [],
    warnings: []
  }
  @roles [:tenant_admin, :developer]
  @role_warning "the specs are left out: writing them needs the tenant admin or developer role"
  @kinds %{"system" => :system, "pipeline" => :pipeline, "api_definition" => :api_definition}
  @words %{system: "system", pipeline: "pipeline", api_definition: "API definition"}
  @parts [:text, :given, :when, :then, :question]

  @doc "The groups, in the order an import writes them; each is its archive directory."
  @spec groups() :: [atom()]
  def groups, do: @groups

  @doc "The archive entry name of a document."
  @spec entry_name(atom(), map()) :: String.t()
  def entry_name(_group, doc), do: to_string(doc["name"])

  # ---- Export ------------------------------------------------------------------

  @doc """
  `{:ok, %{specs: [doc]}}` of the tenant, by name, read without a policy
  as the other record modules read, or `{:error, message}` (logged).
  `only: ids` (the Export page's ticked specs) keeps those specs.
  """
  @spec export(String.t(), keyword()) :: {:ok, %{specs: [map()]}} | {:error, String.t()}
  def export(tenant_id, opts \\ []) do
    with {:ok, state} <- state(tenant_id) do
      only = Keyword.get(opts, :only)

      docs =
        for entry <- state.specs,
            only == nil or entry.spec.id in only,
            do: spec_doc(entry, state)

      {:ok, %{specs: docs}}
    end
  end

  @doc "A spec's document (`export/2`) as a file of its own, which names its kind."
  @spec document(map()) :: map()
  def document(doc) do
    Map.merge(doc, %{"format_version" => Format.current_version(), "resource_type" => "spec"})
  end

  defp spec_doc(%{spec: spec} = entry, state) do
    compact(%{
      "name" => spec.name,
      "summary" => spec.summary,
      "version" => spec.version,
      "headings" => spec.headings,
      "scenarios" =>
        entry.scenarios
        |> in_heading_order(spec.headings)
        |> Enum.map(&scenario_doc(&1, state)),
      "links" => Enum.map(entry.links, &link_doc(&1, state)),
      "flows" =>
        spec.flows |> FlowDocs.keyed(flow_keys(state)) |> Enum.map(&Map.delete(&1, "id")),
      "data_rows" => Enum.map(spec.data_rows, &Map.delete(&1, "id"))
    })
  end

  # A system's id to its key and a pipeline's id to its name: how a flow
  # names them in a document.
  defp flow_keys(state) do
    state.systems.by_id
    |> Map.new(fn {id, system} -> {id, system.key} end)
    |> Map.put(:pipelines, state.pipelines.by_id)
  end

  # As the spec reads: by heading, then by place (the sort is stable).
  defp in_heading_order(scenarios, headings) do
    Enum.sort_by(scenarios, fn scenario ->
      Enum.find_index(headings, &(&1 == scenario.heading)) || length(headings)
    end)
  end

  defp scenario_doc(scenario, state) do
    tests =
      for %{pipeline_id: pipeline_id, name: name} <- scenario.tests,
          pipeline = Map.get(state.pipelines.by_id, pipeline_id),
          do: %{"pipeline" => pipeline, "test" => name}

    compact(%{
      "heading" => scenario.heading,
      "position" => scenario.position,
      "text" => scenario.text,
      "given" => scenario.given,
      "when" => scenario.when,
      "then" => scenario.then,
      "question" => scenario.question,
      "added_in_version" => scenario.added_in_version,
      "tests" => tests |> Enum.uniq() |> Enum.sort_by(&{&1["pipeline"], &1["test"]})
    })
  end

  defp link_doc(%{kind: :system} = link, state) do
    case Map.get(state.systems.by_id, link.target_id) do
      nil ->
        compact(%{"kind" => "system", "name" => link.target_name, "role" => link.role})

      system ->
        compact(%{
          "kind" => "system",
          "key" => system.key,
          "name" => system.name,
          "role" => link.role
        })
    end
  end

  defp link_doc(link, state) do
    names = if link.kind == :pipeline, do: state.pipelines.by_id, else: state.apis.by_id
    %{"kind" => to_string(link.kind), "name" => Map.get(names, link.target_id, link.target_name)}
  end

  defp compact(doc), do: doc |> Enum.reject(fn {_k, v} -> v in [nil, []] end) |> Map.new()

  # ---- What the tenant has -----------------------------------------------------

  defp read(query, tenant_id, what) do
    case Ash.read(query, tenant: tenant_id, authorize?: false) do
      {:ok, records} ->
        {:ok, records}

      {:error, error} ->
        Logger.error(
          "Spec records: failed to read the #{what} of #{tenant_id}: #{inspect(error)}"
        )

        {:error, "the #{what} could not be read"}
    end
  end

  # The tenant's specs, each with its scenarios in order (each with the
  # tests that prove it, by pipeline and name) and its links; and what a
  # spec may point at: the systems by key, the pipelines and the API
  # definitions by name, the pipelines' tests by name.
  defp state(tenant_id) do
    with {:ok, specs} <- read(Ash.Query.sort(Spec, name: :asc, id: :asc), tenant_id, "specs"),
         {:ok, scenarios} <-
           read(
             Ash.Query.sort(Scenario, position: :asc, inserted_at: :asc, id: :asc),
             tenant_id,
             "scenarios"
           ),
         {:ok, links} <-
           read(Ash.Query.sort(Link, inserted_at: :asc, id: :asc), tenant_id, "spec links"),
         {:ok, pairs} <- read(ScenarioTest, tenant_id, "scenarios' tests"),
         {:ok, tests} <- tests(tenant_id),
         {:ok, systems} <-
           read(Ash.Query.select(ExternalSystem, [:id, :key, :name]), tenant_id, "systems"),
         {:ok, pipelines} <-
           read(
             Pipeline |> Ash.Query.select([:id, :name]) |> Ash.Query.sort(id: :asc),
             tenant_id,
             "pipelines"
           ),
         {:ok, apis} <-
           read(Ash.Query.select(ApiDefinition, [:id, :name]), tenant_id, "API definitions") do
      tests_by_id = Map.new(tests, &{&1.id, &1})

      proofs =
        Enum.group_by(pairs, & &1.scenario_id, fn pair ->
          case Map.get(tests_by_id, pair.pipeline_test_id) do
            nil -> nil
            test -> %{pair: pair, pipeline_id: test.pipeline_id, name: test.name}
          end
        end)

      scenarios =
        scenarios
        |> Enum.map(fn scenario ->
          Map.put(scenario, :tests, proofs |> Map.get(scenario.id, []) |> Enum.filter(& &1))
        end)
        |> Enum.group_by(& &1.spec_id)

      links = Enum.group_by(links, & &1.spec_id)

      specs =
        Enum.map(specs, fn spec ->
          %{
            spec: spec,
            scenarios: Map.get(scenarios, spec.id, []),
            links: Map.get(links, spec.id, [])
          }
        end)

      {:ok,
       %{
         specs: specs,
         by_name: Map.new(specs, &{String.downcase(&1.spec.name), &1}),
         systems: %{
           by_id: Map.new(systems, &{&1.id, &1}),
           by_key: Map.new(systems, &{&1.key, &1.id})
         },
         pipelines: %{
           by_id: Map.new(pipelines, &{&1.id, to_string(&1.name)}),
           # Pipeline names are not unique: the first by id is the one.
           by_name: Enum.reduce(pipelines, %{}, &Map.put_new(&2, to_string(&1.name), &1.id))
         },
         apis: %{
           by_id: Map.new(apis, &{&1.id, to_string(&1.name)}),
           by_name: Map.new(apis, &{to_string(&1.name), &1.id})
         },
         # Per pipeline, each test name with the first test of that name.
         tests:
           Enum.reduce(tests, %{}, fn test, acc ->
             Map.update(
               acc,
               test.pipeline_id,
               %{test.name => test.id},
               &Map.put_new(&1, test.name, test.id)
             )
           end)
       }}
    end
  end

  defp tests(tenant_id) do
    PipelineTest
    |> Ash.Query.select([:id, :name, :pipeline_id])
    |> Ash.Query.sort(inserted_at: :asc, id: :asc)
    |> read(tenant_id, "pipeline tests")
  end

  # ---- Proof across a pipeline import ------------------------------------------

  @doc """
  Which test proves which scenario in the tenant now, each `%{scenario_id,
  pipeline_id, name}` (the test by its pipeline and name): what
  `restore_proofs/2` links again once an import has replaced the tests.
  Empty when the tenant has none, or when they could not be read (logged).
  """
  @spec proofs(String.t()) :: [
          %{scenario_id: String.t(), pipeline_id: String.t(), name: String.t()}
        ]
  def proofs(tenant_id) do
    with {:ok, [_ | _] = pairs} <- read(ScenarioTest, tenant_id, "scenarios' tests"),
         {:ok, tests} <- tests(tenant_id) do
      tests = Map.new(tests, &{&1.id, &1})

      for pair <- pairs,
          test = Map.get(tests, pair.pipeline_test_id),
          do: %{scenario_id: pair.scenario_id, pipeline_id: test.pipeline_id, name: test.name}
    else
      # A failed read is logged by `read/3`.
      _none -> []
    end
  end

  @doc """
  Links again each test of `proofs` (`proofs/1`) that no longer proves
  its scenario: the pipeline's test of that name today. One whose
  scenario, pipeline link or test is gone is left as it is. A link that
  cannot be written is logged and the others go on.
  """
  @spec restore_proofs([map()], String.t()) :: :ok
  def restore_proofs([], _tenant_id), do: :ok

  def restore_proofs(proofs, tenant_id) do
    with {:ok, pairs} <- read(ScenarioTest, tenant_id, "scenarios' tests"),
         {:ok, tests} <- tests(tenant_id),
         {:ok, scenarios} <- read(Ash.Query.select(Scenario, [:id]), tenant_id, "scenarios") do
      by_id = Map.new(tests, &{&1.id, &1})
      scenarios = MapSet.new(scenarios, & &1.id)

      have =
        for pair <- pairs,
            test = Map.get(by_id, pair.pipeline_test_id),
            into: MapSet.new(),
            do: {pair.scenario_id, test.pipeline_id, test.name}

      first =
        Enum.reduce(tests, %{}, &Map.put_new(&2, {&1.pipeline_id, &1.name}, &1.id))

      for proof <- Enum.uniq(proofs),
          MapSet.member?(scenarios, proof.scenario_id),
          not MapSet.member?(have, {proof.scenario_id, proof.pipeline_id, proof.name}),
          test_id = Map.get(first, {proof.pipeline_id, proof.name}) do
        restore_proof(proof, test_id, tenant_id)
      end
    end

    :ok
  end

  defp restore_proof(proof, test_id, tenant_id) do
    attrs = %{scenario_id: proof.scenario_id, pipeline_test_id: test_id}

    case Ash.create(ScenarioTest, attrs, tenant: tenant_id, authorize?: false) do
      {:ok, _pair} ->
        :ok

      {:error, error} ->
        Logger.warning(
          "Import: test #{inspect(proof.name)} of pipeline #{proof.pipeline_id} was not linked " <>
            "to scenario #{proof.scenario_id} again in #{tenant_id}: #{inspect(error)}"
        )
    end
  end

  # ---- Preview -----------------------------------------------------------------

  @doc """
  What importing `specs` would do: `{summary, changes, warnings}`.

  `file` is what the import writes before the specs, which counts as
  found: `:systems` (the documents, each with a `key`), `:api_definitions`
  (names) and `:pipelines` (the documents, each with its `name` and, when
  it carries them, its `tests`), with `:keep_tests` (`true` when the
  import keeps a pipeline's tests the file does not list: Update existing,
  and a release). A pipeline's tests are counted as the import leaves
  them.

  `opts`: `:mode` (default `:create_only`) and `:actor` (who imports; none
  is an import the proxy runs itself).
  """
  @spec preview([map()], String.t(), map(), keyword()) :: {map(), [map()], [String.t()]}
  def preview(specs, tenant_id, file, opts \\ [])
  def preview([], _tenant_id, _file, _opts), do: {%{}, [], []}

  def preview(specs, tenant_id, file, opts) do
    case context(tenant_id, file, opts) do
      {:ok, ctx} ->
        plan = plan_all(specs, ctx)

        changes =
          for {doc, {action, _}, _warnings} when action in [:create, :update] <- plan,
              do: %{
                resource_type: "spec",
                name: doc["name"],
                action: action,
                diff: %{},
                errors: []
              }

        warnings =
          role_warnings(ctx) ++
            for {doc, action, warnings} <- plan,
                text <- refusal(action) ++ warnings,
                do: "#{name(doc)}: #{text}"

        count = fn actions ->
          Enum.count(plan, fn {_doc, {action, _}, _w} -> action in actions end)
        end

        summary = %{
          specs: %{
            create: count.([:create]),
            update: count.([:update]),
            skip: count.([:unchanged, :refused, :skipped])
          }
        }

        {summary, changes, warnings}

      {:error, message} ->
        {%{}, [], [message]}
    end
  end

  defp refusal({:refused, reason}), do: [reason]
  defp refusal(_plan), do: []

  defp name(%{"name" => name}) when is_binary(name), do: "spec #{inspect(name)}"
  defp name(_doc), do: "a spec of the file"

  defp role_warnings(%{may?: true}), do: []
  defp role_warnings(_ctx), do: [@role_warning]

  # ---- Apply -------------------------------------------------------------------

  @doc """
  Writes the file's specs into `tenant_id`, counting into `results` under
  `:specs`, with its `warnings`. `opts` as `preview/4`. Each spec is
  written in a transaction of its own: one that fails is counted failed
  with its reason, and the others go on.
  """
  @spec apply(map(), [map()], String.t(), keyword()) :: map()
  def apply(results, specs, tenant_id, opts \\ [])
  def apply(results, [], _tenant_id, _opts), do: results

  def apply(results, specs, tenant_id, opts) do
    results = Map.merge(Map.new(@groups, &{&1, @empty_group}), results)

    case context(tenant_id, %{}, opts) do
      {:ok, ctx} ->
        results =
          Enum.reduce(role_warnings(ctx), results, fn text, acc ->
            Logger.warning("Import: #{text} (tenant #{tenant_id})")
            update_in(acc, [:specs, :warnings], &(&1 ++ [text]))
          end)

        specs |> plan_all(ctx) |> Enum.reduce(results, &apply_one(&1, &2, ctx))

      {:error, message} ->
        results
        |> update_in([:specs, :failed], &(&1 + length(specs)))
        |> update_in([:specs, :errors], &(&1 ++ [message]))
    end
  end

  defp apply_one({doc, {:create, changes}, warnings}, results, ctx),
    do: written(write(nil, changes, ctx), :created, doc, warnings, results)

  defp apply_one({doc, {:update, {existing, changes}}, warnings}, results, ctx),
    do: written(write(existing, changes, ctx), :updated, doc, warnings, results)

  defp apply_one({doc, {:unchanged, _id}, warnings}, results, _ctx),
    do: results |> count(:unchanged) |> warn(doc, warnings)

  defp apply_one({_doc, {:skipped, _why}, _warnings}, results, _ctx),
    do: count(results, :skipped)

  defp apply_one({doc, {:refused, reason}, _warnings}, results, _ctx),
    do: refuse(results, doc, reason)

  defp written({:ok, _spec}, counter, doc, warnings, results),
    do: results |> count(counter) |> warn(doc, warnings)

  defp written({:error, error}, _counter, doc, _warnings, results) do
    Logger.error("Import: could not write #{name(doc)}: #{inspect(error)}")
    refuse(results, doc, ErrorMessage.human(error))
  end

  defp count(results, counter), do: update_in(results, [:specs, counter], &(&1 + 1))

  defp warn(results, doc, warnings) do
    Enum.reduce(warnings, results, fn warning, acc ->
      text = "#{name(doc)}: #{warning}"
      Logger.warning("Import: #{text}")
      update_in(acc, [:specs, :warnings], &(&1 ++ [text]))
    end)
  end

  defp refuse(results, doc, reason) do
    results
    |> count(:failed)
    |> update_in([:specs, :errors], &(&1 ++ ["#{name(doc)}: #{reason}"]))
  end

  # ---- Context -----------------------------------------------------------------

  # What a plan is made against: the tenant's state, and what a spec may
  # point at once the import has written what comes before the specs.
  # Something only the file has stands as `{:new, name}`.
  defp context(tenant_id, file, opts) do
    with {:ok, state} <- state(tenant_id) do
      mode = Keyword.get(opts, :mode, :create_only)
      actor = Keyword.get(opts, :actor)
      {pipelines, tests} = pipelines_after(state, file, mode)

      in_file = fn found, names ->
        Enum.reduce(names, found, &Map.put_new(&2, &1, {:new, &1}))
      end

      {:ok,
       %{
         tenant_id: tenant_id,
         mode: mode,
         actor: actor || SystemActor.new(),
         may?: may?(actor, tenant_id),
         state: state,
         systems:
           in_file.(
             state.systems.by_key,
             for(%{"key" => key} <- Map.get(file, :systems, []), is_binary(key), do: key)
           ),
         apis:
           in_file.(
             state.apis.by_name,
             file |> Map.get(:api_definitions, []) |> Enum.filter(&is_binary/1)
           ),
         pipelines: pipelines,
         tests: tests
       }}
    end
  end

  # No actor is an import the proxy runs itself.
  defp may?(nil, _tenant_id), do: true
  defp may?(%{system: true}, _tenant_id), do: true
  defp may?(actor, tenant_id), do: EffectiveRole.one_of?(actor, tenant_id, @roles)

  # The pipelines by name and each one's test names as the import leaves
  # them. A pipeline of the file is the tenant's of that id, else of that
  # name (`Importer`'s own match): a new one brings its tests; one the
  # tenant has keeps its own under Create only, has the file's added when
  # the import keeps unlisted tests, and has exactly the file's otherwise.
  defp pipelines_after(state, file, mode) do
    names = state.pipelines.by_name
    tests = Map.new(state.tests, fn {id, by_name} -> {id, MapSet.new(Map.keys(by_name))} end)
    keep? = Map.get(file, :keep_tests, false)

    Enum.reduce(Map.get(file, :pipelines, []), {names, tests}, fn
      %{"name" => name} = doc, {names, tests} when is_binary(name) ->
        listed = file_tests(doc)

        case pipeline_here(doc, state) do
          nil ->
            key = {:new, name}
            {Map.put(names, name, key), Map.put(tests, key, listed || MapSet.new())}

          _id when mode == :create_only ->
            {names, tests}

          id ->
            old = Map.get(state.pipelines.by_id, id)
            names = if Map.get(names, old) == id, do: Map.delete(names, old), else: names
            {Map.put(names, name, id), tests_after(tests, id, listed, keep?)}
        end

      _not_a_pipeline, acc ->
        acc
    end)
  end

  defp pipeline_here(%{"name" => name} = doc, state) do
    id = doc["id"]

    if is_binary(id) and Map.has_key?(state.pipelines.by_id, id),
      do: id,
      else: Map.get(state.pipelines.by_name, name)
  end

  defp file_tests(%{"tests" => tests}) when is_list(tests),
    do: for(%{"name" => name} <- tests, is_binary(name), into: MapSet.new(), do: name)

  defp file_tests(_doc), do: nil

  defp tests_after(tests, _id, nil, _keep?), do: tests

  defp tests_after(tests, id, listed, true),
    do: Map.update(tests, id, listed, &MapSet.union(&1, listed))

  defp tests_after(tests, id, listed, false), do: Map.put(tests, id, listed)

  # ---- Plans -------------------------------------------------------------------

  # Each spec of the file with what the import does with it and what it
  # leaves out: `{doc, plan, warnings}`, the plan `{:create, changes}`,
  # `{:update, {existing, changes}}`, `{:unchanged, id}`, `{:skipped,
  # :role}` or `{:refused, reason}`.
  defp plan_all(specs, ctx) do
    {plans, _seen} =
      Enum.map_reduce(specs, MapSet.new(), fn doc, seen ->
        key = is_map(doc) && is_binary(doc["name"]) && fold(doc["name"])

        if key && MapSet.member?(seen, key),
          do: {{doc, {:refused, "another spec of the file has this name"}, []}, seen},
          else: {plan(doc, ctx), if(key, do: MapSet.put(seen, key), else: seen)}
      end)

    plans
  end

  defp fold(name), do: name |> String.trim() |> String.downcase()

  defp plan(doc, _ctx) when not is_map(doc), do: {doc, {:refused, "it is not a document"}, []}
  defp plan(doc, %{may?: false}), do: {doc, {:skipped, :role}, []}

  defp plan(doc, ctx) do
    case parse(doc) do
      {:ok, wanted} ->
        case Map.get(ctx.state.by_name, fold(wanted.name)) do
          nil ->
            {changes, warnings} = changes(nil, wanted, ctx)
            {doc, {:create, changes}, warnings}

          existing when ctx.mode == :create_only ->
            {doc, {:unchanged, existing.spec.id}, []}

          existing ->
            {changes, warnings} = changes(existing, wanted, ctx)

            if nothing?(changes),
              do: {doc, {:unchanged, existing.spec.id}, warnings},
              else: {doc, {:update, {existing, changes}}, warnings}
        end

      {:error, reason} ->
        {doc, {:refused, reason}, []}
    end
  end

  # The document as the spec it describes: its headings in order (a
  # heading only a scenario names is added last), its scenarios in order,
  # each at its place under its heading, and its links as written.
  defp parse(doc) do
    scenarios = List.wrap(doc["scenarios"])

    cond do
      text(doc["name"]) == nil ->
        {:error, "it has no name"}

      not Enum.all?(scenarios, &(is_map(&1) and text(&1["text"]) != nil)) ->
        {:error, "a scenario of it has no text"}

      not Enum.all?(scenarios, &(text(&1["heading"]) != nil)) ->
        {:error, "a scenario of it has no heading"}

      true ->
        headings =
          (texts(doc["headings"]) ++ Enum.map(scenarios, &text(&1["heading"])))
          |> Enum.uniq_by(&String.downcase/1)

        {:ok,
         %{
           name: text(doc["name"]),
           summary: text(doc["summary"]),
           version: number(doc["version"]) || 0,
           headings: headings,
           scenarios: rows(scenarios, headings),
           links: doc["links"] |> List.wrap() |> Enum.filter(&is_map/1),
           flows: doc["flows"] |> List.wrap() |> Enum.filter(&is_map/1),
           data_rows: doc["data_rows"] |> List.wrap() |> Enum.filter(&is_map/1)
         }}
    end
  end

  defp rows(scenarios, headings) do
    scenarios
    |> Enum.with_index()
    |> Enum.map(fn {doc, index} ->
      heading = spelled(headings, text(doc["heading"]))

      %{
        heading: heading,
        order:
          {Enum.find_index(headings, &(&1 == heading)), number(doc["position"]) || index, index},
        text: text(doc["text"]),
        given: texts(doc["given"]),
        when: text(doc["when"]),
        then: texts(doc["then"]),
        question: text(doc["question"]),
        added_in_version: number(doc["added_in_version"]),
        tests: doc["tests"] |> List.wrap() |> Enum.filter(&is_map/1)
      }
    end)
    |> Enum.sort_by(& &1.order)
    |> Enum.group_by(& &1.heading)
    |> Enum.flat_map(fn {_heading, rows} ->
      rows |> Enum.with_index() |> Enum.map(fn {row, at} -> Map.put(row, :position, at) end)
    end)
    |> Enum.sort_by(& &1.order)
  end

  # A heading as `headings` spells it, whatever its case.
  defp spelled(headings, heading) do
    folded = String.downcase(heading)
    Enum.find(headings, heading, &(String.downcase(&1) == folded))
  end

  defp text(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      text -> text
    end
  end

  defp text(_other), do: nil

  defp texts(values), do: values |> List.wrap() |> Enum.map(&text/1) |> Enum.filter(& &1)

  defp number(value) when is_integer(value) and value >= 0, do: value
  defp number(_other), do: nil

  # What bringing `existing` (nil: a new spec) up to `wanted` writes, and
  # the warnings of what it leaves out:
  # `%{spec, remove, rows, moves, tests_remove, links_remove, links_add,
  # links_role, landscape}`.
  defp changes(existing, wanted, ctx) do
    overwrite? = ctx.mode == :overwrite_all
    stored_links = if existing, do: existing.links, else: []
    stored = if existing, do: existing.scenarios, else: []

    {links, link_warnings} = links(wanted.links, stored_links, ctx)
    matched = for {_link, stored_link} <- links.matched, do: stored_link.id
    unlisted = Enum.reject(stored_links, &(&1.id in matched or &1.id in links.kept))
    links_remove = if overwrite?, do: unlisted, else: []

    # The pipelines the spec links once it is written: only their tests
    # can prove its scenarios.
    linked = linked(:pipeline, links, stored_links -- links_remove)

    {rows, unnamed} = match(wanted.scenarios, stored)
    headings = headings(existing, wanted, overwrite?)
    {rows, test_warnings} = rows_with_tests(rows, MapSet.new(linked), ctx)

    systems = linked(:system, links, stored_links -- links_remove)
    {landscape, flow_warnings} = landscape(existing, wanted, MapSet.new(systems), ctx)

    changes =
      %{
        spec: spec_changes(existing, wanted, headings),
        rows: rows,
        links_remove: links_remove,
        links_add:
          Enum.reject(links.wanted, fn link ->
            Enum.any?(links.matched, fn {wanted_link, _stored} -> wanted_link == link end)
          end),
        links_role:
          for(
            {%{kind: :system, role: role}, stored_link} <- links.matched,
            stored_link.role != role,
            do: {stored_link, role}
          ),
        landscape: landscape
      }
      |> Map.merge(unlisted(overwrite?, unnamed, rows, headings))

    {changes, link_warnings ++ test_warnings ++ flow_warnings}
  end

  # What the spec links of `kind` once it is written: the file's and the
  # stored links that stay.
  defp linked(kind, links, staying) do
    for(%{kind: ^kind, target: target} <- links.wanted, do: target) ++
      for %{kind: ^kind} = link <- staying, do: link.target_id
  end

  # The spec's flows and data rows once written, those that differ from
  # what it has: `%{flows: rows, data_rows: rows}` or less. A row of the
  # file is the spec's of that name (it keeps its id); Overwrite all
  # keeps only the file's, an update the spec's others after them in
  # their places.
  defp landscape(existing, wanted, systems, ctx) do
    stored = if existing, do: existing.spec, else: %{flows: [], data_rows: []}
    overwrite? = ctx.mode == :overwrite_all
    ids = Map.put(ctx.systems, :pipelines, ctx.pipelines)

    {flows, warnings} =
      wanted.flows
      |> FlowDocs.local(ids)
      |> Enum.map(&Map.delete(&1, "id"))
      |> flows_that_fit(wanted.flows, systems)

    fields = [
      flows: {FlowRows.normalize(:flows, flows), "name"},
      data_rows: {FlowRows.normalize(:data_rows, wanted.data_rows), "what"}
    ]

    landscape =
      for {field, {rows, main}} <- fields,
          merged = merged_rows(rows, Map.fetch!(stored, field), main, overwrite?),
          merged != Map.fetch!(stored, field),
          into: %{},
          do: {field, merged}

    {landscape, warnings}
  end

  # The flows the spec will accept, and a warning for each it would
  # refuse (a system the spec does not link) or writes as planned (a
  # pipeline that is not there).
  defp flows_that_fit(flows, docs, systems) do
    flows
    |> Enum.zip(docs)
    |> Enum.reduce({[], []}, fn {flow, doc}, {kept, warnings} ->
      named =
        for key <- ~w(from comes_through goes_through to), id <- List.wrap(flow[key]), do: id

      cond do
        not Enum.all?(named, &MapSet.member?(systems, &1)) ->
          warning =
            "the flow #{inspect(doc["name"])} is left out: " <>
              "it names a system the spec does not link"

          {kept, warnings ++ [warning]}

        is_binary(doc["pipeline"]) and flow["pipeline_id"] == nil ->
          warning =
            "the flow #{inspect(doc["name"])} is written as planned: the pipeline " <>
              "#{inspect(doc["pipeline"])} is neither here nor in the file"

          {kept ++ [flow], warnings ++ [warning]}

        true ->
          {kept ++ [flow], warnings}
      end
    end)
  end

  defp merged_rows(rows, stored, main, overwrite?) do
    {rows, _unnamed} =
      Enum.map_reduce(rows, stored, fn row, unnamed ->
        case Enum.find(unnamed, &(&1[main] == row[main])) do
          nil -> {row, unnamed}
          found -> {Map.put(row, "id", found["id"]), List.delete(unnamed, found)}
        end
      end)

    if overwrite? do
      rows
    else
      # The spec's rows keep their places; the file's new ones go last.
      by_id = for %{"id" => id} = row <- rows, into: %{}, do: {id, row}
      kept = Enum.map(stored, &Map.get(by_id, &1["id"], &1))
      kept ++ Enum.reject(rows, &is_map_key(&1, "id"))
    end
  end

  # What happens to the scenarios and scenario tests the file does not
  # list: Overwrite all removes them, an update moves the scenarios
  # behind the file's.
  defp unlisted(true, unnamed, rows, _headings),
    do: %{remove: unnamed, moves: [], tests_remove: Enum.flat_map(rows, & &1.tests_remove)}

  defp unlisted(false, unnamed, rows, headings),
    do: %{remove: [], moves: moves(unnamed, rows, headings), tests_remove: []}

  defp nothing?(changes) do
    changes.spec == %{} and changes.landscape == %{} and
      Enum.all?(
        ~w(remove moves tests_remove links_remove links_add links_role)a,
        &(Map.fetch!(changes, &1) == [])
      ) and Enum.all?(changes.rows, &same_row?/1)
  end

  defp same_row?(row) do
    row.scenario != nil and row.parts == %{} and row.place == %{} and
      row.added_in_version == :same and row.tests_add == []
  end

  defp spec_changes(nil, wanted, headings),
    do: %{name: wanted.name, summary: wanted.summary, version: wanted.version, headings: headings}

  defp spec_changes(%{spec: spec}, wanted, headings) do
    %{name: wanted.name, summary: wanted.summary, version: wanted.version, headings: headings}
    |> Map.reject(fn {key, value} -> Map.fetch!(spec, key) == value end)
  end

  # The spec's headings once written: the file's, and under an update
  # that removes nothing the spec's other headings after them.
  defp headings(nil, wanted, _overwrite?), do: wanted.headings
  defp headings(_existing, wanted, true), do: wanted.headings

  defp headings(%{spec: spec}, wanted, false) do
    folded = MapSet.new(wanted.headings, &String.downcase/1)
    wanted.headings ++ Enum.reject(spec.headings, &(String.downcase(&1) in folded))
  end

  # Which stored scenario each scenario of the file is (the first of that
  # text not yet taken), and the stored ones the file does not name.
  defp match(rows, stored) do
    Enum.map_reduce(rows, stored, fn row, unnamed ->
      found = Enum.find(unnamed, &(&1.text == row.text))
      {Map.put(row, :scenario, found), List.delete(unnamed, found)}
    end)
  end

  # The scenarios the file does not name keep their order, after the
  # file's under each heading, spelled as the spec now spells it: each
  # that is not at that place already, with where it goes.
  defp moves(unnamed, rows, headings) do
    taken = Enum.frequencies_by(rows, & &1.heading)

    unnamed
    |> Enum.group_by(&spelled(headings, &1.heading))
    |> Enum.flat_map(fn {heading, scenarios} ->
      scenarios
      |> Enum.with_index(Map.get(taken, heading, 0))
      |> Enum.map(fn {scenario, position} -> {scenario, heading, position} end)
    end)
    |> Enum.reject(fn {scenario, heading, position} ->
      scenario.heading == heading and scenario.position == position
    end)
  end

  # Each row with what writing it changes: the `parts` that differ, its
  # `place` when it moves, `added_in_version` (`:same` or the value), the
  # tests to link (`tests_add`: `{pipeline, name}`) and the stored links
  # to tests the file does not list (`tests_remove`).
  defp rows_with_tests(rows, linked, ctx) do
    Enum.map_reduce(rows, [], fn row, warnings ->
      {tests, row_warnings} = tests_of(row, linked, ctx)
      stored = stored_tests(row.scenario, ctx)
      have = MapSet.new(stored, &{&1.pipeline_id, &1.name})
      wanted = MapSet.new(tests)

      row =
        Map.merge(row, %{
          parts: differing(row, row.scenario, @parts),
          place: differing(row, row.scenario, [:heading, :position]),
          added_in_version:
            if(row.scenario && row.scenario.added_in_version == row.added_in_version,
              do: :same,
              else: row.added_in_version
            ),
          tests_add: Enum.reject(tests, &MapSet.member?(have, &1)),
          tests_remove:
            for(
              proof <- stored,
              not MapSet.member?(wanted, {proof.pipeline_id, proof.name}),
              do: proof.pair
            )
        })

      {row, warnings ++ row_warnings}
    end)
  end

  defp differing(row, nil, keys), do: Map.take(row, keys)

  defp differing(row, scenario, keys),
    do:
      row
      |> Map.take(keys)
      |> Map.reject(fn {key, value} -> Map.fetch!(scenario, key) == value end)

  # The scenario's links to tests that the import leaves standing: a test
  # the import of its pipeline removes takes its link with it.
  defp stored_tests(nil, _ctx), do: []

  defp stored_tests(scenario, ctx) do
    Enum.filter(scenario.tests, fn proof ->
      ctx.tests |> Map.get(proof.pipeline_id, MapSet.new()) |> MapSet.member?(proof.name)
    end)
  end

  # The tests of the file's scenario that can prove it here, each
  # `{pipeline, name}`, and a warning for each that cannot.
  defp tests_of(row, linked, ctx) do
    {tests, warnings} =
      Enum.reduce(row.tests, {[], []}, fn doc, {tests, warnings} ->
        pipeline = text(doc["pipeline"])
        test = text(doc["test"])
        key = pipeline && Map.get(ctx.pipelines, pipeline)

        problem =
          cond do
            pipeline == nil or test == nil ->
              "it names no pipeline or no test"

            key == nil ->
              "the pipeline is neither here nor in the file"

            not MapSet.member?(linked, key) ->
              "the spec does not link the pipeline"

            not (ctx.tests |> Map.get(key, MapSet.new()) |> MapSet.member?(test)) ->
              "the pipeline has no test of that name"

            true ->
              nil
          end

        if problem do
          warning =
            "the test #{inspect(test)} of pipeline #{inspect(pipeline)} is left off the " <>
              "scenario #{inspect(row.text)}: #{problem}"

          {tests, warnings ++ [warning]}
        else
          {tests ++ [{key, test}], warnings}
        end
      end)

    {Enum.uniq(tests), warnings}
  end

  # The file's links against the spec's: `wanted` (each `%{kind, target,
  # role}` that is found, once), `matched` (`{wanted link, stored link}`
  # for one the spec has), `kept` (the ids of the stored links to
  # something gone that the file names too), and a warning for each link
  # that is left out.
  defp links(docs, stored, ctx) do
    {wanted, kept, warnings} =
      Enum.reduce(docs, {[], [], []}, fn doc, {wanted, kept, warnings} ->
        case resolve(doc, ctx) do
          {:ok, link} ->
            {wanted ++ [link], kept, warnings}

          {:missing, kind, label} ->
            case gone(stored, kind, doc, ctx) do
              nil ->
                warning =
                  "its link to the #{@words[kind]} #{inspect(label)} is left out: " <>
                    "the #{@words[kind]} is neither here nor in the file"

                {wanted, kept, warnings ++ [warning]}

              link ->
                {wanted, [link.id | kept], warnings}
            end

          :unknown ->
            {wanted, kept,
             warnings ++ ["a link of the unknown kind #{inspect(doc["kind"])} is left out"]}
        end
      end)

    wanted = Enum.uniq_by(wanted, &{&1.kind, &1.target})

    matched =
      for link <- wanted,
          stored_link =
            Enum.find(stored, &(&1.kind == link.kind and &1.target_id == link.target)),
          do: {link, stored_link}

    {%{wanted: wanted, matched: matched, kept: kept}, warnings}
  end

  defp resolve(%{"kind" => kind} = doc, ctx) when is_map_key(@kinds, kind) do
    kind = Map.fetch!(@kinds, kind)

    {label, found} =
      case kind do
        :system -> {text(doc["key"]) || text(doc["name"]), ctx.systems}
        :pipeline -> {text(doc["name"]), ctx.pipelines}
        :api_definition -> {text(doc["name"]), ctx.apis}
      end

    by = if kind == :system, do: text(doc["key"]), else: label

    case by && Map.get(found, by) do
      nil -> {:missing, kind, label}
      target -> {:ok, %{kind: kind, target: target, role: role(kind, doc)}}
    end
  end

  defp resolve(_doc, _ctx), do: :unknown

  # Only a system takes part as something.
  defp role(:system, doc), do: text(doc["role"])
  defp role(_kind, _doc), do: nil

  # The spec's link of `kind` to something that is gone, under the name
  # the file gives: it stays as it is.
  defp gone(stored, kind, doc, ctx) do
    exists =
      case kind do
        :system -> ctx.state.systems.by_id
        :pipeline -> ctx.state.pipelines.by_id
        :api_definition -> ctx.state.apis.by_id
      end

    name = text(doc["name"])

    Enum.find(stored, fn link ->
      link.kind == kind and link.target_name == name and not Map.has_key?(exists, link.target_id)
    end)
  end

  # ---- Writing -----------------------------------------------------------------

  # One spec, in one transaction: the spec, the scenarios the file does
  # not list (Overwrite all), each scenario of the file, the others'
  # places, then the tests and links that go, the links that come and
  # the flows and data rows (after the links they name) and last the
  # tests the links allow.
  defp write(existing, changes, ctx) do
    opts = [actor: ctx.actor, tenant: ctx.tenant_id]

    Repo.transaction(fn ->
      with {:ok, spec} <- write_spec(existing, changes.spec, opts),
           :ok <- each(changes.remove, &destroy(&1, opts)),
           {:ok, rows} <- write_rows(changes.rows, spec, opts),
           :ok <- each(changes.moves, &move(&1, opts)),
           :ok <- each(changes.tests_remove, &destroy(&1, opts)),
           :ok <- each(changes.links_remove, &destroy(&1, opts)),
           :ok <- each(changes.links_add, &add_link(&1, spec, opts)),
           :ok <- each(changes.links_role, &set_role(&1, opts)),
           {:ok, spec} <- write_landscape(spec, changes.landscape, opts),
           :ok <- each(rows, &add_tests(&1, ctx, opts)) do
        spec
      else
        {:error, error} -> Repo.rollback(error)
      end
    end)
  end

  defp each(items, fun) do
    Enum.reduce_while(items, :ok, fn item, :ok ->
      case fun.(item) do
        {:ok, _done} -> {:cont, :ok}
        :ok -> {:cont, :ok}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  defp destroy(record, opts), do: Ash.destroy(record, Keyword.take(opts, [:actor]))

  defp write_spec(nil, attrs, opts) do
    Spec
    |> Ash.Changeset.for_create(:create, Map.take(attrs, [:name, :summary, :headings]), opts)
    |> Ash.Changeset.force_change_attribute(:version, attrs.version)
    |> Ash.create()
  end

  defp write_spec(%{spec: spec}, attrs, _opts) when attrs == %{}, do: {:ok, spec}

  defp write_spec(%{spec: spec}, attrs, opts) do
    spec
    |> Ash.Changeset.for_update(:update, Map.take(attrs, [:name, :summary, :headings]), opts)
    |> force(:version, Map.fetch(attrs, :version))
    |> Ash.update()
  end

  # After the links: a flow may name only systems the spec links.
  defp write_landscape(spec, landscape, _opts) when landscape == %{}, do: {:ok, spec}

  defp write_landscape(spec, landscape, opts),
    do: Ash.update(spec, landscape, Keyword.put(opts, :action, :set_landscape))

  defp force(changeset, key, {:ok, value}),
    do: Ash.Changeset.force_change_attribute(changeset, key, value)

  defp force(changeset, _key, :error), do: changeset

  # Each row with its scenario as it is here now.
  defp write_rows(rows, spec, opts) do
    Enum.reduce_while(rows, {:ok, []}, fn row, {:ok, done} ->
      case write_row(row, spec, opts) do
        {:ok, scenario} -> {:cont, {:ok, [%{row | scenario: scenario} | done]}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  defp write_row(%{scenario: nil} = row, spec, opts) do
    attrs =
      row
      |> Map.take([:heading, :position, :added_in_version | @parts])
      |> Map.put(:spec_id, spec.id)

    Ash.create(Scenario, attrs, Keyword.put(opts, :action, :add))
  end

  defp write_row(%{scenario: scenario} = row, _spec, opts) do
    with {:ok, scenario} <- edit(scenario, row, opts) do
      if row.place == %{},
        do: {:ok, scenario},
        else: Ash.update(scenario, row.place, Keyword.put(opts, :action, :move))
    end
  end

  defp edit(scenario, %{parts: parts, added_in_version: :same}, _opts) when parts == %{},
    do: {:ok, scenario}

  defp edit(scenario, row, opts) do
    version = if row.added_in_version == :same, do: :error, else: {:ok, row.added_in_version}

    scenario
    |> Ash.Changeset.for_update(:edit, row.parts, opts)
    |> force(:added_in_version, version)
    |> Ash.update()
  end

  defp move({scenario, heading, position}, opts) do
    Ash.update(
      scenario,
      %{heading: heading, position: position},
      Keyword.put(opts, :action, :move)
    )
  end

  defp add_link(link, spec, opts) do
    attrs = %{spec_id: spec.id, kind: link.kind, target_id: link.target}
    attrs = if link.role, do: Map.put(attrs, :role, link.role), else: attrs
    Ash.create(Link, attrs, opts)
  end

  defp set_role({link, role}, opts),
    do: Ash.update(link, %{role: role}, Keyword.take(opts, [:actor]))

  defp add_tests(row, ctx, opts) do
    each(row.tests_add, fn {pipeline_id, name} ->
      case get_in(ctx.state.tests, [pipeline_id, name]) do
        nil ->
          {:error, "the test #{inspect(name)} was not found"}

        test_id ->
          Ash.create(
            ScenarioTest,
            %{scenario_id: row.scenario.id, pipeline_test_id: test_id},
            opts
          )
      end
    end)
  end
end
