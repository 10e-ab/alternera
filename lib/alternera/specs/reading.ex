defmodule Alternera.Specs.Reading do
  @moduledoc """
  The reads behind `Specs.Library`: the tenant's specs with what each
  points at and how its scenarios stand, and one spec in full.

  The specs, scenarios, links and test links are read as `actor` under
  the resources' policies. The names of what a spec points at
  (`Specs.Targets`) and the linked tests with their latest results
  (`Testing.PipelineTests.latest_results/2`) are read without a policy
  within the tenant, as a request's Hand over reads them: the spec's
  reader learns a test's name and how it last came out, and the Tests
  screen still applies its own rules to the test itself.

  The number of queries does not grow with the number of scenarios, specs
  or tests: one read each for the specs, their links, their scenarios, the
  test links, the tests and the latest results, and one per kind of target
  for the names.
  """

  require Ash.Query
  require Logger

  alias Alternera.Specs.Link
  alias Alternera.Specs.Proof
  alias Alternera.Specs.Scenario
  alias Alternera.Specs.ScenarioTest
  alias Alternera.Specs.Spec
  alias Alternera.Specs.Targets
  alias Alternera.Testing.CouldNotRun
  alias Alternera.Testing.PipelineTest
  alias Alternera.Testing.PipelineTests

  @narrow [:id, :spec_id, :question]
  @worded [:id, :spec_id, :feature, :text]

  @doc false
  def list(tenant_id, actor) do
    with {:ok, specs} <- read(Ash.Query.sort(Spec, name: :asc), tenant_id, actor),
         {:ok, parts} <- parts(tenant_id, actor, Enum.map(specs, & &1.id), @narrow) do
      {:ok, Enum.map(specs, &summary(&1, parts))}
    end
  end

  @doc false
  def get(tenant_id, actor, id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         {:ok, [spec]} <- read(Ash.Query.filter(Spec, id == ^id), tenant_id, actor),
         {:ok, parts} <- parts(tenant_id, actor, [spec.id], nil) do
      view = summary(spec, parts)

      {:ok,
       Map.merge(view, %{
         features: features(spec, parts),
         systems: systems(view.participants),
         flows: spec.flows,
         data_rows: spec.data_rows
       })}
    else
      :error -> {:ok, nil}
      {:ok, []} -> {:ok, nil}
      {:error, error} -> {:error, error}
    end
  end

  @doc false
  def count(tenant_id, actor) do
    case Ash.count(Spec, actor: actor, tenant: tenant_id) do
      {:ok, count} ->
        {:ok, count}

      {:error, error} ->
        Logger.error("Specs: failed to count the specs of #{tenant_id}: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc false
  def scenario_texts(tenant_id, actor) do
    query =
      Scenario
      |> Ash.Query.select([:spec_id, :text])
      |> Ash.Query.sort(position: :asc, inserted_at: :asc, id: :asc)

    with {:ok, scenarios} <- read(query, tenant_id, actor) do
      {:ok, Enum.group_by(scenarios, & &1.spec_id, & &1.text)}
    end
  end

  @doc false
  def for_pipeline(tenant_id, actor, pipeline_id) do
    case Ecto.UUID.cast(pipeline_id) do
      {:ok, id} ->
        Spec
        |> Ash.Query.filter(exists(links, kind == :pipeline and target_id == ^id))
        |> Ash.Query.sort(name: :asc)
        |> read(tenant_id, actor)

      :error ->
        {:ok, []}
    end
  end

  @doc false
  def proved_for_pipeline(tenant_id, actor, pipeline_id) do
    with {:ok, [_ | _] = specs} <- for_pipeline(tenant_id, actor, pipeline_id),
         ids = Enum.map(specs, & &1.id),
         {:ok, scenarios} <- read(scenarios_query(ids, @worded), tenant_id, actor),
         {:ok, pairs} <- read(pairs_query(ids), tenant_id, actor) do
      by_spec = Enum.group_by(scenarios, & &1.spec_id)

      {:ok,
       %{
         scenarios: Enum.flat_map(specs, &worded(&1, Map.get(by_spec, &1.id, []))),
         by_test: Enum.group_by(pairs, &to_string(&1.pipeline_test_id), & &1.scenario_id)
       }}
    else
      {:ok, []} -> {:ok, %{scenarios: [], by_test: %{}}}
      {:error, error} -> {:error, error}
    end
  end

  # A spec's scenarios in the order its page lists them.
  defp worded(spec, scenarios) do
    place = spec.features |> Enum.with_index() |> Map.new()

    for scenario <- Enum.sort_by(scenarios, &Map.get(place, &1.feature, map_size(place))) do
      %{
        id: scenario.id,
        text: scenario.text,
        feature: scenario.feature,
        spec_id: spec.id,
        spec: spec.name
      }
    end
  end

  defp read(query, tenant_id, actor) do
    case Ash.read(query, actor: actor, tenant: tenant_id) do
      {:ok, rows} ->
        {:ok, rows}

      {:error, error} ->
        Logger.error(
          "Specs: failed to read #{inspect(query.resource)} in #{tenant_id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  # Everything under the specs `ids`: their links with today's names, their
  # scenarios in order and each scenario's linked tests.
  defp parts(_tenant_id, _actor, [], _select),
    do: {:ok, %{links: %{}, scenarios: %{}, tests: %{}}}

  defp parts(tenant_id, actor, ids, select) do
    with {:ok, links} <- read(links_query(ids), tenant_id, actor),
         {:ok, scenarios} <- read(scenarios_query(ids, select), tenant_id, actor),
         {:ok, pairs} <- read(pairs_query(ids), tenant_id, actor),
         {:ok, tests} <- tests(tenant_id, Enum.map(pairs, & &1.pipeline_test_id)),
         {:ok, names} <- names(tenant_id, links, tests) do
      tests = Map.new(tests, &{&1.id, Map.put(&1, :pipeline, names.pipeline[&1.pipeline_id])})

      {:ok,
       %{
         links: links |> Enum.map(&link(&1, names)) |> Enum.group_by(& &1.spec_id),
         scenarios: Enum.group_by(scenarios, & &1.spec_id),
         tests: tests_by_scenario(pairs, tests)
       }}
    end
  end

  defp links_query(ids),
    do: Link |> Ash.Query.filter(spec_id in ^ids) |> Ash.Query.sort(inserted_at: :asc)

  defp scenarios_query(ids, select) do
    query =
      Scenario
      |> Ash.Query.filter(spec_id in ^ids)
      |> Ash.Query.sort(position: :asc, inserted_at: :asc, id: :asc)

    if select, do: Ash.Query.select(query, select), else: query
  end

  defp pairs_query(ids),
    do:
      ScenarioTest
      |> Ash.Query.filter(scenario.spec_id in ^ids)
      |> Ash.Query.select([:scenario_id, :pipeline_test_id])

  # The linked tests, each with its latest stored outcome and when it ran.
  defp tests(_tenant_id, []), do: {:ok, []}

  defp tests(tenant_id, test_ids) do
    PipelineTest
    |> Ash.Query.filter(id in ^Enum.uniq(test_ids))
    |> Ash.Query.select([:id, :name, :pipeline_id, :enabled])
    |> Ash.read(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, tests} ->
        owners = tests |> Enum.map(& &1.pipeline_id) |> Enum.uniq()
        latest = PipelineTests.latest_results(owners, tenant_id)
        {:ok, Enum.map(tests, &test(&1, Map.get(latest, &1.id, %{})))}

      {:error, error} ->
        Logger.error("Specs: failed to read the linked tests in #{tenant_id}: #{inspect(error)}")
        {:error, error}
    end
  end

  defp test(test, latest) do
    %{
      id: test.id,
      name: test.name,
      pipeline_id: test.pipeline_id,
      enabled: test.enabled,
      outcome: latest[:outcome],
      why: why(latest),
      ran_at: utc(latest[:inserted_at])
    }
  end

  # Why it could not run, in words that hold no recorded value.
  defp why(%{outcome: :error} = latest), do: CouldNotRun.sentence(latest[:error_detail])
  defp why(_ran), do: nil

  defp utc(%NaiveDateTime{} = at), do: DateTime.from_naive!(at, "Etc/UTC")
  defp utc(at), do: at

  # Today's names of what the links point at, by kind; the tests' pipelines
  # are named with the linked ones.
  defp names(tenant_id, links, tests) do
    by_kind = Enum.group_by(links, & &1.kind, & &1.target_id)
    pipelines = Map.get(by_kind, :pipeline, []) ++ Enum.map(tests, & &1.pipeline_id)

    with {:ok, system} <- Targets.names(tenant_id, :system, Map.get(by_kind, :system, [])),
         {:ok, pipeline} <- Targets.names(tenant_id, :pipeline, pipelines),
         {:ok, api_definition} <-
           Targets.names(tenant_id, :api_definition, Map.get(by_kind, :api_definition, [])) do
      {:ok, %{system: system, pipeline: pipeline, api_definition: api_definition}}
    end
  end

  defp link(link, names) do
    current = names[link.kind][link.target_id]

    %{
      link_id: link.id,
      spec_id: link.spec_id,
      kind: link.kind,
      id: link.target_id,
      name: current || link.target_name,
      role: link.role,
      exists?: current != nil
    }
  end

  defp tests_by_scenario(pairs, tests) do
    pairs
    |> Enum.group_by(& &1.scenario_id, &Map.get(tests, &1.pipeline_test_id))
    |> Map.new(fn {id, linked} ->
      {id, linked |> Enum.reject(&is_nil/1) |> Enum.sort_by(&{&1.name, &1.id})}
    end)
  end

  defp summary(spec, parts) do
    links = Enum.group_by(Map.get(parts.links, spec.id, []), & &1.kind)

    states =
      for scenario <- Map.get(parts.scenarios, spec.id, []),
          do: Proof.state(scenario.question, Map.get(parts.tests, scenario.id, []))

    %{
      spec: spec,
      participants: Map.get(links, :system, []),
      pipelines: Map.get(links, :pipeline, []),
      api_definitions: Map.get(links, :api_definition, []),
      counts: Proof.counts(states)
    }
  end

  # The spec's systems as the picture of a request takes them
  # (`Alternera.Landscape.FlowPath`): a system without a role is `other`,
  # as on a request.
  defp systems(participants) do
    for link <- participants do
      %{
        id: to_string(link.id),
        name: link.name,
        role: link.role || "other",
        exists?: link.exists?
      }
    end
  end

  # The spec's features in order, each with its scenarios in order. A
  # scenario under a feature the spec does not list (no write here leaves
  # one) is shown under that feature, last, rather than hidden.
  defp features(spec, parts) do
    by_feature = parts.scenarios |> Map.get(spec.id, []) |> Enum.group_by(& &1.feature)
    names = Enum.uniq(spec.features ++ Enum.sort(Map.keys(by_feature)))

    for name <- names do
      %{name: name, scenarios: Enum.map(Map.get(by_feature, name, []), &scenario(&1, parts))}
    end
  end

  defp scenario(scenario, parts) do
    tests = Map.get(parts.tests, scenario.id, [])
    %{scenario: scenario, proof: Proof.state(scenario.question, tests), tests: tests}
  end
end
