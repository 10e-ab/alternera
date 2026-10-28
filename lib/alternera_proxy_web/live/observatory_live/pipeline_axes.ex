defmodule AlterneraProxyWeb.ObservatoryLive.PipelineAxes do
  @moduledoc """
  The pipeline axes of a load run (spec 047) as the Observatory pages show and
  filter them: `door`, `pipeline_profile` and `pipeline_mode` on
  `AlterneraProxy.Observatory.TestRun`. All three are nil on a run without
  pipelines, and a pipeline run keeps its real `protocol`, so the axes are what
  tells a `transform:full` http2 run apart from a plain http2 one.

  The vocabularies are `Observatory.load_doors/0`, `Observatory.pipeline_profiles/0`
  and `Observatory.pipeline_modes/0`. A filter value outside them is "" (Any).
  """

  require Ash.Query

  alias AlterneraProxy.Observatory

  @doors Observatory.load_doors()
  @profiles Observatory.pipeline_profiles()
  @modes Observatory.pipeline_modes()

  @doc "The doors a run can be filtered by."
  def doors, do: @doors

  @doc "The pipeline profiles a run can be filtered by."
  def profiles, do: @profiles

  @doc "The pipeline modes a run can be filtered by."
  def modes, do: @modes

  @doc "A door filter value, \"\" (Any) unless it is a known door."
  def door_param(value) when value in @doors, do: value
  def door_param(_value), do: ""

  @doc "A profile filter value, \"\" (Any) unless it is a known profile."
  def profile_param(value) when value in @profiles, do: value
  def profile_param(_value), do: ""

  @doc "A mode filter value, \"\" (Any) unless it is a known mode."
  def mode_param(value) when value in @modes, do: value
  def mode_param(_value), do: ""

  @doc """
  The compact axes label of a run, `"transform:full · reverse · compiled"`, or
  nil for a run without pipeline axes. Axes that are nil are left out.
  """
  def label(%{} = run) do
    case Enum.reject(
           [Map.get(run, :pipeline_profile), Map.get(run, :door), Map.get(run, :pipeline_mode)],
           &(&1 in [nil, ""])
         ) do
      [] -> nil
      parts -> Enum.join(parts, " · ")
    end
  end

  def label(_run), do: nil

  @doc """
  Narrows a `TestRun` query to the chosen axes. A "" value is Any and does not
  filter; the run list shows plain and pipeline runs together under Any.
  """
  def filter_runs(query, door, profile, mode) do
    query
    |> then(&if(door in @doors, do: Ash.Query.filter(&1, door == ^door), else: &1))
    |> then(
      &if(profile in @profiles, do: Ash.Query.filter(&1, pipeline_profile == ^profile), else: &1)
    )
    |> then(&if(mode in @modes, do: Ash.Query.filter(&1, pipeline_mode == ^mode), else: &1))
  end

  @doc "Whether a run passes `filter_runs/4` with the same values."
  def run_matches?(run, door, profile, mode) do
    axis_matches?(door, @doors, Map.get(run, :door)) and
      axis_matches?(profile, @profiles, Map.get(run, :pipeline_profile)) and
      axis_matches?(mode, @modes, Map.get(run, :pipeline_mode))
  end

  defp axis_matches?(filter, vocabulary, value) do
    filter not in vocabulary or value == filter
  end

  @doc """
  Narrows a `PerformanceMetric` query (through its `test_run`) to the runs a
  trend draws.

  ⚠️ Unlike the run list, Any on all three axes does NOT mean "every run": it
  means plain runs only (`door` nil). A pipeline run keeps its real protocol,
  so with no axis chosen an http2 transform:full run would land in the same
  series as a plain http2 run and the line would jump between two different
  workloads. Choosing any of door, profile or mode selects pipeline runs only
  (`door` not nil) narrowed by the chosen axes; the axes left on Any then split
  into separate series (see the trend grouping key in `ObservatoryLive`).
  """
  def filter_trend_metrics(query, door, profile, mode) do
    if pipeline_selected?(door, profile, mode) do
      query
      |> Ash.Query.filter(not is_nil(test_run.door))
      |> then(&if(door in @doors, do: Ash.Query.filter(&1, test_run.door == ^door), else: &1))
      |> then(
        &if(profile in @profiles,
          do: Ash.Query.filter(&1, test_run.pipeline_profile == ^profile),
          else: &1
        )
      )
      |> then(
        &if(mode in @modes, do: Ash.Query.filter(&1, test_run.pipeline_mode == ^mode), else: &1)
      )
    else
      Ash.Query.filter(query, is_nil(test_run.door))
    end
  end

  @doc "Whether any trend axis is chosen, i.e. the trend draws pipeline runs."
  def pipeline_selected?(door, profile, mode) do
    door in @doors or profile in @profiles or mode in @modes
  end
end
