defmodule Alternera.Intakes.Built do
  @moduledoc """
  What was built for an intake, as its page shows it (plan 072 phase
  5, `builder-page.html`): one row per linked object (`Intakes.IntakeLink`)
  with its kind and where it runs, the pipeline tests of the linked
  pipelines with their latest outcomes, and the tests the request's
  scenario changes name (`Intakes.ScenarioChanges` says what each comes
  to).

  The tests of the request's own drafts (`Intakes.Drafts`) may prove its scenarios too, each with its outcome on
  the draft; they are not counted among the pipelines' tests.

  Where a pipeline runs comes from `Pipelines.EnvironmentReleases.overview/1`:
  every environment whose set carries it, the default one ("Live")
  included. Its kind names the newest release that serves it, else the
  revision it runs, else that it runs nowhere.

  The tests and their outcomes are read as the system actor within the
  tenant, as `Intakes.Links` reads names: the hand-over says how many
  tests the linked pipelines have and how they last came out, and the
  Tests screen still applies its own rules to the tests themselves.
  """

  require Ash.Query
  require Logger

  alias Alternera.Intakes.Drafts
  alias Alternera.Intakes.Intake
  alias Alternera.Intakes.Links
  alias Alternera.Pipelines.EnvironmentReleases
  alias Alternera.Pipelines.Releases
  alias Alternera.Pipelines.RequestDraft
  alias Alternera.Testing.CouldNotRun
  alias Alternera.Testing.PipelineTest
  alias Alternera.Testing.PipelineTests
  alias Alternera.Testing.PipelineTestVerdict

  @typedoc """
  One row of What was built: the object's `name`, its screen (`href`, nil
  when it is gone), `kind` and `where` it runs, as the table says them.
  """
  @type row :: %{
          id: String.t(),
          name: String.t(),
          href: String.t() | nil,
          kind: String.t(),
          where: String.t()
        }

  @typedoc """
  The linked pipelines' tests: how many, how many passed, failed and never
  ran on their latest result, and the one pipeline they belong to when
  they all belong to one (its Tests tab is where they are listed).
  """
  @type tests :: %{
          count: non_neg_integer(),
          passed: non_neg_integer(),
          failing: non_neg_integer(),
          not_run: non_neg_integer(),
          pipeline_id: String.t() | nil
        }

  @typedoc """
  A pipeline test as the request page names it: its `name`, its pipeline's
  `pipeline_id` and `pipeline` name, whether it is `enabled`, and its
  latest stored `outcome` (nil when it never ran), and the
  `request_draft_id` of a test that belongs to a request's draft.
  """
  @type test :: %{
          id: String.t(),
          name: String.t(),
          pipeline_id: String.t(),
          pipeline: String.t(),
          enabled: boolean(),
          request_draft_id: String.t() | nil,
          outcome: atom() | nil
        }

  @doc """
  For a request: the rows of What was built, the linked pipelines' tests (`tests`, the
  counts; `choices`, each test, for a scenario's picker) and every test
  named in `test_ids` (`by_id`, the linked pipelines' and any other),
  from the intake's resolved links (`Submissions.resolve_links/1`) and
  the tests its scenario changes name
  (`Intakes.ScenarioChanges.test_ids/1`).
  """
  @spec built(Intake.t(), [map()], [String.t()]) :: %{
          rows: [row()],
          tests: tests(),
          choices: [test()],
          by_id: %{String.t() => test()}
        }
  def built(%Intake{tenant_id: tenant_id} = request, links, test_ids \\ []) do
    pipeline_ids = pipeline_ids(request, links)
    columns = if links == [], do: [], else: columns(tenant_id)
    draft_ids = draft_ids(request)
    tests = read_tests(tenant_id, {pipeline_ids, draft_ids}, Enum.uniq(test_ids))
    linked = Enum.filter(tests, &choice?(&1, pipeline_ids, draft_ids))

    %{
      rows: Enum.map(links, &row(&1, columns, tenant_id)),
      tests: linked |> Enum.reject(& &1.request_draft_id) |> summary(),
      choices: linked,
      by_id: Map.new(tests, &{&1.id, &1})
    }
  end

  @doc """
  The tests with these ids, by id, each with its pipeline's name, whether
  it is enabled and its latest outcome; one that is gone is left out.
  Empty when they cannot be read (logged).
  """
  @spec tests_by_id(String.t(), [String.t()]) :: %{String.t() => test()}
  def tests_by_id(tenant_id, test_ids),
    do: tenant_id |> read_tests({[], []}, Enum.uniq(test_ids)) |> Map.new(&{&1.id, &1})

  @doc """
  The tests a scenario change may be proven with, as `built/3` gives them
  in `choices`, without reading where anything runs: the enabled tests of
  the pipelines linked to the request (`links`, resolved) or named on its
  flows or in its answers, and of its drafts.
  """
  @spec choices(Intake.t(), [map()]) :: [test()]
  def choices(%Intake{tenant_id: tenant_id} = request, links) do
    pipeline_ids = pipeline_ids(request, links)
    draft_ids = draft_ids(request)

    tenant_id
    |> read_tests({pipeline_ids, draft_ids}, [])
    |> Enum.filter(&choice?(&1, pipeline_ids, draft_ids))
  end

  defp choice?(%{enabled: false}, _pipeline_ids, _draft_ids), do: false

  defp choice?(%{request_draft_id: nil} = test, pipeline_ids, _draft_ids),
    do: test.pipeline_id in pipeline_ids

  defp choice?(%{request_draft_id: id}, _pipeline_ids, draft_ids), do: id in draft_ids

  defp draft_ids(%Intake{id: id, tenant_id: tenant_id}) do
    RequestDraft
    |> Ash.Query.filter(intake_id == ^id)
    |> Ash.Query.select([:id])
    |> Ash.read(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, drafts} ->
        Enum.map(drafts, &to_string(&1.id))

      {:error, error} ->
        Logger.error("Intakes: failed to read the drafts of #{id}: #{inspect(error)}")
        []
    end
  end

  # Those linked and those the request's flows and answers name: it may take a draft of
  # either (`Intakes.Drafts.candidates/2`), whose tests become the pipeline's.
  defp pipeline_ids(request, links) do
    linked = for %{link: %{kind: :pipeline, target_id: id}, exists?: true} <- links, do: id
    Enum.uniq(linked ++ Drafts.named(request))
  end

  @doc """
  The ids of the tests a scenario change may be proven with: the enabled
  tests of the pipelines linked to the request (`links`, resolved) or named
  on its flows, and of its drafts, as
  `built/3` offers them in `choices`.
  """
  @spec choice_ids(Intake.t(), [map()]) :: [String.t()]
  def choice_ids(%Intake{tenant_id: tenant_id} = request, links) do
    pipeline_ids = pipeline_ids(request, links)
    draft_ids = draft_ids(request)

    if pipeline_ids == [] and draft_ids == [] do
      []
    else
      PipelineTest
      |> Ash.Query.for_read(:any)
      |> Ash.Query.filter(
        enabled == true and
          ((pipeline_id in ^pipeline_ids and is_nil(request_draft_id)) or
             request_draft_id in ^draft_ids)
      )
      |> Ash.Query.select([:id])
      |> Ash.read(tenant: tenant_id, authorize?: false)
      |> case do
        {:ok, tests} ->
          Enum.map(tests, &to_string(&1.id))

        {:error, error} ->
          Logger.error(
            "Intakes: failed to read the tests of pipelines #{inspect(pipeline_ids)} in " <>
              "#{tenant_id}: #{inspect(error)}"
          )

          []
      end
    end
  end

  defp columns(tenant_id) do
    case EnvironmentReleases.overview(tenant_id) do
      {:ok, columns} -> columns
      # Logged by `overview/1`; the rows say "-" for where it runs.
      :error -> []
    end
  end

  defp row(%{link: link, name: name, exists?: exists?}, columns, tenant_id) do
    %{
      id: link.id,
      name: name,
      href: if(exists?, do: Links.href(link.kind, link.target_id, tenant_id)),
      kind: kind(link, exists?, columns),
      where: where(link, exists?, columns)
    }
  end

  defp kind(%{kind: :pipeline}, false, _columns), do: "Pipeline, removed"

  defp kind(%{kind: :pipeline, target_id: id}, true, columns) do
    serving = Enum.filter(columns, &Map.has_key?(&1.items, id))

    case serving |> Enum.map(& &1.release) |> Enum.reject(&is_nil/1) do
      [] ->
        case serving do
          [] -> "Pipeline, runs nowhere yet"
          [column | _] -> "Pipeline, revision #{Map.fetch!(column.items, id)}"
        end

      releases ->
        "Pipeline, " <> lower_first(Releases.label(Enum.max_by(releases, & &1.number)))
    end
  end

  defp kind(%{kind: kind}, true, _columns), do: Links.kind_label(kind)
  defp kind(%{kind: kind}, false, _columns), do: Links.kind_label(kind) <> ", removed"

  defp where(%{kind: :pipeline, target_id: id}, true, columns) do
    case for(column <- columns, Map.has_key?(column.items, id), do: column.name) do
      [] -> "-"
      names -> Enum.join(names, ", ")
    end
  end

  defp where(_link, _exists?, _columns), do: "-"

  defp lower_first(<<first::utf8, rest::binary>>), do: String.downcase(<<first::utf8>>) <> rest

  defp summary(tests) do
    outcomes = Enum.map(tests, & &1.outcome)
    owners = tests |> Enum.map(& &1.pipeline_id) |> Enum.uniq()

    %{
      count: length(tests),
      passed: Enum.count(outcomes, &(&1 == :passed)),
      failing: Enum.count(outcomes, &PipelineTestVerdict.failing?/1),
      not_run: Enum.count(outcomes, &is_nil/1),
      pipeline_id: if(length(owners) == 1, do: hd(owners))
    }
  end

  # The enabled tests of the linked pipelines and of the drafts, and every
  # test named by id, with their pipeline's name and latest outcome.
  defp read_tests(_tenant_id, {[], []}, []), do: []

  defp read_tests(tenant_id, {pipeline_ids, draft_ids}, test_ids) do
    test_ids = Enum.filter(test_ids, &match?({:ok, _}, Ecto.UUID.cast(&1)))

    PipelineTest
    |> Ash.Query.for_read(:any)
    |> Ash.Query.filter(
      (enabled == true and
         ((pipeline_id in ^pipeline_ids and is_nil(request_draft_id)) or
            request_draft_id in ^draft_ids)) or id in ^test_ids
    )
    |> Ash.Query.select([:id, :name, :pipeline_id, :enabled, :request_draft_id])
    |> Ash.Query.sort(inserted_at: :asc)
    |> Ash.read(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, tests} ->
        owners = tests |> Enum.map(&to_string(&1.pipeline_id)) |> Enum.uniq()
        latest = latest(tests, owners, tenant_id)

        names =
          case Links.names(tenant_id, :pipeline, owners) do
            {:ok, names} -> names
            # Logged by `names/3`: the tests are still listed, unnamed.
            {:error, _} -> %{}
          end

        Enum.map(tests, fn test ->
          id = to_string(test.id)
          owner = to_string(test.pipeline_id)
          result = Map.get(latest, id, %{})

          %{
            id: id,
            name: test.name,
            pipeline_id: owner,
            pipeline: Map.get(names, owner, "a pipeline"),
            enabled: test.enabled,
            request_draft_id: test.request_draft_id,
            outcome: result[:outcome],
            why: if(result[:outcome] == :error, do: CouldNotRun.sentence(result[:error_detail]))
          }
        end)

      {:error, error} ->
        Logger.error(
          "Intakes: failed to read the tests of pipelines #{inspect(pipeline_ids)} and " <>
            "#{inspect(test_ids)} in #{tenant_id}: #{inspect(error)}"
        )

        []
    end
  end

  # A pipeline's test counts by its runs on the pipeline, a draft's by its
  # runs on that draft.
  defp latest(tests, owners, tenant_id) do
    tests
    |> Enum.map(& &1.request_draft_id)
    |> Enum.uniq()
    |> Enum.reduce(%{}, fn draft_id, acc ->
      of_draft = for test <- tests, test.request_draft_id == draft_id, do: to_string(test.id)

      owners
      |> PipelineTests.latest_results(tenant_id, draft_id)
      |> Map.take(of_draft)
      |> Map.merge(acc)
    end)
  end
end
