defmodule Alternera.Intakes.Built do
  @moduledoc """
  What was built for an intake, as its Hand over shows it (plan 072 phase
  5, `builder-page.html`): one row per linked object (`Intakes.IntakeLink`)
  with its kind and where it runs, the pipeline tests of the linked
  pipelines with their latest outcomes, and what each line of What should
  happen comes to by the intake's `checks` (`result/2`).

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

  alias Alternera.Intakes.Links
  alias Alternera.Pipelines.EnvironmentReleases
  alias Alternera.Pipelines.Releases
  alias Alternera.Testing.PipelineTest
  alias Alternera.Testing.PipelineTests

  @failing [:failed, :stopped_matching, :answered_by_another, :error]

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
  A pipeline test as Hand over names it: its `name`, its pipeline's
  `pipeline_id` and `pipeline` name, and its latest stored `outcome` (nil
  when it never ran).
  """
  @type test :: %{
          id: String.t(),
          name: String.t(),
          pipeline_id: String.t(),
          pipeline: String.t(),
          outcome: atom() | nil
        }

  @doc """
  The rows of What was built, the linked pipelines' tests (`tests`, the
  counts; `choices`, each test, for a line's picker) and every test a
  check names (`by_id`, the linked pipelines' and any other), from the
  intake's resolved links (`Submissions.resolve_links/1`) and its
  `checks`.
  """
  @spec built(String.t(), [map()], [map()]) :: %{
          rows: [row()],
          tests: tests(),
          choices: [test()],
          by_id: %{String.t() => test()}
        }
  def built(tenant_id, links, checks \\ []) do
    pipeline_ids =
      for %{link: %{kind: :pipeline, target_id: id}, exists?: true} <- links, do: id

    checked_ids = checks |> Enum.flat_map(&List.wrap(&1["test_ids"])) |> Enum.uniq()
    columns = if pipeline_ids == [], do: [], else: columns(tenant_id)
    tests = read_tests(tenant_id, pipeline_ids, checked_ids)
    linked = Enum.filter(tests, &(&1.pipeline_id in pipeline_ids))

    %{
      rows: Enum.map(links, &row(&1, columns, tenant_id)),
      tests: summary(linked),
      choices: linked,
      by_id: Map.new(tests, &{&1.id, &1})
    }
  end

  @doc """
  The check of `line` among `checks`, or an empty one: `%{"line",
  "test_ids", "note", "verdict", "holds"}`.
  """
  @spec check_for([map()], String.t()) :: map()
  def check_for(checks, line),
    do:
      Enum.find(checks || [], &(&1["line"] == line)) ||
        %{"line" => line, "test_ids" => [], "note" => nil, "verdict" => nil, "holds" => true}

  @doc """
  The ids of the tests a line may be checked with: the enabled tests of
  the pipelines linked to the request (`links`, resolved), as `built/3`
  offers them in `choices`.
  """
  @spec choice_ids(String.t(), [map()]) :: [String.t()]
  def choice_ids(tenant_id, links) do
    pipeline_ids =
      for %{link: %{kind: :pipeline, target_id: id}, exists?: true} <- links, do: id

    if pipeline_ids == [] do
      []
    else
      PipelineTest
      |> Ash.Query.filter(pipeline_id in ^pipeline_ids and enabled == true)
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

  @doc """
  `checks` with `line`'s check replaced by `attrs` (`test_ids`, `note`,
  `verdict`, `holds`, `version`, the request version it is checked
  against, and `by`, `"assistant"` when the assistant set it; string or
  atom keys): `{:ok, checks}`, the line's
  check dropped when it names no test, no note and no verdict, or
  `{:error, message}` for an empty line, a test id that is not a UUID, or
  a test that is not among `allowed` (`choice_ids/2`: the tests of the
  pipelines linked to the request).
  """
  @spec put_check([map()], String.t(), map(), [String.t()]) ::
          {:ok, [map()]} | {:error, String.t()}
  def put_check(checks, line, attrs, allowed) do
    line = String.trim(to_string(line || ""))
    ids = attrs |> get(:test_ids) |> List.wrap() |> Enum.map(&to_string/1) |> Enum.uniq()

    cond do
      line == "" ->
        {:error, "A check needs the line of What should happen it is for."}

      bad = Enum.find(ids, &(Ecto.UUID.cast(&1) == :error)) ->
        {:error, "#{inspect(bad)} is not a test id."}

      bad = Enum.find(ids, &(&1 not in allowed)) ->
        {:error,
         "#{bad} is not a test of a pipeline linked to this request: link the pipeline first."}

      true ->
        check = new_check(line, ids, attrs)
        rest = Enum.reject(checks || [], &(&1["line"] == line))

        if ids == [] and is_nil(check["note"]) and is_nil(check["verdict"]),
          do: {:ok, rest},
          else: {:ok, rest ++ [check]}
    end
  end

  defp new_check(line, ids, attrs) do
    check = %{
      "line" => line,
      "test_ids" => ids,
      "note" => blank(get(attrs, :note)),
      "verdict" => blank(get(attrs, :verdict)),
      "holds" => get(attrs, :holds) not in [false, "false"],
      "version" => version(get(attrs, :version))
    }

    if get(attrs, :by) == "assistant", do: Map.put(check, "by", "assistant"), else: check
  end

  defp get(map, key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))

  defp version(version) when is_integer(version) and version > 0, do: version
  defp version(_version), do: nil

  defp blank(nil), do: nil

  defp blank(text) do
    case String.trim(to_string(text)) do
      "" -> nil
      text -> text
    end
  end

  @doc """
  What a line's check comes to: `:passes`, `:fails` (a test of it failed,
  or its written verdict says it falls short), `:not_run` (its tests have
  not all run and none failed), `:noted` (no test and no verdict, only a
  note that says what checks it) or `:not_checked` (nothing), with the
  written verdict, when there is one and no test failed.
  """
  @spec result(map(), %{String.t() => test()}) ::
          {:passes | :fails | :not_run | :noted | :not_checked, String.t() | nil}
  def result(check, by_id) do
    outcomes = Enum.map(check["test_ids"] || [], &Map.get(by_id, &1, %{})[:outcome])
    verdict = check["verdict"]

    cond do
      Enum.any?(outcomes, &(&1 in @failing)) -> {:fails, nil}
      verdict != nil and check["holds"] == false -> {:fails, verdict}
      verdict != nil -> {:passes, verdict}
      outcomes == [] -> {if(check["note"] != nil, do: :noted, else: :not_checked), nil}
      Enum.all?(outcomes, &(&1 == :passed)) -> {:passes, nil}
      true -> {:not_run, nil}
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
      failing: Enum.count(outcomes, &(&1 in @failing)),
      not_run: Enum.count(outcomes, &is_nil/1),
      pipeline_id: if(length(owners) == 1, do: hd(owners))
    }
  end

  # The enabled tests of the linked pipelines and every test a check names,
  # with their pipeline's name and latest outcome.
  defp read_tests(_tenant_id, [], []), do: []

  defp read_tests(tenant_id, pipeline_ids, test_ids) do
    test_ids = Enum.filter(test_ids, &match?({:ok, _}, Ecto.UUID.cast(&1)))

    PipelineTest
    |> Ash.Query.filter((pipeline_id in ^pipeline_ids and enabled == true) or id in ^test_ids)
    |> Ash.Query.select([:id, :name, :pipeline_id])
    |> Ash.Query.sort(inserted_at: :asc)
    |> Ash.read(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, tests} ->
        owners = tests |> Enum.map(&to_string(&1.pipeline_id)) |> Enum.uniq()
        latest = PipelineTests.latest_results(owners, tenant_id)

        names =
          case Links.names(tenant_id, :pipeline, owners) do
            {:ok, names} -> names
            # Logged by `names/3`: the tests are still listed, unnamed.
            {:error, _} -> %{}
          end

        Enum.map(tests, fn test ->
          id = to_string(test.id)
          owner = to_string(test.pipeline_id)

          %{
            id: id,
            name: test.name,
            pipeline_id: owner,
            pipeline: Map.get(names, owner, "a pipeline"),
            outcome: Map.get(latest, id, %{})[:outcome]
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
end
