defmodule ReactiveProxy.Plugins.Script.Sandbox do
  @moduledoc """
  Runs one Script call in a process of its own, with limits. Scripts are
  written by tenant admins and treated as untrusted.

  The call process:

    * gets `max_heap_size` with `kill: true`, so a script that allocates too
      much is killed by the VM. `include_shared_binaries: true` makes the
      limit count the reference-counted binaries the process holds: a Lua
      string over 64 bytes is one, off the process heap, and without the
      flag a doubling string (`s = s .. s`) grows without the limit ever
      seeing it. `error_logger: false` keeps a kill out of the crash log;
      it is logged by the plugin instead, once, without the body.
    * gets a `min_heap_size` scaled to the body (two words per byte, within
      a floor and half the maximum). A fresh process otherwise starts small
      and collects garbage again and again while the decoded JSON and the
      Lua tables of a `json.decode(req.body)` grow; sized up front, decoding
      alone takes about 40% less time.
    * fetches or prepares the script's state (`Script.Cache`), runs it on
      the exchange it gets (`Script.Lua.run/3`, which never decodes a body;
      a script that calls `json.decode` does that inside the limits too),
      and sends back what the script returned, with the content type it
      set.

  The VM checks `max_heap_size` only when the process collects garbage,
  and a string that Luerl doubles with `..` can grow in place, without a
  collection. So a watchdog process, which starts the call process and
  waits for it, also polls its heap and binaries every 10 ms and kills
  it when they pass the limit. The watchdog kills it after the wall-clock
  timeout too, and when the process that asked goes away first (a closed
  connection), so no script outlives its request. It monitors rather than
  links, so a call killed for its memory cannot take the request process
  with it. What one library call can allocate at once is capped before it
  happens (`Script.Limits`, a quarter of the limit).

  A body is in the call as the `req.body` or `res.body` string; the limits
  count the bodies the call gets together ("body bytes" below). Each is
  the binary the request process holds, shared rather than copied, and
  counts toward
  the limit through `include_shared_binaries`: one byte per byte against
  a limit of 128 bytes per byte (16 words), so it never stops a call on
  its own. The string cap is a quarter of the limit, at least 32 bytes
  per body byte, so `body` and a result as large as it, or several times
  larger, are always within it; the body phase's own cap
  (`body_inspect_max_bytes`) is what bounds the body.

  The limits are module attributes, not tenant settings: 10 s (a Script
  step passes its own time left, `timeout_ms` or the pipeline's budget,
  `Plugins.Script.run/4`), and a heap of 16 words per body byte, at least
  16 Mi words (128 MiB on a 64-bit VM).
  Measured, a 1.8 MB body of 1,700 objects of 30 fields mapped by a script
  peaks between 15 and 16 Mi words.

  `pipeline.call(name)` (`run_with_calls/5`) runs a pipeline in the
  process that asked, never in the call process: the call process sends
  `{:call_pipeline, ref, pid, name}` and waits; the asking process, blocked
  in its receive for the result, runs the pipeline with the handler it
  was given and replies `{ref, :call_reply, reply}`. The watchdog's clock
  keeps running meanwhile, so a call counts against the step's time, and
  a call asked for after the deadline is refused.
  """

  alias ReactiveProxy.Plugins.Script.Cache
  alias ReactiveProxy.Plugins.Script.Lua

  @timeout_ms 10_000
  @max_heap_floor_words 16 * 1024 * 1024
  @max_heap_words_per_byte 16
  @min_heap_floor_words 4_096
  @min_heap_words_per_byte 2
  @poll_ms 10

  @type result ::
          {:ok, term(), String.t() | nil}
          | {:skip, :no_result}
          | {:error, {:lua | :result | :crash, String.t()}}
          | :timeout
          | :memory_limit

  @doc "The wall-clock limit of one call, in milliseconds."
  @spec timeout_ms() :: pos_integer()
  def timeout_ms, do: @timeout_ms

  @doc "The memory limit of a call on a body of `body_bytes`, in words."
  @spec max_heap_words(non_neg_integer()) :: pos_integer()
  def max_heap_words(body_bytes),
    do: max(@max_heap_floor_words, body_bytes * @max_heap_words_per_byte)

  @doc """
  Runs the script `source` (hashed `hash`) within `env` (`Script.Lua.env/0`:
  the request and response it reads, the variables, the kind of result),
  in a limited process. `limits` overrides `:timeout_ms` and
  `:max_heap_words` (tests use small ones) and `:cache` (the
  `Script.Cache` to use).
  """
  @spec run(String.t(), String.t(), Lua.env(), keyword()) :: result()
  def run(source, hash, env, limits \\ []) do
    {result, nil} = run_with_calls(source, hash, env, limits, nil)
    result
  end

  @typedoc """
  What runs `pipeline.call(name)`: `run.(name, state, time_left_ms)`
  returns `{reply, state}` (the call gets the step's time left), the reply `{:ok, env_update}` (the `req`, `res` and `vars` the
  script reads from then on) or `{:error, message}`.
  """
  @type calls ::
          %{run: (String.t(), term(), pos_integer() -> {term(), term()}), state: term()} | nil

  @doc """
  `run/4` with `pipeline.call` served by `calls` (nil: the script has no
  `pipeline.call`). Returns the result and the calls' final state.
  """
  @spec run_with_calls(String.t(), String.t(), Lua.env(), keyword(), calls()) ::
          {result(), term()}
  def run_with_calls(source, hash, env, limits, calls) do
    timeout = Keyword.get(limits, :timeout_ms, @timeout_ms)
    # The memory limit is sized from what the call gets.
    body_bytes = input_bytes(env)

    max_heap =
      Keyword.get_lazy(limits, :max_heap_words, fn -> max_heap_words(body_bytes) end)

    cache = Keyword.get(limits, :cache, Cache)
    max_bytes = max_heap * :erlang.system_info(:wordsize)

    spawn_opts = [
      :monitor,
      max_heap_size: %{
        size: max_heap,
        kill: true,
        error_logger: false,
        include_shared_binaries: true
      },
      min_heap_size: min_heap_words(body_bytes, max_heap)
    ]

    caller = self()
    ref = make_ref()
    env = if calls, do: Map.put(env, :call, %{pid: caller, ref: ref}), else: env
    job = fn -> work(source, hash, env, cache, div(max_bytes, 4)) end
    limits = %{timeout: timeout, max_bytes: max_bytes}
    deadline = System.monotonic_time(:millisecond) + timeout

    {watchdog, watchdog_monitor} =
      spawn_monitor(fn -> watch(caller, ref, job, spawn_opts, limits) end)

    receive_result(ref, watchdog, watchdog_monitor, calls, deadline)
  end

  defp receive_result(ref, watchdog, watchdog_monitor, calls, deadline) do
    receive do
      {^ref, result} ->
        Process.demonitor(watchdog_monitor, [:flush])
        {result, calls && calls.state}

      {:call_pipeline, ^ref, worker, name} ->
        {reply, calls} = serve_call(calls, name, deadline)
        send(worker, {ref, :call_reply, reply})
        receive_result(ref, watchdog, watchdog_monitor, calls, deadline)

      {:DOWN, ^watchdog_monitor, :process, ^watchdog, reason} ->
        {{:error, {:crash, "the script's watchdog stopped: #{inspect(reason, limit: 5)}"}},
         calls && calls.state}
    end
  end

  defp serve_call(nil, _name, _deadline),
    do: {{:error, "pipeline.call is not available in this step"}, nil}

  defp serve_call(calls, name, deadline) do
    left = deadline - System.monotonic_time(:millisecond)

    if left <= 0 do
      {{:error, "the step's time is spent: no pipeline call after its deadline"}, calls}
    else
      {reply, state} = calls.run.(name, calls.state, left)
      {reply, %{calls | state: state}}
    end
  end

  @doc """
  The bytes of what a call gets: its bodies and its variables (a variable
  may hold a body, FR-096). A string counts its bytes, any other value its
  external size.
  """
  @spec input_bytes(map()) :: non_neg_integer()
  def input_bytes(env) do
    bodies =
      for message <- [Map.get(env, :req), Map.get(env, :res)],
          is_map(message),
          body = Map.get(message, :body),
          is_binary(body),
          reduce: 0,
          do: (sum -> sum + byte_size(body))

    vars =
      for {_name, value} <- Map.get(env, :vars) || %{}, reduce: 0 do
        sum when is_binary(value) -> sum + byte_size(value)
        sum -> sum + :erlang.external_size(value)
      end

    bodies + vars
  end

  @doc false
  # Two words per body byte, at least the floor, at most half the maximum.
  @spec min_heap_words(non_neg_integer(), pos_integer()) :: pos_integer()
  def min_heap_words(body_bytes, max_heap) do
    (body_bytes * @min_heap_words_per_byte)
    |> max(@min_heap_floor_words)
    |> min(div(max_heap, 2))
  end

  defp watch(caller, ref, job, spawn_opts, limits) do
    caller_monitor = Process.monitor(caller)
    watchdog = self()

    {worker, worker_monitor} =
      :erlang.spawn_opt(fn -> send(watchdog, {ref, job.()}) end, spawn_opts)

    deadline = System.monotonic_time(:millisecond) + limits.timeout

    await(%{
      caller: caller,
      caller_monitor: caller_monitor,
      worker: worker,
      worker_monitor: worker_monitor,
      ref: ref,
      deadline: deadline,
      max_bytes: limits.max_bytes
    })
  end

  defp await(%{ref: ref, worker: worker, worker_monitor: worker_monitor} = w) do
    caller_monitor = w.caller_monitor
    remaining = w.deadline - System.monotonic_time(:millisecond)

    receive do
      {^ref, result} ->
        send(w.caller, {ref, result})

      {:DOWN, ^worker_monitor, :process, ^worker, :killed} ->
        send(w.caller, {ref, :memory_limit})

      {:DOWN, ^worker_monitor, :process, ^worker, reason} ->
        send(w.caller, {ref, {:error, {:crash, crash_message(reason)}}})

      {:DOWN, ^caller_monitor, :process, _caller, _reason} ->
        Process.exit(worker, :kill)
    after
      min(@poll_ms, max(remaining, 0)) ->
        cond do
          remaining <= 0 -> stop(w, :timeout)
          memory(worker) > w.max_bytes -> stop(w, :memory_limit)
          true -> await(w)
        end
    end
  end

  defp stop(w, result) do
    Process.exit(w.worker, :kill)
    send(w.caller, {w.ref, result})
  end

  # The heap and the reference-counted binaries the worker holds, in
  # bytes: what `include_shared_binaries` counts, read without waiting for
  # a garbage collection.
  defp memory(worker) do
    case Process.info(worker, [:total_heap_size, :binary]) do
      [total_heap_size: words, binary: binaries] ->
        words * :erlang.system_info(:wordsize) +
          Enum.reduce(binaries, 0, fn {_id, size, _refs}, sum -> sum + size end)

      nil ->
        0
    end
  end

  defp work(source, hash, env, cache, max_string_bytes) do
    case Cache.fetch(hash, source, cache) do
      {:ok, prepared} -> Lua.run(prepared, env, max_string_bytes)
      {:error, message} -> {:error, {:lua, message}}
    end
  catch
    kind, reason -> {:error, {:crash, Exception.format_banner(kind, reason, __STACKTRACE__)}}
  end

  defp crash_message({exception, _stacktrace}) when is_exception(exception),
    do: Exception.message(exception)

  defp crash_message(reason), do: inspect(reason, limit: 5)
end
