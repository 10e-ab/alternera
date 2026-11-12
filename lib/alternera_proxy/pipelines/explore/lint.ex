defmodule AlterneraProxy.Pipelines.Explore.Lint do
  @moduledoc """
  What looks wrong or unused across a tenant's pipelines and tests, found
  in one read (`lint_pipelines`): the dead code and broken links a
  reviewer looks for, from the same finders the save and
  `find_pipeline_references` use (`Pipelines.Explore`, `Pipelines.Refs`).

  Each finding is `%{check, severity, pipeline, detail}`; `severity` is
  `error` (something runs wrong: a mock answers a step that is gone, a
  store is read and never written), `warning` (likely unintended: a
  private pipeline nothing calls, a call to a disabled pipeline) or `info`
  (worth a look: a pipeline without tests, a private one another calls
  included, whose tests are call tests; a parameter never read). A
  check is a judgement on the stored pipelines; a Script that builds a
  name at run time can make a finding wrong, so each says what it saw.

  Pipelines and tests are given as `Explore.references/5` takes them.

  Beyond the references:

    * `shadowed`: a pipeline that never runs, since one before it (a lower
      priority number), enabled and public, with no match conditions and
      an Implementation that does not Continue, matches every host it does
      (`HostPattern`: any host, the same host, or a `*.suffix` around it).
    * `no_traffic` and `unreached_step` read the `:traffic` option (none:
      no findings): a public pipeline no exchange matched in the window,
      by the pipeline metrics, when it is older than the window; and a step
      (outside On error, not a pivot) none of the pipeline's sampled
      executions in the window ran, when there are at least
      #{20} of them.
    * `duplicate_steps`: a run of two to eight steps, the same but for
      their ids, in more than one pipeline, a candidate for
      `extract_pipeline`; only the longest run of each group of places.

  A finding the save tools can fix carries `fix`, which
  `save_pipeline_changes` takes back as one of its `lint_fixes`
  (`Mcp.PipelineLintFix`): deleting an unused private pipeline, dropping an
  input no step reads, deleting a mock that answers nothing.
  """

  alias AlterneraProxy.HostPattern
  alias AlterneraProxy.Pipelines.Explore
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.Refs
  alias AlterneraProxy.Pipelines.Refs.Walk

  @checks ~w(unused_private calls_disabled untested store_never_written store_never_read stale_mock
              unused_parameter shadowed no_traffic unreached_step duplicate_steps)
  @traffic_checks ~w(no_traffic unreached_step)
  @min_sample 20
  @max_run 8
  @pivots ~w(continue upstream)

  @doc "The checks that read traffic (the `:traffic` option)."
  @spec traffic_checks() :: [String.t()]
  def traffic_checks, do: @traffic_checks

  @doc "The fewest sampled executions `unreached_step` judges a pipeline's steps on."
  @spec min_sample() :: pos_integer()
  def min_sample, do: @min_sample

  @doc "The checks, in the order findings are listed."
  @spec checks() :: [String.t()]
  def checks, do: @checks

  @doc """
  The findings for `pipelines` and `tests`. Options: `:checks`, the
  checks to run (default all), `:pipeline`, only findings about that
  pipeline (a stored pipeline), and `:traffic`, what the traffic checks
  read: `%{days, matched: %{pipeline_id => exchanges}, sampled:
  %{pipeline_id => {executions, step ids that ran}}}`.
  """
  @spec run([map()], [map()], keyword()) :: [map()]
  def run(pipelines, tests, opts \\ []) do
    checks = Keyword.get(opts, :checks) || @checks
    {:ok, %{pipelines: overview}} = Explore.references(pipelines, tests, "pipeline", nil)
    by_name = Map.new(overview, &{&1.pipeline, &1})

    findings =
      for check <- @checks,
          check in checks,
          finding <-
            check(check, %{
              pipelines: pipelines,
              tests: tests,
              overview: overview,
              by_name: by_name,
              traffic: Keyword.get(opts, :traffic)
            }),
          do: finding

    case Keyword.get(opts, :pipeline) do
      nil -> findings
      pipeline -> Enum.filter(findings, &(&1.pipeline == pipeline.name))
    end
  end

  defp check("unused_private", %{overview: overview}) do
    for %{private: true, callers: []} = row <- overview do
      finding("unused_private", "warning", row.pipeline, "Private, and no pipeline calls it")
      |> Map.put(:fix, %{check: "unused_private", pipeline: row.pipeline})
    end
  end

  defp check("calls_disabled", %{overview: overview, by_name: by_name}) do
    for %{enabled: true} = row <- overview,
        callee <- row.calls,
        %{enabled: false} <- [Map.get(by_name, callee)] do
      finding("calls_disabled", "warning", row.pipeline, "Calls #{callee}, which is disabled")
    end
  end

  # A private pipeline that no pipeline calls is `unused_private`'s; one
  # that is called has call tests of its own (`TestRun.call?/1`).
  defp check("untested", %{overview: overview}) do
    for %{enabled: true, tests: 0} = row <- overview,
        not row.private or row.callers != [] do
      message =
        if row.private,
          do: "Private, called by #{length(row.callers)}, and has no call tests",
          else: "Enabled, and has no tests"

      finding("untested", "info", row.pipeline, message)
    end
  end

  defp check("store_never_written", context), do: store_check(context, "read", "write")
  defp check("store_never_read", context), do: store_check(context, "write", "read")

  defp check("stale_mock", %{pipelines: pipelines, tests: tests}) do
    by_id = Map.new(pipelines, &{to_string(&1.id), &1})

    for test <- tests,
        stub <- Map.get(test, :stubs) || [],
        to_string(field(stub, :kind)) == "call",
        problem = stale(stub, test, by_id),
        problem != nil do
      owner = Map.get(by_id, to_string(test.pipeline_id))

      "stale_mock"
      |> finding(
        "error",
        owner && owner.name,
        "Test \"#{test.name}\" mocks #{problem}: the mock answers nothing"
      )
      |> Map.put(:fix, %{
        check: "stale_mock",
        pipeline: owner && owner.name,
        mock_id: to_string(stub.id)
      })
    end
  end

  defp check("unused_parameter", %{pipelines: pipelines}) do
    for pipeline <- pipelines,
        declared = Refs.declarations(pipeline, :input),
        declared != [],
        read = pipeline |> lists() |> Refs.sites(:input) |> Refs.names() |> MapSet.new(),
        # A place that may read any input (a script reading `input` whole).
        not Enum.any?(Refs.sites(lists(pipeline), :input), &is_nil(&1.name)),
        ref <- declared,
        not MapSet.member?(read, ref.name) do
      "unused_parameter"
      |> finding("info", pipeline.name, "Declares input \"#{ref.name}\", and no step reads it")
      |> Map.put(:fix, %{check: "unused_parameter", pipeline: pipeline.name, name: ref.name})
    end
  end

  defp check("shadowed", %{pipelines: pipelines}) do
    live =
      Enum.filter(pipelines, &(Map.get(&1, :enabled) != false and Map.get(&1, :private) != true))

    for pipeline <- live,
        first = Enum.find(by_priority(live), &shadows?(&1, pipeline)),
        first != nil do
      finding(
        "shadowed",
        "warning",
        pipeline.name,
        "Never runs: #{first.name} (priority #{priority(first)}) comes first, matches every " <>
          "host this one does with no conditions, and its Implementation does not Continue"
      )
    end
  end

  defp check("no_traffic", %{traffic: %{matched: matched, days: days}, pipelines: pipelines}) do
    for pipeline <- pipelines,
        Map.get(pipeline, :enabled) != false,
        Map.get(pipeline, :private) != true,
        older_than?(pipeline, days),
        Map.get(matched, to_string(pipeline.id), 0) == 0 do
      finding(
        "no_traffic",
        "info",
        pipeline.name,
        "No exchange matched it in the last #{days} days (the pipeline metrics)"
      )
    end
  end

  defp check("unreached_step", %{traffic: %{sampled: sampled, days: days}, pipelines: pipelines}) do
    for pipeline <- pipelines,
        {count, reached} <- [Map.get(sampled, to_string(pipeline.id))],
        count >= @min_sample,
        {_path, step} <- pipeline |> lists() |> Map.drop([:on_error, "on_error"]) |> Walk.steps(),
        Walk.field(step, "plugin") not in @pivots,
        id = Walk.step_id(step),
        is_binary(id),
        not MapSet.member?(reached, id) do
      finding(
        "unreached_step",
        "info",
        pipeline.name,
        "Step #{id} ran on none of its last #{count} executions (#{days} days)"
      )
    end
  end

  defp check(check, _context) when check in @traffic_checks, do: []

  defp check("duplicate_steps", %{pipelines: pipelines}) do
    pipelines
    |> Enum.flat_map(&runs/1)
    |> Enum.group_by(& &1.key)
    |> Enum.filter(fn {_key, places} ->
      places |> Enum.map(& &1.pipeline) |> Enum.uniq() |> length() > 1
    end)
    |> Enum.sort_by(fn {_key, [place | _]} -> -place.length end)
    |> Enum.reduce({[], []}, fn {_key, places}, {found, covered} ->
      if Enum.all?(places, &covered?(&1, covered)),
        do: {found, covered},
        else: {[duplicate(places) | found], places ++ covered}
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  # -- shadowed ------------------------------------------------------------------------

  defp by_priority(pipelines), do: Enum.sort_by(pipelines, &priority/1)
  defp priority(pipeline), do: Map.get(pipeline, :priority) || 100

  defp shadows?(first, pipeline) do
    first.id != pipeline.id and priority(first) < priority(pipeline) and
      List.wrap(Map.get(first, :conditions)) == [] and
      Flow.pivot_kind(Flow.get(first, :implementation)) != :continue and
      covers?(HostPattern.parse(first.host_pattern), HostPattern.parse(pipeline.host_pattern))
  end

  defp covers?({:ok, :any}, {:ok, _any}), do: true
  defp covers?({:ok, {:exact, host, _}}, {:ok, {:exact, host, _}}), do: true

  defp covers?({:ok, {:suffix, s, _}}, {:ok, {:exact, host, _}}),
    do: String.ends_with?(host, "." <> s)

  defp covers?({:ok, {:suffix, s, _}}, {:ok, {:suffix, t, _}}),
    do: t == s or String.ends_with?(t, "." <> s)

  defp covers?(_first, _pipeline), do: false

  defp older_than?(pipeline, days) do
    case Map.get(pipeline, :inserted_at) do
      %DateTime{} = at -> DateTime.diff(DateTime.utc_now(), at, :day) >= days
      _unknown -> true
    end
  end

  # -- duplicate_steps -----------------------------------------------------------------

  # Every run of 2 to #{@max_run} nodes in each list of nodes, keyed by the
  # nodes without their ids. A run holding a pivot is left out: it cannot
  # move into a pipeline of its own.
  defp runs(pipeline) do
    for {path, nodes} <- node_lists(lists(pipeline)),
        count = length(nodes),
        first <- 0..(count - 2)//1,
        length <- 2..min(@max_run, count - first)//1,
        run = Enum.slice(nodes, first, length),
        not pivot_in?(run) do
      %{
        key: Enum.map(run, &without_ids/1),
        pipeline: pipeline.name,
        path: path,
        first: first,
        length: length,
        ids: Enum.map(run, &(Walk.step_id(&1) || Map.get(&1, "id") || "?"))
      }
    end
  end

  # Each list of nodes in a pipeline's sections, at any depth, by its path.
  defp node_lists(lists) do
    Enum.flat_map(lists, fn {section, nodes} -> nested([section], nodes) end)
  end

  defp nested(path, nodes) when is_list(nodes) do
    if nodes != [] and Enum.all?(nodes, &is_map/1) do
      inner =
        for {node, index} <- Enum.with_index(nodes),
            {key, value} <- node,
            is_list(value),
            found <- nested(path ++ [index, key], value),
            do: found

      [{path, nodes} | inner]
    else
      []
    end
  end

  defp nested(_path, _other), do: []

  defp pivot_in?(nodes),
    do:
      Enum.any?(Node.flatten(nodes, ""), fn {node, _path} ->
        Node.step_kind(node) in @pivots
      end)

  defp without_ids(%{} = node) do
    node
    |> Map.drop(["id", :id, "_eid"])
    |> Map.new(fn {key, value} -> {key, without_ids(value)} end)
  end

  defp without_ids(list) when is_list(list), do: Enum.map(list, &without_ids/1)
  defp without_ids(other), do: other

  defp covered?(place, covered) do
    Enum.any?(covered, fn other ->
      other.pipeline == place.pipeline and other.path == place.path and
        other.first <= place.first and place.first + place.length <= other.first + other.length
    end)
  end

  defp duplicate([first | _] = places) do
    where = Enum.map_join(places, "; ", &"#{&1.pipeline} (#{Enum.join(&1.ids, ", ")})")

    finding(
      "duplicate_steps",
      "info",
      first.pipeline,
      "#{first.length} steps are the same, ids aside, in #{length(places)} places: #{where}. " <>
        "A candidate for extract_pipeline"
    )
  end

  # A store some place `has` and no place `lacks` (read and never written,
  # or written and never read), anywhere in the tenant.
  defp store_check(%{pipelines: pipelines}, has, lacks) do
    {:ok, %{names: rows}} = Explore.references(pipelines, [], "store", nil)
    severity = if lacks == "write", do: "error", else: "info"

    detail =
      if lacks == "write",
        do: "is read here, and no pipeline writes it: every read misses",
        else: "is written here, and no pipeline reads it"

    for row <- rows,
        is_binary(row.name),
        Map.get(row, has, 0) > 0,
        Map.get(row, lacks, 0) == 0,
        pipeline <- row.pipelines do
      finding(
        if(lacks == "write", do: "store_never_written", else: "store_never_read"),
        severity,
        pipeline,
        "Store \"#{row.name}\" #{detail}"
      )
    end
  end

  defp stale(stub, test, by_id) do
    pipeline_id = to_string(field(stub, :pipeline_id) || test.pipeline_id)
    step_id = field(stub, :step_id)

    case Map.get(by_id, pipeline_id) do
      nil ->
        "a call in a pipeline that no longer exists"

      pipeline ->
        ids = for {_path, step} <- Walk.steps(lists(pipeline)), do: Walk.step_id(step)

        if step_id in ids,
          do: nil,
          else: "step \"#{step_id}\" of #{pipeline.name}, which has no such step"
    end
  end

  defp finding(check, severity, pipeline, detail),
    do: %{check: check, severity: severity, pipeline: pipeline, detail: detail}

  defp field(map, key), do: Map.get(map, key) || Map.get(map, Atom.to_string(key))

  defp lists(pipeline), do: Map.new(Flow.keys(), &{&1, Flow.get(pipeline, &1)})
end
