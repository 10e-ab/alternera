defmodule AlterneraProxy.Pipelines.Explore.StepCosts do
  @moduledoc """
  What each step of a pipeline execution cost, read from its stored
  `summary.steps` (`PipelineExecution`), for the performance tools
  (`Mcp.PipelinePerformanceTools`): the same figures the executions view
  shows on each step row, with no recorded value.

  An entry of `summary.steps` is a node of the pipeline in walk order. A
  step that ran in a later phase keeps that run under the phase's key
  (`request_body`, `response`, `response_body`), so a node's time and
  reductions are its own entry's plus those sub-entries'. A Call step
  records 0 of each and its callee's steps record their own, nested under
  `calls`: they are disjoint, so a node's `total_*` adds its callee's to
  its own. A Request step's outbound calls (`summary.calls`) carry their
  method, status, time and, when the call went through the proxy, the
  exchange it made (`exchange_id`); their time is part of the step's
  (`outbound_us`, as `StepOutcomes.costs/1` counts it). A node's `memory`
  is the most its own process reached and its limit (`peak_bytes`,
  `limit_bytes`) and what it reserved on the held-bytes budget, the
  largest of its runs (`factor`, `reserved_bytes`, with `waited_ms` the
  time all its runs waited in line for memory, and `largest_record_bytes`
  the largest record a Script step run per record from a file met, whose
  claim is a fixed working set, a factor of 1); absent when it has none.

  Keys may be strings (read back from the database) or atoms (built in
  memory); both are read.
  """

  @phases ~w(request request_body response response_body)
  @not_run ~w(skipped disabled)

  @typedoc "One node's costs; `called` only on a Call step that ran its callee."
  @type cost_node :: %{
          required(:id) => String.t() | nil,
          required(:plugin) => String.t() | nil,
          required(:outcome) => String.t() | nil,
          required(:time_us) => non_neg_integer(),
          required(:reductions) => non_neg_integer(),
          optional(atom()) => term()
        }

  @doc "The cost nodes of an execution's `summary`, in walk order."
  @spec tree(map() | nil) :: [cost_node()]
  def tree(%{} = summary), do: nodes(field(summary, "steps"))
  def tree(_summary), do: []

  defp nodes(entries) when is_list(entries),
    do: for(%{} = entry <- entries, do: cost_node(entry))

  defp nodes(_entries), do: []

  defp cost_node(entry) do
    runs = [entry | for(phase <- @phases, %{} = later <- [field(entry, phase)], do: later)]
    called = nodes(field(entry, "calls"))
    outbound = Enum.flat_map(runs, &outbound_calls/1)
    time = sum(runs, &field(&1, "time_us"))
    reductions = sum(runs, &field(&1, "reductions"))

    %{
      id: string(field(entry, "id")),
      plugin: string(field(entry, "plugin")),
      outcome: outcome(runs),
      time_us: time,
      reductions: reductions
    }
    |> put_if(:type, string(field(entry, "type")))
    |> put_if(:branch, string(field(entry, "branch")))
    |> put_if(:phases, phases(runs))
    |> put_if(
      :outbound_us,
      positive(sum(runs, &field(field(&1, "summary") || %{}, "outbound_us")))
    )
    |> put_if(:outbound, if(outbound != [], do: outbound))
    # Work outside the BEAM the reductions leave out (a WebAssembly guest, a
    # plugin host's call): its wall-clock µs and what ran it.
    |> put_if(:outside_us, positive(sum(runs, &field(&1, "outside_us"))))
    |> put_if(:outside, outside_kinds(runs))
    |> put_if(:memory, memory(runs))
    |> put_called(entry, called)
  end

  defp memory(runs) do
    peak = Enum.max_by(runs, &(field(&1, "memory_peak_bytes") || 0), fn -> nil end)
    claim = Enum.max_by(runs, &(field(&1, "memory_claim_bytes") || 0), fn -> nil end)

    %{}
    |> put_if(:peak_bytes, positive_int(field(peak, "memory_peak_bytes")))
    |> put_if(
      :limit_bytes,
      positive_int(field(peak, "memory_peak_bytes")) &&
        positive_int(field(peak, "memory_limit_bytes"))
    )
    |> put_if(
      :factor,
      positive_int(field(claim, "memory_claim_bytes")) &&
        positive_int(field(claim, "memory_factor"))
    )
    |> put_if(:reserved_bytes, positive_int(field(claim, "memory_claim_bytes")))
    |> put_if(:waited_ms, positive(sum(runs, &field(&1, "memory_claim_wait_ms"))))
    |> put_if(:largest_record_bytes, largest_record(runs))
    |> then(&if(&1 == %{}, do: nil, else: &1))
  end

  # A Script run per record from a file claims a fixed working set: the
  # largest record it met says how near a record came to its allowance.
  defp largest_record(runs) do
    runs
    |> Enum.map(&positive_int(field(&1, "largest_record_bytes")))
    |> Enum.reject(&is_nil/1)
    |> Enum.max(fn -> nil end)
  end

  defp positive_int(n) when is_integer(n) and n > 0, do: n
  defp positive_int(_n), do: nil

  defp put_called(node, _entry, []), do: node

  defp put_called(node, entry, called) do
    summary = field(entry, "summary") || %{}
    {time, reductions} = totals(called)

    node
    |> Map.put(:called, %{
      pipeline: string(field(summary, "pipeline_name") || field(summary, "pipeline_id")),
      steps: called
    })
    |> Map.put(:total_time_us, node.time_us + time)
    |> Map.put(:total_reductions, node.reductions + reductions)
  end

  @doc "The nodes' time and reductions, their callees' included: `{time_us, reductions}`."
  @spec totals([cost_node()]) :: {non_neg_integer(), non_neg_integer()}
  def totals(nodes) do
    Enum.reduce(nodes, {0, 0}, fn node, {time, reductions} ->
      {time + Map.get(node, :total_time_us, node.time_us),
       reductions + Map.get(node, :total_reductions, node.reductions)}
    end)
  end

  @doc """
  Every node at any depth with its `path` (the Call steps leading to it,
  then its own id, joined by ` › `), for ranking: `[{path, node}]`.
  """
  @spec flatten([cost_node()], String.t() | nil) :: [{String.t(), cost_node()}]
  def flatten(nodes, prefix \\ nil) do
    Enum.flat_map(nodes, fn node ->
      path = join(prefix, node.id || node.plugin || "?")
      inner = get_in(node, [:called, :steps]) || []
      callee = get_in(node, [:called, :pipeline])
      [{path, node} | flatten(inner, join(path, callee))]
    end)
  end

  defp join(nil, part), do: part
  defp join(prefix, nil), do: prefix
  defp join(prefix, part), do: prefix <> " › " <> part

  @doc "The exchange ids the nodes' outbound calls made through the proxy, at any depth."
  @spec outbound_exchanges([cost_node()]) :: [String.t()]
  def outbound_exchanges(nodes) do
    nodes
    |> flatten()
    |> Enum.flat_map(fn {_path, node} -> Map.get(node, :outbound, []) end)
    |> Enum.map(& &1[:exchange_id])
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
  end

  # The outcome a node ended with: its last run that did something, else
  # its first entry's (a node that never ran reads skipped).
  defp outcome(runs) do
    ran =
      for run <- runs,
          outcome = string(field(run, "outcome")),
          outcome not in @not_run,
          do: outcome

    List.last(ran) || string(field(hd(runs), "outcome"))
  end

  defp phases(runs) do
    case for(
           run <- runs,
           cost?(run),
           phase = string(field(run, "phase")),
           uniq: true,
           do: phase
         ) do
      [] -> nil
      phases -> phases
    end
  end

  defp cost?(run), do: is_integer(field(run, "time_us")) or is_integer(field(run, "reductions"))

  # A Request step's calls: method, status, attempt, time and the exchange
  # a proxied call made. Never the URL, which holds recorded values.
  defp outbound_calls(run) do
    case field(field(run, "summary") || %{}, "calls") do
      calls when is_list(calls) ->
        for %{} = call <- calls do
          %{
            method: string(field(call, "method")),
            status: field(call, "status"),
            attempt: field(call, "attempt"),
            time_us: field(call, "time_us")
          }
          |> put_if(:exchange_id, string(field(call, "exchange_id")))
          |> put_if(:error, string(field(call, "error_type")))
        end

      _none ->
        []
    end
  end

  defp sum(runs, get) do
    runs |> Enum.map(get) |> Enum.filter(&is_integer/1) |> Enum.sum()
  end

  defp positive(0), do: nil
  defp positive(n), do: n

  defp put_if(map, _key, nil), do: map
  defp put_if(map, key, value), do: Map.put(map, key, value)

  defp string(nil), do: nil
  defp string(value) when is_binary(value), do: value
  defp string(value) when is_atom(value), do: Atom.to_string(value)
  defp string(_value), do: nil

  @doc false
  def field(%{} = map, key) when is_binary(key) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, String.to_existing_atom(key))
    end
  rescue
    ArgumentError -> nil
  end

  def field(_value, _key), do: nil

  defp outside_kinds(runs) do
    case runs |> Enum.flat_map(&List.wrap(field(&1, "outside"))) |> Enum.uniq() do
      [] -> nil
      kinds -> Enum.sort(kinds)
    end
  end
end
