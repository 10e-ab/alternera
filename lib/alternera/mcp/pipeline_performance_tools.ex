defmodule Alternera.Mcp.PipelinePerformanceTools do
  @moduledoc """
  Where pipelines spend their time and reductions, per step, so an agent
  can say which step makes an exchange or a pipeline costly instead of
  reading one total per execution.

    * `explain_exchange_performance`: one exchange's pipeline executions as
      step trees with each step's own time, reductions and outbound time,
      a called pipeline's steps nested under its Call step, and the
      exchanges its Request steps made through the proxy followed in turn
      (`Pipelines.Explore.StepCosts`); with the costliest steps ranked.
    * `get_pipeline_performance`: the tenant's pipelines ranked by what
      they cost over a window, from the pipeline metrics
      (`Telemetry.PerformanceMetrics.get_pipeline_metrics/2`), or from the
      executions written when metrics are off
      (`Pipelines.Explore.ExecutionCosts`); for one pipeline, its steps
      ranked from its newest executions, the exchanges their Request
      steps made through the proxy included.
    * `find_costly_exchanges`: the executions with the most reductions or
      step time in a window, to pick an exchange to explain.

  They return counts, times, step ids, plugin names, outcomes and
  exchange ids, never a recorded value: no URL, header, body, variable or
  step output. An execution's error message is left out for that reason
  (it may quote a value); the step that failed and its error type are
  given instead.
  """

  use Ash.Resource,
    domain: Alternera.Mcp,
    authorizers: [Ash.Policy.Authorizer],
    fragments: [Alternera.Mcp.ApiRoutes]

  require Ash.Query

  alias Alternera.Mcp.ErrorLog
  alias Alternera.Partition.UUIDv7
  alias Alternera.Pipelines.Explore
  alias Alternera.Pipelines.Explore.ExecutionCosts
  alias Alternera.Pipelines.Explore.StepCosts
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.PipelineExecution
  alias Alternera.Proxy.TrafficQuery
  alias Alternera.Telemetry.PerformanceMetrics

  @follow_depth 3
  @follow_max 10
  @top 5
  @not_run ~w(skipped disabled)

  json_api do
    type "pipeline-performance"

    routes do
      base "/tenants/:tenant_id"
      route :get, "/pipelines/performance", :get_pipeline_performance
      route :get, "/http-exchanges/costly", :find_costly_exchanges
      route :get, "/http-exchanges/:exchange_id/performance", :explain_exchange_performance
    end
  end

  actions do
    action :explain_exchange_performance, :map do
      description """
      One exchange's pipelines step by step: each step's own time (µs),
      reductions and outbound time, its memory (the peak of its own
      process, and what the proxy reserved for it: the factor times the
      bodies it reads, and how long it waited in line for that memory),
      called pipelines' steps nested, and the exchanges its Request steps
      made through the proxy followed.
      """

      argument :exchange_id, :string do
        description "The exchange's id"
        allow_nil? false
      end

      argument :follow_outbound, :boolean do
        description "Follow the exchanges Request steps made through the proxy (default true)"
        default true
      end

      run fn input, context -> explain(input.arguments, context) end
    end

    action :get_pipeline_performance, :map do
      description """
      Pipelines ranked by cost over a window from the pipeline metrics:
      matched, failed, step time avg/p95 (µs) per side, reductions avg/p95
      and total, step timeouts, Async runs started, Async steps refused
      or skipped at their cap, and inline Async runs that failed
      (async_failed, apart from matched and failed). With pipeline, also its steps ranked from
      its newest executions.
      """

      argument :hours, :integer do
        description "Window in hours (default 24)"
        default 24
        constraints min: 1, max: 720
      end

      argument :sort, :string do
        description "reductions (total, default), time (total), p95, failed or matched"
        default "reductions"
      end

      argument :limit, :integer do
        description "Most pipelines returned (default 20)"
        default 20
        constraints min: 1, max: 200
      end

      argument :pipeline, :string do
        description "One pipeline (name or id): adds its steps' costs"
      end

      argument :sample, :integer do
        description "Executions read for the steps' costs (default 200)"
        default 200
        constraints min: 10, max: 1000
      end

      run fn input, context -> performance(input.arguments, context) end
    end

    action :find_costly_exchanges, :map do
      description """
      The pipeline executions with the most reductions or step time in a
      window, costliest first, to pick an exchange for
      explain_exchange_performance.
      """

      argument :hours, :integer do
        description "Window in hours (default 24)"
        default 24
        constraints min: 1, max: 168
      end

      argument :by, :string do
        description "reductions (default) or time"
        default "reductions"
      end

      argument :pipeline, :string do
        description "Only this pipeline (name or id)"
      end

      argument :limit, :integer do
        description "Most executions returned (default 10)"
        default 10
        constraints min: 1, max: 50
      end

      run fn input, context -> costly(input.arguments, context) end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy action([
             :explain_exchange_performance,
             :get_pipeline_performance,
             :find_costly_exchanges
           ]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}
    end
  end

  # -- explain_exchange_performance ----------------------------------------

  @doc false
  def explain(arguments, context) do
    exchange_id = String.trim(arguments.exchange_id)

    with :ok <- tenant(context),
         :ok <- uuid(exchange_id),
         {:ok, names} <- pipeline_names(context),
         {:ok, executions} <- executions_of(exchange_id, context) do
      case executions do
        [] ->
          {:error,
           "No pipeline execution is recorded for exchange #{exchange_id} (no pipeline " <>
             "matched it, its executions were not written, or it is past retention)"}

        executions ->
          main = exchange_view(exchange_id, executions, names)

          followed =
            if Map.get(arguments, :follow_outbound, true),
              do: follow(main, names, context),
              else: []

          {:ok, explained(main, followed)}
      end
    end
  end

  defp explained(main, followed) do
    ranked =
      Enum.flat_map([main | followed], fn view ->
        for {path, node} <- view.flat, do: {join_via(view.via, path), node}
      end)

    %{
      exchange_id: main.exchange_id,
      totals: main.totals,
      pipelines: main.pipelines,
      top_reductions: top(ranked, :reductions),
      top_time: top(ranked, :time_us)
    }
    |> put_if(:outbound_exchanges, outbound_views(followed))
    |> put_if(:not_shown, positive(main.not_shown))
    |> Map.put(
      :note,
      "time_us and reductions are each step's own; a Call step's are its callee's steps' " <>
        "(total_*). outbound_us is part of the step's time, waiting on calls outside. " <>
        "memory: peak_bytes of the step's own process and its limit_bytes; reserved_bytes " <>
        "is what the held-bytes budget reserved for it, factor times the bodies it reads, " <>
        "and waited_ms how long it waited in line for that memory. " <>
        "An outbound exchange's costs are its own pipelines', not added to this exchange's totals. " <>
        "outside_us and outside: work a step ran outside the BEAM (a WebAssembly guest, a plugin " <>
        "host's call), in wall-clock µs, which its reductions do not count: compare such steps on " <>
        "time, not reductions."
    )
  end

  defp outbound_views([]), do: nil

  defp outbound_views(followed) do
    for view <- followed do
      %{
        exchange_id: view.exchange_id,
        via: view.via,
        totals: view.totals,
        pipelines: view.pipelines
      }
    end
  end

  defp join_via(nil, path), do: path
  defp join_via(via, path), do: via <> " → " <> path

  # The costliest steps by path: a step that ran more than once (a For
  # each's iterations) adds its runs up and says how many.
  defp top(ranked, key) do
    ranked
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.map(fn {path, nodes} ->
      %{
        step: path,
        plugin: hd(nodes).plugin,
        reductions: nodes |> Enum.map(& &1.reductions) |> Enum.sum(),
        time_us: nodes |> Enum.map(& &1.time_us) |> Enum.sum()
      }
      |> put_if(
        :outbound_us,
        nodes |> Enum.map(&Map.get(&1, :outbound_us, 0)) |> Enum.sum() |> positive()
      )
      |> put_if(:runs, if(length(nodes) > 1, do: length(nodes)))
    end)
    |> Enum.filter(&(Map.fetch!(&1, key) > 0))
    |> Enum.sort_by(&{-Map.fetch!(&1, key), &1.step})
    |> Enum.take(@top)
  end

  defp exchange_view(exchange_id, executions, names, via \\ nil) do
    rows =
      for execution <- executions do
        name = pipeline_name(execution.pipeline_id, names)
        tree = StepCosts.tree(execution.summary)
        {time, reductions} = StepCosts.totals(tree)
        {shown, hidden} = prune(tree)
        flat = for {path, node} <- StepCosts.flatten(tree), do: {name <> " › " <> path, node}

        row =
          %{
            pipeline: name,
            matched: execution.conditions_matched,
            success: execution.success,
            step_time_us: time,
            reductions: execution.reductions || reductions,
            steps: shown
          }
          |> put_if(:outbound_us, outbound_us(tree))
          |> put_if(:outside_us, Map.get(execution, :outside_us))
          |> put_if(:outside, Map.get(execution, :outside_kinds))
          |> put_if(:status_code, execution.status_code)
          |> put_if(:failed_step, failed_step(tree))

        {row, flat, hidden, StepCosts.outbound_exchanges(tree), tree}
      end

    pipelines = Enum.map(rows, &elem(&1, 0))

    %{
      exchange_id: exchange_id,
      via: via,
      pipelines: pipelines,
      flat: Enum.flat_map(rows, &elem(&1, 1)),
      not_shown: rows |> Enum.map(&elem(&1, 2)) |> Enum.sum(),
      outbound: rows |> Enum.flat_map(&elem(&1, 3)) |> Enum.uniq(),
      paths:
        rows |> Enum.flat_map(fn {row, _, _, _, tree} -> outbound_paths(row.pipeline, tree) end),
      totals: %{
        pipelines: length(pipelines),
        step_time_us: pipelines |> Enum.map(& &1.step_time_us) |> Enum.sum(),
        reductions: pipelines |> Enum.map(&(&1.reductions || 0)) |> Enum.sum(),
        outbound_us: pipelines |> Enum.map(&Map.get(&1, :outbound_us, 0)) |> Enum.sum()
      }
    }
  end

  # The step path each outbound exchange was made from.
  defp outbound_paths(pipeline, tree) do
    for {path, node} <- StepCosts.flatten(tree),
        %{exchange_id: id} <- Map.get(node, :outbound, []),
        is_binary(id),
        do: {id, pipeline <> " › " <> path}
  end

  defp outbound_us(tree) do
    tree
    |> StepCosts.flatten()
    |> Enum.map(fn {_path, node} -> Map.get(node, :outbound_us, 0) end)
    |> Enum.sum()
    |> positive()
  end

  defp failed_step(tree) do
    Enum.find_value(StepCosts.flatten(tree), fn {path, node} ->
      if node.outcome == "failed", do: path
    end)
  end

  # Nodes that cost nothing and did not fail (a skipped step, a container
  # that only chose a branch) are left out and counted.
  defp prune(nodes) do
    Enum.reduce(nodes, {[], 0}, fn node, {kept, hidden} ->
      case get_in(node, [:called, :steps]) do
        nil ->
          if costless?(node), do: {kept, hidden + 1}, else: {kept ++ [node], hidden}

        steps ->
          {inner, inner_hidden} = prune(steps)
          {kept ++ [put_in(node, [:called, :steps], inner)], hidden + inner_hidden}
      end
    end)
  end

  defp costless?(node),
    do:
      node.time_us == 0 and node.reductions == 0 and not Map.has_key?(node, :outbound) and
        node.outcome != "failed"

  # The exchanges outbound calls made through the proxy, breadth first, at
  # most @follow_max of them and @follow_depth deep.
  defp follow(main, names, context) do
    queue = for id <- main.outbound, do: {id, via(main, id), 1}
    do_follow(queue, MapSet.new([main.exchange_id]), names, context, [])
  end

  defp do_follow([], _seen, _names, _context, acc), do: Enum.reverse(acc)

  defp do_follow(_queue, _seen, _names, _context, acc) when length(acc) >= @follow_max,
    do: Enum.reverse(acc)

  defp do_follow([{id, via, depth} | rest], seen, names, context, acc) do
    if MapSet.member?(seen, id) do
      do_follow(rest, seen, names, context, acc)
    else
      seen = MapSet.put(seen, id)

      case executions_of(id, context) do
        {:ok, [_ | _] = executions} ->
          view = exchange_view(id, executions, names, via)

          next =
            if depth < @follow_depth,
              do: for(next_id <- view.outbound, do: {next_id, via(view, next_id), depth + 1}),
              else: []

          do_follow(rest ++ next, seen, names, context, [view | acc])

        _none_or_error ->
          do_follow(rest, seen, names, context, acc)
      end
    end
  end

  defp via(view, id) do
    path =
      Enum.find_value(view.paths, fn {exchange_id, path} -> if exchange_id == id, do: path end)

    join_via(view.via, path || "?")
  end

  defp executions_of(exchange_id, context) do
    floor = TrafficQuery.id_floor_for(exchange_id)

    # A called pipeline's row is left out: its costs are its caller's Call
    # step's, already in the caller's (`PipelineExecution.called?/1`).
    PipelineExecution
    |> Ash.Query.filter(exchange_id == ^exchange_id and id >= ^floor and not called)
    |> Ash.Query.sort(id: :asc)
    |> Ash.Query.limit(50)
    |> Ash.read(actor: Map.get(context, :actor), tenant: context.tenant)
    |> case do
      {:ok, executions} ->
        {:ok, executions}

      {:error, error} ->
        ErrorLog.log("read the pipeline executions of exchange #{exchange_id}", error)
        {:error, "The pipeline executions of exchange #{exchange_id} could not be read"}
    end
  end

  # -- get_pipeline_performance --------------------------------------------

  @sorts ~w(reductions time p95 failed matched)

  @doc false
  def performance(arguments, context) do
    hours = Map.get(arguments, :hours) || 24
    sort = Map.get(arguments, :sort) || "reductions"
    from = DateTime.add(DateTime.utc_now(), -hours, :hour)

    with :ok <- tenant(context),
         :ok <- one_of(sort, @sorts, "sort"),
         {:ok, pipelines} <- read_pipelines(context),
         {:ok, focus} <- focus(Map.get(arguments, :pipeline), pipelines) do
      names = Map.new(pipelines, &{to_string(&1.id), &1.name})

      with {:ok, source, ranked} <- ranked_rows(context.tenant, from, names) do
        rows =
          ranked
          |> Enum.filter(&(focus == nil or &1.pipeline_id == to_string(focus.id)))
          |> Enum.sort_by(&sort_key(&1, sort))
          |> Enum.take(Map.get(arguments, :limit) || 20)

        %{hours: hours, sort: sort, source: source, pipelines: rows}
        |> put_if(:note, source_note(source, ranked))
        |> put_steps(focus, from, Map.get(arguments, :sample) || 200, names, context)
      end
    end
  end

  # The pipeline metrics when they have the window, else the executions
  # written in it (metrics off or not licensed).
  defp ranked_rows(tenant_id, from, names) do
    case metric_rows(tenant_id, from, names) do
      [] ->
        with {:ok, rows} <- ExecutionCosts.by_pipeline(tenant_id, from) do
          {:ok, "executions", Enum.map(rows, &execution_row(&1, names))}
        end

      rows ->
        {:ok, "metrics", rows}
    end
  end

  defp execution_row(row, names) do
    id = to_string(row.pipeline_id)

    row
    |> Map.merge(%{
      pipeline: Map.get(names, id) || id,
      pipeline_id: id,
      matched: row.executions,
      time_total_us: row.step_time_avg_us * row.executions
    })
    |> Map.delete(:executions)
  end

  defp source_note("executions", []),
    do: "No pipeline matched in the window (no metrics and no execution written)."

  defp source_note("executions", _rows),
    do:
      "From the executions written (pipeline metrics are off): matched counts the " <>
        "executions written, which may be sampled; step_time is both sides together."

  defp source_note("metrics", _rows), do: nil

  defp metric_rows(tenant_id, from, names) do
    for row <- PerformanceMetrics.get_pipeline_metrics(tenant_id, from: from) do
      id = to_string(row.pipeline_id)
      time_avg = (row.request_avg || 0) + (row.response_avg || 0)

      %{
        pipeline: Map.get(names, id) || row.pipeline_name || id,
        pipeline_id: id,
        matched: row.matched,
        failed: row.failed,
        request_avg_us: round_number(row.request_avg),
        request_p95_us: round_number(row.request_p95),
        response_avg_us: round_number(row.response_avg),
        response_p95_us: round_number(row.response_p95),
        time_total_us: round(time_avg * row.matched),
        reductions_avg: round_number(row.reductions_avg),
        reductions_p95: round_number(row.reductions_p95),
        reductions_total: round((row.reductions_avg || 0) * row.matched)
      }
      |> put_if(:timeouts, positive(Map.get(row, :timeouts, 0)))
      |> put_if(:step_timeouts, step_timeouts(Map.get(row, :step_timeouts, [])))
      |> put_if(:async_started, positive(row.async_started))
      |> put_if(:async_refused, positive(row.async_refused))
      |> put_if(:async_skipped, positive(row.async_skipped))
      |> put_if(:async_failed, positive(row.async_failed))
    end
  end

  defp step_timeouts([]), do: nil
  defp step_timeouts(rows), do: Enum.take(rows, 3)

  defp sort_key(row, "reductions"), do: {-row.reductions_total, row.pipeline}
  defp sort_key(row, "time"), do: {-row.time_total_us, row.pipeline}
  defp sort_key(row, "p95"), do: {-worst_time(row), row.pipeline}
  defp sort_key(row, "failed"), do: {-row.failed, row.pipeline}
  defp sort_key(row, "matched"), do: {-row.matched, row.pipeline}

  defp worst_time(%{step_time_max_us: max}), do: max
  defp worst_time(row), do: max(row.request_p95_us, row.response_p95_us)

  defp focus(nil, _pipelines), do: {:ok, nil}
  defp focus(name, pipelines), do: Explore.find_pipeline(pipelines, name)

  defp put_steps(result, nil, _from, _sample, _names, _context), do: {:ok, result}

  defp put_steps(result, pipeline, from, sample, names, context) do
    PipelineExecution
    |> Ash.Query.for_read(:by_pipeline, %{pipeline_id: pipeline.id})
    |> Ash.Query.filter(id >= ^UUIDv7.from_datetime(from) and conditions_matched == true)
    |> Ash.Query.select([:id, :summary])
    |> Ash.Query.limit(sample)
    |> Ash.read(actor: Map.get(context, :actor), tenant: context.tenant)
    |> case do
      {:ok, executions} ->
        own = Enum.flat_map(executions, &StepCosts.flatten(StepCosts.tree(&1.summary)))
        outbound = outbound_nodes(own, from, names, context)

        {:ok,
         Map.merge(result, %{
           pipeline: pipeline.name,
           sampled_executions: length(executions),
           steps: step_stats(own ++ outbound)
         })
         |> put_if(:outbound_executions, positive(length(Enum.uniq_by(outbound, &elem(&1, 2)))))}

      {:error, error} ->
        ErrorLog.log("read the executions of pipeline #{pipeline.id} for its step costs", error)
        {:error, "The executions of pipeline #{pipeline.name} could not be read"}
    end
  end

  @outbound_max 200

  # The steps of the exchanges the sampled executions' Request steps made
  # through the proxy (one level), each under the path of the step that
  # made it: `fetch → parts api › map-parts`.
  defp outbound_nodes(own, from, names, context) do
    via =
      for {path, node} <- own,
          %{exchange_id: id} <- Map.get(node, :outbound, []),
          is_binary(id),
          into: %{},
          do: {id, path}

    case via |> Map.keys() |> Enum.take(@outbound_max) do
      [] ->
        []

      ids ->
        PipelineExecution
        |> Ash.Query.filter(exchange_id in ^ids and id >= ^UUIDv7.from_datetime(from))
        |> Ash.Query.select([:id, :pipeline_id, :exchange_id, :summary])
        |> Ash.read(actor: Map.get(context, :actor), tenant: context.tenant)
        |> case do
          {:ok, executions} ->
            for execution <- executions,
                prefix =
                  Map.fetch!(via, to_string(execution.exchange_id)) <>
                    " → " <> pipeline_name(execution.pipeline_id, names),
                {path, node} <- StepCosts.flatten(StepCosts.tree(execution.summary)),
                do: {prefix <> " › " <> path, node, execution.id}

          {:error, error} ->
            ErrorLog.log("read the outbound exchanges' executions for step costs", error)
            []
        end
    end
  end

  # Each step's (at any depth, a callee's under its Call step's path, an
  # outbound exchange's under the Request step's) cost over the sampled
  # executions it ran in, costliest first.
  defp step_stats(flat) do
    flat = Enum.map(flat, fn entry -> {elem(entry, 0), elem(entry, 1)} end)

    total =
      flat
      |> Enum.reject(fn {_path, node} -> Map.has_key?(node, :called) end)
      |> Enum.map(fn {_path, node} -> node.reductions end)
      |> Enum.sum()

    flat
    |> Enum.reject(fn {_path, node} ->
      (node.outcome in @not_run and node.time_us == 0) or Map.has_key?(node, :called)
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.map(fn {path, nodes} -> stat(path, nodes, total) end)
    |> Enum.reject(&(&1.reductions_total == 0 and &1.time_avg_us == 0))
    |> Enum.sort_by(&{-&1.reductions_total, &1.step})
    |> Enum.take(30)
  end

  defp stat(path, nodes, total) do
    times = Enum.map(nodes, & &1.time_us)
    reductions = Enum.map(nodes, & &1.reductions)
    sum = Enum.sum(reductions)

    %{
      step: path,
      plugin: hd(nodes).plugin,
      runs: length(nodes),
      time_avg_us: div(Enum.sum(times), length(nodes)),
      time_p95_us: p95(times),
      time_max_us: Enum.max(times),
      reductions_avg: div(sum, length(nodes)),
      reductions_p95: p95(reductions),
      reductions_max: Enum.max(reductions),
      reductions_total: sum,
      reductions_share: if(total > 0, do: Float.round(sum * 100 / total, 1), else: 0.0)
    }
    |> put_if(:failed, positive(Enum.count(nodes, &(&1.outcome == "failed"))))
    |> put_if(:outbound_avg_us, outbound_avg(nodes))
  end

  defp outbound_avg(nodes) do
    case for(%{outbound_us: us} <- nodes, do: us) do
      [] -> nil
      list -> div(Enum.sum(list), length(nodes))
    end
  end

  defp p95(values) do
    sorted = Enum.sort(values)
    Enum.at(sorted, max(0, ceil(length(sorted) * 0.95) - 1))
  end

  # -- find_costly_exchanges -----------------------------------------------

  @doc false
  def costly(arguments, context) do
    hours = Map.get(arguments, :hours) || 24
    by = Map.get(arguments, :by) || "reductions"
    floor = DateTime.utc_now() |> DateTime.add(-hours, :hour) |> UUIDv7.from_datetime()

    with :ok <- tenant(context),
         :ok <- one_of(by, ~w(reductions time), "by"),
         {:ok, pipelines} <- read_pipelines(context),
         {:ok, focus} <- focus(Map.get(arguments, :pipeline), pipelines) do
      names = Map.new(pipelines, &{to_string(&1.id), &1.name})
      sort = if by == "time", do: :step_time_us, else: :reductions

      PipelineExecution
      |> Ash.Query.filter(id >= ^floor and conditions_matched == true)
      |> filter_present(sort)
      |> filter_pipeline(focus)
      |> Ash.Query.sort([{sort, :desc}])
      |> Ash.Query.limit(Map.get(arguments, :limit) || 10)
      |> Ash.Query.select([
        :id,
        :pipeline_id,
        :exchange_id,
        :reductions,
        :outside_us,
        :outside_kinds,
        :step_time_us,
        :execution_time_us,
        :status_code,
        :success
      ])
      |> Ash.read(actor: Map.get(context, :actor), tenant: context.tenant)
      |> case do
        {:ok, executions} ->
          {:ok,
           %{
             hours: hours,
             by: by,
             executions:
               for e <- executions do
                 %{
                   exchange_id: e.exchange_id && to_string(e.exchange_id),
                   pipeline: pipeline_name(e.pipeline_id, names),
                   reductions: e.reductions,
                   step_time_us: e.step_time_us,
                   status_code: e.status_code,
                   success: e.success
                 }
                 # Work outside the BEAM the reductions leave out.
                 |> put_if(:outside_us, e.outside_us)
                 |> put_if(:outside, e.outside_kinds)
               end
           }}

        {:error, error} ->
          ErrorLog.log("read the costliest pipeline executions", error)
          {:error, "The pipeline executions could not be read"}
      end
    end
  end

  defp filter_present(query, :reductions), do: Ash.Query.filter(query, not is_nil(reductions))
  defp filter_present(query, :step_time_us), do: Ash.Query.filter(query, not is_nil(step_time_us))

  # With no pipeline named, an exchange once: a called pipeline's row is a
  # part of its caller's costs (`PipelineExecution.called?/1`).
  defp filter_pipeline(query, nil), do: Ash.Query.filter(query, not called)

  defp filter_pipeline(query, pipeline),
    do: Ash.Query.filter(query, pipeline_id == ^pipeline.id)

  # -- shared --------------------------------------------------------------

  defp tenant(%{tenant: tenant}) when is_binary(tenant), do: :ok
  defp tenant(_context), do: {:error, "This tool needs a tenant"}

  defp uuid(id) do
    case Ecto.UUID.cast(id) do
      {:ok, _uuid} -> :ok
      :error -> {:error, "#{inspect(id)} is not an exchange id"}
    end
  end

  defp one_of(value, allowed, name) do
    if value in allowed,
      do: :ok,
      else: {:error, "#{name} must be one of #{Enum.join(allowed, ", ")}, not #{inspect(value)}"}
  end

  defp read_pipelines(context) do
    case Ash.read(Pipeline, actor: Map.get(context, :actor), tenant: context.tenant) do
      {:ok, pipelines} ->
        {:ok, pipelines}

      {:error, error} ->
        ErrorLog.log("read the pipelines for the performance tools", error)
        {:error, "Could not read the pipelines"}
    end
  end

  defp pipeline_names(context) do
    with {:ok, pipelines} <- read_pipelines(context),
         do: {:ok, Map.new(pipelines, &{to_string(&1.id), &1.name})}
  end

  defp pipeline_name(id, names), do: Map.get(names, to_string(id)) || to_string(id)

  defp round_number(nil), do: 0
  defp round_number(value) when is_float(value), do: round(value)
  defp round_number(value), do: value

  defp positive(0), do: nil
  defp positive(n), do: n

  defp put_if(map, _key, nil), do: map
  defp put_if(map, key, value), do: Map.put(map, key, value)
end
