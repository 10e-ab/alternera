defmodule Alternera.Pipelines.PhasePlace do
  @moduledoc """
  Whether a phase may run in the connection's own process
  (`Proxy.Streaming.PhaseTask.inline/1`) instead of the process the HTTP/1.1
  connection keeps for its phases (`PhaseTask.kept/2`).

  Nothing can stop a step in the connection's process, so a phase runs there
  only when every step it may reach promises to return in time and to leave
  nothing behind (`Plugin.inline?/2`, kept on the prepared step as
  `inline?`), or has a task of its own the runner kills (`run_in_task?`).
  A promise covers the step's Close too. What such a step may have to wait for
  ends with its time through `Alternera.StepWait`.
  Every step means the phase's own, those of a Choice's branches and a Try's
  catches, On error's, and those of the pipelines a Call runs. Any other
  container and any other construct (a cache, a Throttle, a For each) keeps
  the kept process, and so does a phase whose body is coded, in a file or
  over the inline threshold: its garbage would be the connection's.

  The later phases know the applied pipelines and ask them
  (`phase_inline?/4`). Before the request decision nothing has matched, so
  the question goes to an index of the hosts of the pipelines that need the
  process (`decision/3`), built once per change of the tenant's pipelines or
  of its evaluation mode (`learn/1`).

  A step that made no promise may still be reached inline, when the pipelines
  are saved between the question and the run. The runner then runs that step
  in a task of its own (`Runner`'s `invoke/4`), so no plugin's step runs where
  it cannot be stopped without having said so; a container's own wait then
  ends at its own timeout. A step whose variables, step outputs or inputs are
  large gets a task too (`large_values?/1`): its promise is about settings and
  a message of bounded size.
  """

  alias Alternera.BodyStorage
  alias Alternera.HostPattern
  alias Alternera.Pipelines.Engine
  alias Alternera.Pipelines.Evaluator
  alias Alternera.Pipelines.Node
  alias Alternera.Pipelines.Private
  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.SimulatedCall
  alias Alternera.Pipelines.StepKinds
  alias Alternera.Plugin.Body

  require Body
  require Logger

  @type phase :: :request | :request_body | :response | :response_body

  @typedoc "The body a phase works on, with its Content-Encoding, or nil for a head phase."
  @type body :: {binary() | Body.t(), String.t() | nil} | nil

  @inline_key {__MODULE__, :inline}

  @doc """
  Whether phases may run inline at all on this installation
  (`config :alternera, :inline_pipeline_phases`, default true): false keeps
  every phase in the kept process.
  """
  @spec enabled?() :: boolean()
  def enabled?, do: Alternera.ScopedEnv.get(:inline_pipeline_phases, true) != false

  @doc "The process dictionary entries of a phase that runs inline."
  @spec pdict_entries() :: [{term(), true}]
  def pdict_entries, do: [{@inline_key, true}]

  @doc "Whether the calling process is running a phase inline."
  @spec inline?() :: boolean()
  def inline?, do: Process.get(@inline_key) == true

  @values [:vars, :steps, :input, :context, :error]

  @doc """
  Whether the values a step's view carries beside the bodies (its variables,
  the earlier steps' outputs, its inputs, the context and the error) are over
  the inline threshold together. The count stops there.
  """
  @spec large_values?(map()) :: boolean()
  def large_values?(%{view: %{} = view}) do
    Enum.reduce(@values, BodyStorage.inline_threshold(), fn key, left ->
      if left < 0, do: left, else: spend(Map.get(view, key), left)
    end) < 0
  end

  def large_values?(_context), do: false

  @term_bytes 16

  defp spend(_term, left) when left < 0, do: left
  defp spend(term, left) when is_binary(term), do: left - byte_size(term)
  defp spend([head | tail], left), do: spend(tail, spend(head, left - @term_bytes))

  defp spend(%{} = map, left) do
    Enum.reduce_while(:maps.to_list(map), left, fn {key, value}, left ->
      left = spend(value, spend(key, left - @term_bytes))
      if left < 0, do: {:halt, left}, else: {:cont, left}
    end)
  end

  defp spend(tuple, left) when is_tuple(tuple), do: spend(Tuple.to_list(tuple), left)
  defp spend(_term, left), do: left - @term_bytes

  # ── the request decision ───────────────────────────────────────────────

  @doc """
  Where the decision for `request` runs: `:inline`, `:process`, or
  `:unknown` when the tenant's index is not built, which is `:process` for
  this request, after which the caller has it built (`learn_later/1`).

  Only the tenant's live pipelines have an index: a draft, an environment
  with a set of its own, a trigger's given pipelines, a pinned compiled
  version and a simulated call are decided in the process.
  """
  @spec decision(map(), String.t() | nil, keyword()) :: :inline | :process | :unknown
  def decision(request, tenant_id, opts) when is_binary(tenant_id) do
    if enabled?() and not Keyword.has_key?(opts, :candidate_pipelines) and
         is_nil(Keyword.get(opts, :compiled_version_override)) and
         Engine.serves_live?(request) and is_nil(SimulatedCall.pipeline(request)),
       do: host_place(tenant_id, Map.get(request, :host)),
       else: :process
  end

  def decision(_request, _tenant_id, _opts), do: :process

  defp host_place(tenant_id, host) do
    case :ets.lookup(:pipelines_cache, index_key(tenant_id)) do
      [{_key, {:index, mode, index}}] ->
        cond do
          mode != Evaluator.get_evaluation_mode(tenant_id) -> :unknown
          HostPattern.Index.any_for?(index, host) -> :process
          true -> :inline
        end

      [{_key, entry}] ->
        if held?(entry), do: :process, else: :unknown

      [] ->
        :unknown
    end
  rescue
    ArgumentError -> :process
  end

  # An entry that is no index: one process is building it, or it could not be
  # kept and is not tried again until a time (`@retry_ms`).
  defp held?({:building, builder}), do: Process.alive?(builder)
  defp held?({:retry_at, at}), do: System.monotonic_time(:millisecond) < at

  # Removed with the tenant's other host entries
  # (`Evaluator.invalidate_host_pipelines_cache/1`) by every change of its
  # pipelines.
  defp index_key(tenant_id), do: {tenant_id, :host_has_pipelines, :process_index}

  @retry_ms 1_000

  @doc """
  `learn/1` in a task of its own, so that the request that found no index does
  not wait for it: the build may read and prepare all of the tenant's
  pipelines.
  """
  @spec learn_later(String.t()) :: :ok
  def learn_later(tenant_id) do
    pdict = Engine.instance_pdict_entries()

    start =
      try do
        Task.Supervisor.start_child(Alternera.TaskSupervisor, fn ->
          Enum.each(pdict, fn {key, value} -> Process.put(key, value) end)
          learn(tenant_id)
        end)
      catch
        :exit, reason -> {:error, reason}
      end

    with {:error, reason} <- start do
      Logger.error(
        "Could not start working out which hosts of tenant #{tenant_id} decide inline: " <>
          inspect(reason)
      )
    end

    :ok
  end

  @doc """
  Builds the index of the hosts whose pipelines need the process, for the
  tenant's evaluation mode, from the list the engine caches. One process
  builds it at a time and the others do not wait for it. A compiled tenant's
  requests do not read that list, so for one the build may read the database.

  A compiled module that was built from other revisions than the list holds
  (a save since the compile) runs pipelines the list does not describe, so
  every host of the tenant needs the process until it is compiled again.
  """
  @spec learn(String.t()) :: :ok
  def learn(tenant_id) do
    key = index_key(tenant_id)
    mode = Evaluator.get_evaluation_mode(tenant_id)
    claim = {key, {:building, self()}}

    if claim(key, claim, mode) do
      kept? =
        try do
          build(tenant_id, key, mode)
        catch
          kind, reason ->
            Logger.error(
              "Could not work out which hosts of tenant #{tenant_id} decide inline: " <>
                Exception.format(kind, reason, __STACKTRACE__)
            )

            false
        end

      # Only the claim: an index that was kept took its place, and a change
      # of the pipelines has removed it.
      if not kept? and :ets.lookup(:pipelines_cache, key) == [claim] do
        :ets.insert(
          :pipelines_cache,
          {key, {:retry_at, System.monotonic_time(:millisecond) + @retry_ms}}
        )
      end

      :ets.delete_object(:pipelines_cache, claim)
    end

    :ok
  end

  defp claim(key, claim, mode) do
    case :ets.lookup(:pipelines_cache, key) do
      [] -> :ets.insert_new(:pipelines_cache, claim)
      [{_key, {:index, ^mode, _index}}] -> false
      [{_key, {:index, _other_mode, _index}} = old] -> replace(old, claim)
      [{_key, entry} = old] -> not held?(entry) and replace(old, claim)
    end
  end

  defp replace(old, claim) do
    :ets.delete_object(:pipelines_cache, old)
    :ets.insert_new(:pipelines_cache, claim)
  end

  defp build(tenant_id, key, mode) do
    case Engine.read_tenant_pipelines(tenant_id) do
      {:ok, pipelines} ->
        entries = if describes?(pipelines, mode), do: entries(pipelines), else: [{nil, true}]
        index = HostPattern.Index.build(entries)
        Evaluator.keep_host_index(tenant_id, key, {:index, mode, index}, pipelines)

      :unread ->
        false
    end
  end

  # A pipeline that goes on to the next may move the request to another host,
  # whose pipelines are then matched too (`Evaluator`'s cascade): one that
  # can needs the process as soon as any pipeline does.
  defp entries(pipelines) do
    # A private pipeline matches no host (`Pipelines.Private`).
    public = Enum.reject(pipelines, &Private.private?/1)

    case Enum.split_with(public, &needs_process?(&1, :request)) do
      {[], _others} ->
        []

      {needing, others} ->
        for pipeline <- needing ++ Enum.filter(others, &may_move?/1),
            do: {pipeline[:host_pattern], true}
    end
  end

  # A module compiled before pipelines had revisions has none to compare.
  defp describes?(pipelines, {:compiled, module, _version}) do
    compiled = Enum.reject(module.pipelines_metadata(), &(&1["enabled"] == false))

    Enum.all?(compiled, & &1["revision"]) and
      revisions(compiled, "id", "revision") == revisions(pipelines, :id, :revision)
  end

  defp describes?(_pipelines, _interpreted), do: true

  defp revisions(pipelines, id, revision),
    do: pipelines |> Enum.map(&{to_string(&1[id]), &1[revision]}) |> Enum.sort()

  defp may_move?(pipeline) do
    match?(%{kind: :continue}, Runner.pivot(pipeline)) and
      (Runner.section_nodes(pipeline, :request) ++ error_nodes(pipeline))
      |> Node.steps_in()
      |> Enum.any?(&may_write_url?/1)
  end

  defp may_write_url?(%{disabled: true}), do: false
  # A called pipeline's steps write the caller's request.
  defp may_write_url?(%{construct: construct}) when not is_nil(construct), do: true
  defp may_write_url?(%{module: nil}), do: false

  defp may_write_url?(%{module: module} = step),
    do: StepKinds.flag(module, :writes_url?, Map.get(step, :opts), Map.get(step, :adapter))

  # ── the later phases ───────────────────────────────────────────────────

  @doc """
  Whether `phase` of the applied `pipelines` may run inline on `body`, within
  `exchange`, whose kept request body a response step may read.
  """
  @spec phase_inline?([map()], phase(), body(), map() | nil) :: boolean()
  def phase_inline?(pipelines, phase, body, exchange) do
    enabled?() and small?(body) and not request_body_in_file?(exchange) and
      not Enum.any?(reached(phase, pipelines), fn phase ->
        Enum.any?(pipelines, &needs_process?(&1, phase))
      end)
  end

  # An answer a pipeline makes in the response head phase gets the body steps
  # of the pipelines outside it in that same phase (`Runner`'s
  # `body_on_answer/2`).
  defp reached(:response, [_one, _more | _]), do: [:response, :response_body]
  defp reached(phase, _pipelines), do: [phase]

  @doc "Whether a decoded body read for the decision is small enough to decide on inline."
  @spec small?(body()) :: boolean()
  def small?(nil), do: true

  def small?({body, coding}) when coding in [nil, "", "identity"] do
    body = Body.wrap(body)
    not Body.file?(body) and Body.size(body) <= BodyStorage.inline_threshold()
  end

  def small?(_coded), do: false

  defp request_body_in_file?(%{request_body: body}) when Body.is_body(body),
    do: body |> Body.wrap() |> Body.file?()

  defp request_body_in_file?(_exchange), do: false

  @doc """
  Whether a step `pipeline` may run in `phase` needs a process that can be
  stopped.
  """
  @spec needs_process?(map(), phase()) :: boolean()
  def needs_process?(pipeline, phase) do
    nodes = Runner.section_nodes(pipeline, phase) ++ error_nodes(pipeline)
    nodes = Enum.reject(nodes, &harmless_close?(&1, pipeline))
    waits_at_pivot?(pipeline) or blocks?(nodes, phase, Map.get(pipeline, :callees), 0)
  end

  # A Close, which stands at After's top level, runs its opening step's
  # `leave/3`, so that step's promise is its own.
  defp harmless_close?(%{construct: :close, opts: %{of: of}}, pipeline) do
    case Enum.filter(Runner.steps(pipeline), &(Map.get(&1, :id) == of)) do
      [] -> false
      openers -> Enum.all?(openers, &(Map.get(&1, :inline?) == true))
    end
  end

  defp harmless_close?(_node, _pipeline), do: false

  # A response cache around the Upstream waits for another request's answer
  # and keeps this one's.
  defp waits_at_pivot?(pipeline), do: match?(%{cache: %{}}, Runner.pivot(pipeline))

  defp error_nodes(pipeline), do: Runner.catch_nodes(pipeline) ++ Runner.on_error_nodes(pipeline)

  defp blocks?(nodes, phase, callees, depth),
    do: Enum.any?(nodes, &node_blocks?(&1, phase, callees, depth))

  defp node_blocks?(%{disabled: true}, _phase, _callees, _depth), do: false

  defp node_blocks?(node, phase, callees, depth) do
    case Node.type(node) do
      :step ->
        step_blocks?(node, phase, callees, depth)

      type when type in [:choice, :try] ->
        node
        |> Node.children()
        |> Enum.any?(fn {_segment, nodes} -> blocks?(nodes, phase, callees, depth) end)

      _waits ->
        true
    end
  end

  # A step that could not be prepared fails without running.
  defp step_blocks?(%{error: [_ | _]}, _phase, _callees, _depth), do: false
  defp step_blocks?(%{module: nil}, _phase, _callees, _depth), do: false

  defp step_blocks?(step, phase, callees, depth),
    do: may_run_in?(step, phase) and not harmless?(step, callees, depth)

  # A prepared step has a context for each phase it may run in, a
  # phase-neutral one's and an any-phase one's included.
  defp may_run_in?(_step, :any), do: true
  defp may_run_in?(%{contexts: %{} = contexts}, phase), do: is_map_key(contexts, phase)
  defp may_run_in?(_step, _phase), do: true

  defp harmless?(%{construct: :call} = step, callees, depth) do
    case depth < Runner.max_call_depth() and Runner.needs_callee(step, callees) do
      {:ok, callee} -> callee_harmless?(callee, callees, depth + 1)
      _unknown -> false
    end
  end

  defp harmless?(%{construct: construct}, _callees, _depth) when not is_nil(construct), do: false

  defp harmless?(step, _callees, _depth),
    do: Map.get(step, :inline?) == true or Map.get(step, :run_in_task?) == true

  # Which of a callee's steps run in the caller's phase depends on where the
  # call stands, so all of them count.
  defp callee_harmless?(callee, callees, depth) do
    nodes =
      Runner.callee_nodes(callee, :request) ++
        Runner.callee_nodes(callee, :response) ++ error_nodes(callee)

    not waits_at_pivot?(callee) and
      not blocks?(nodes, :any, Map.get(callee, :callees) || callees, depth)
  end
end
