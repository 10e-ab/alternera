defmodule Alternera.Plugins.Script.Sandbox do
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
    * gets a `min_heap_size` of 32,768 words, or one scaled to the body
      (a word per two bytes from 98,304 words to 1,048,576, a word per
      four bytes past that, twelve words per byte under 8 KB, at most
      an eighth of the maximum; `presized_words/1`)
      when the script builds it as Lua values up front (`:presize_heap`, which `Plugins.Script` sets for
      a source that calls the `xml` table or `json.decode(s, {lazy =
      false})`, and for a value target; a lazy `json.decode` builds only
      what the script touches). A fresh process otherwise starts small and
      collects garbage again and again while the Lua tables grow. The size is
      memory the process holds from the start, so it costs what it saves:
      on 9.6 MB of JSON decoded and encoded again, a word per byte peaked
      at 24 times the body in 0.6 s, a word per four bytes at 17 in 1.0 s,
      none at 16 in 1.4 s (at two words per byte, before `json.decode`
      shared what a body of records repeats, it was 49). A script that
      hands the body on as a string gets the lower floor. A step may set
      its own (`:starting_heap_kib`, `Script.StartingHeap`), at most
      1/32 of the maximum.
    * fetches or prepares the script's state (`Script.Cache`), runs it on
      the exchange it gets (`Script.Lua.run/3`, which never decodes a body;
      a script that calls `json.decode` does that inside the limits too),
      and sends back what the script returned, with the content type it
      set.

  The VM checks `max_heap_size` only when the process collects garbage,
  and a string that Luerl doubles with `..` can grow in place, without a
  collection. So the process that asked, which waits for the result
  anyway, has the call process's heap and binaries read every 10 ms, by a
  short-lived process that sends back their sum (`memory/1`; the process
  that asked is a long-lived connection), and kills it when they pass the
  limit, and at
  the wall-clock deadline too. It monitors rather than links, so a call killed for its memory
  cannot take the request process with it. When the process that asked
  goes away first (a closed connection), `Script.Reaper` kills the call
  process, so no script outlives its request; it also kills one still
  running 2 s past its deadline, which a request process that is gone, or
  not scheduled, did not stop. What one library call can
  allocate at once is capped before it happens (`Script.Limits`, a quarter
  of the limit).

  The call process sends its result straight to the process that asked.
  A watchdog process per call did the polling before: its spawn, and the
  result's hop through it, made every call wait for a scheduler twice
  more, which on a busy node cost a Script call milliseconds for a few
  tens of microseconds of work.

  A body is in the call as the `req.body` or `res.body` string; the limits
  count the bodies the call gets together ("body bytes" below), with its
  variables, step outputs, `input` and `context` (`input_bytes/1`): a
  script that decodes a large earlier step's output gets a limit sized to
  it, not the floor. Each is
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
  16 Mi words (128 MiB on a 64-bit VM), unless the step sets its own
  (`:memory_limit`, `Script.MemoryLimit`). What such a limit allows above
  that is claimed from the application's memory with the rest of the call's
  claim, and a limit below the claim lowers it: no call reserves more than
  it may use.
  Measured, a 1.8 MB body of 1,700 objects of 30 fields mapped by a script
  peaks between 15 and 16 Mi words.

  `pipeline.call(name)` (`run_with_calls/5`) runs a pipeline in the
  process that asked, never in the call process: the call process sends
  `{:call_pipeline, ref, pid, {name, inputs, scrubbed}}` (`scrubbed`
  holds what the run read from secret stores so far,
  `Script.StoreApi.scrubbed/1`) and waits; the asking process, blocked in
  its receive for the result, runs the pipeline with the handler it was
  given and replies `{ref, :call_reply, reply}`. The deadline holds
  meanwhile, so a call counts against the step's time, and a call asked
  for after the deadline is refused.
  """

  alias Alternera.Plugin.Body
  alias Alternera.Plugin.Host
  alias Alternera.Plugin.JsonDoc
  alias Alternera.Plugin.Provisional.HeapPeak
  alias Alternera.Plugin.Provisional.Reductions
  alias Alternera.Plugin.Provisional.StepHeap
  alias Alternera.Plugins.Script.Cache
  alias Alternera.Plugins.Script.Lua
  alias Alternera.Plugins.Script.MemoryLimit
  alias Alternera.Plugins.Script.Reaper
  alias Alternera.Plugins.Script.ReaperTable
  alias Alternera.Plugins.Script.StartingHeap

  require Logger

  @timeout_ms 10_000
  # The heap a call starts with at least, in words. A call grows to about
  # 18,000 words whatever its script does (the run's own bookkeeping), and a
  # 9 KB JSON body decoded, mapped and encoded again to 53,000 to 75,000. From
  # 4,096 words that mapping collected garbage 17 times (32 times with a
  # lazy decode), a tenth to a sixth of its time; from these it does so
  # twice, or not at all when the body is built up front.
  @min_heap_floor_words 32_768

  # A call that builds the body up front starts with a word per two body
  # bytes, from 98,304 words to 1,048,576 (8 MB, a body of 2 MB); a larger
  # body gets that or a word per four bytes, whichever is more. On an
  # order mapped field by field that took, against a word per four bytes,
  # 7 % off the time at 9 KB, 13 % at 200 KB, 8 % at 540 KB and 36 % at
  # 1 MB (61 ms to 39), and the call ended at 11 to 20 times the body,
  # within the 22 the step claims (`Plugins.Script.memory_factor/1`). A
  # word per byte took off 18, 21 and 53 % but ended at 30 to 45 times a
  # body of 200 to 540 KB.
  #
  # A body under 8 KB gets twelve words per byte instead, and never less
  # than any call's floor: the 98,304 words that serve a 9 KB order are
  # memory a body of a few hundred bytes never fills, held by every call
  # that is running at once.
  @presized_floor_words 98_304
  @presized_small_words_per_byte 12
  @presized_bytes_per_word 2
  @presized_max_words 1_048_576
  @min_heap_bytes_per_word 4
  @poll_ms 10

  @type result ::
          {:ok, term(), String.t() | nil}
          | {:skip, :no_result}
          | {:error, {:lua | :result | :crash, String.t()}}
          | {:claim_refused, :busy | :size | :limit, String.t()}
          | :timeout
          | :memory_limit

  @doc "The wall-clock limit of one call, in milliseconds."
  @spec timeout_ms() :: pos_integer()
  def timeout_ms, do: @timeout_ms

  @doc """
  Runs the script `source` (hashed `hash`) within `env` (`Script.Lua.env/0`:
  the request and response it reads, the variables, the kind of result),
  in a limited process. `limits` overrides `:timeout_ms` and
  `:max_heap_words` (tests use small ones), takes the step's
  `:memory_limit` (`Script.MemoryLimit`, nil for the automatic one; it goes
  before `:max_heap_words`), `:held_body_bytes` (the most of its own body
  the run holds at once, for a run per record on a body held in a file,
  which a Body × limit then raises only by what it multiplies that to),
  `:starting_heap_kib` (`Script.StartingHeap`, nil for the automatic one), `:cache` (the
  `Script.Cache` to use), `:tenant_id` (whose entries in it keep the
  state; none for a call outside a tenant), `:reaper` (the
  `Script.Reaper`) and `:reaper_table` (its `Script.ReaperTable`).
  """
  @spec run(String.t(), String.t(), Lua.env(), keyword()) :: result()
  def run(source, hash, env, limits \\ []) do
    {result, nil} = run_with_calls(source, hash, env, limits, nil)
    result
  end

  @typedoc """
  What runs `pipeline.call(name)`:
  `run.({name, inputs, scrubbed}, state, time_left_ms)` returns
  `{reply, state}` (the call gets the step's time left), the reply
  `{:ok, env_update}` (the `req`, `res` and `vars` the script reads from
  then on) or `{:error, message}`.
  """
  @type calls ::
          %{run: (tuple(), term(), pos_integer() -> {term(), term()}), state: term()} | nil

  @doc """
  `run/4` with `pipeline.call` served by `calls` (nil: the script has no
  `pipeline.call`). Returns the result and the calls' final state.
  """
  @spec run_with_calls(String.t(), String.t(), Lua.env(), keyword(), calls()) ::
          {result(), term()}
  def run_with_calls(source, hash, env, limits, calls) do
    # The memory limit, and the claim on the application's memory
    # (`Plugin.Host.claim_held_bytes/2`), are sized from what the call gets.
    body_bytes = input_bytes(env)
    max_heap = max_heap_words(env, body_bytes, limits)

    case claim(body_bytes, max_heap, limits) do
      {:ok, claim} ->
        try do
          run_claimed(source, hash, env, limits, calls, {body_bytes, max_heap})
        after
          Host.release_held_bytes(claim)
        end

      {:error, kind, message} ->
        {{:claim_refused, kind, message}, calls && calls.state}
    end
  end

  @doc """
  The limit `run_with_calls/5` gives a call in `env` under `limits`, in
  bytes, for what the step says of a script stopped at it.
  """
  @spec limit_bytes(Lua.env(), keyword()) :: pos_integer()
  def limit_bytes(env, limits),
    do: max_heap_words(env, input_bytes(env), limits) * :erlang.system_info(:wordsize)

  @doc "What `limit_bytes/2` would be without the step's own limit."
  @spec automatic_bytes(Lua.env(), keyword()) :: pos_integer()
  def automatic_bytes(env, limits),
    do: automatic_words(input_bytes(env), limits) * :erlang.system_info(:wordsize)

  # The step's Memory limit, or the automatic one.
  defp max_heap_words(env, body_bytes, limits) do
    case Keyword.get(limits, :memory_limit) do
      nil -> automatic_words(body_bytes, limits)
      limit -> set_words(limit, env, automatic_words(body_bytes, limits), limits)
    end
  end

  defp automatic_words(body_bytes, limits),
    do:
      Keyword.get_lazy(limits, :max_heap_words, fn -> MemoryLimit.automatic_words(body_bytes) end)

  # A Body × limit multiplies the bodies the script gets, at their whole
  # size. A run per record on a body held in a file holds a window of it
  # (`:held_body_bytes`): the multiple of the whole body may lower its
  # limit, but only the multiple of the window raises it above the
  # automatic one, or a large file would reserve what the run never uses.
  defp set_words(limit, env, automatic, limits) do
    wordsize = :erlang.system_info(:wordsize)
    automatic = automatic * wordsize
    bodies = bodies_bytes(env)
    whole = MemoryLimit.bytes(limit, bodies, automatic)

    bytes =
      case {limit, Keyword.get(limits, :held_body_bytes)} do
        {{:body, _factor}, window} when is_integer(window) ->
          own = env |> Map.get(Map.get(env, :own)) |> whole_bytes()
          held = bodies - own + min(own, window)
          whole |> min(automatic) |> max(MemoryLimit.bytes(limit, held, automatic))

        _whole ->
          whole
      end

    div(bytes, wordsize)
  end

  defp bodies_bytes(env),
    do: whole_bytes(Map.get(env, :req)) + whole_bytes(Map.get(env, :res))

  # The size of a message's body, also of one read through its document.
  defp whole_bytes(%{body: body}) when is_binary(body), do: byte_size(body)
  defp whole_bytes(%{json: %JsonDoc{} = doc}), do: JsonDoc.size(doc)

  defp whole_bytes(%{body: body}), do: if(Body.file?(body), do: Body.size(body), else: 0)
  defp whole_bytes(_none), do: 0

  # `:claim_factor` bytes per byte taken in, or `:claim_bytes` whatever the
  # size: a script run per record on a body held in a file claims a fixed
  # working set (`Plugins.Script`), noted as a factor of 1. A step with a
  # Memory limit of its own claims no more of that than the limit, and on
  # top whatever the limit allows above the automatic one. A Starting heap
  # larger than all that is claimed in its place: the call takes it at once.
  defp claim(body_bytes, max_heap, limits) do
    {bytes, factor} =
      case Keyword.fetch(limits, :claim_bytes) do
        {:ok, bytes} -> {bytes, 1}
        :error -> {body_bytes, Keyword.get(limits, :claim_factor)}
      end

    limit = Keyword.get(limits, :memory_limit)
    max_bytes = max_heap * :erlang.system_info(:wordsize)
    raised = if limit, do: raised_bytes(max_heap, automatic_words(body_bytes, limits)), else: 0
    base = if bytes > Host.inline_threshold_bytes(), do: bytes * (factor || 1), else: 0
    lowered? = limit != nil and base > max_bytes
    reserved = if(lowered?, do: max_bytes, else: base) + raised
    start = start_bytes(limits, max_heap)

    cond do
      start > reserved -> claim_start(limits, start)
      raised > 0 -> claim_raised(limit, reserved, max_bytes)
      lowered? -> Host.claim_held_bytes(max_bytes, 1)
      true -> Host.claim_held_bytes(bytes, factor)
    end
  end

  # What a step's own Starting heap takes before the script runs.
  defp start_bytes(limits, max_heap),
    do: limits |> Keyword.get(:starting_heap_kib) |> StartingHeap.reserved_bytes(max_heap)

  defp raised_bytes(max_heap, automatic),
    do: max(max_heap - automatic, 0) * :erlang.system_info(:wordsize)

  # A claim the whole budget could never take is the step's setting, not
  # the body's size: `:limit`. The host's message counts body bytes, which
  # most of this claim is not, so it says the setting instead.
  defp claim_raised(limit, bytes, max_bytes) do
    claim_setting(
      bytes,
      "the step's Memory limit (#{MemoryLimit.describe(limit)}) lets the script use " <>
        "#{MemoryLimit.mib_up(max_bytes)} MiB, for which #{MemoryLimit.mib_up(bytes)} MiB " <>
        "of the proxy's memory must be reserved"
    )
  end

  defp claim_start(limits, bytes) do
    claim_setting(
      bytes,
      "the step's Starting heap (#{Keyword.get(limits, :starting_heap_kib)} KiB) needs " <>
        "#{MemoryLimit.mib_up(bytes)} MiB of the proxy's memory reserved"
    )
  end

  defp claim_setting(bytes, what) do
    case Host.claim_held_bytes(bytes, 1) do
      {:ok, claim} ->
        {:ok, claim}

      {:error, :size, _message} ->
        {:error, :limit, what <> ", more than it has set aside for pipelines"}

      {:error, kind, _message} ->
        {:error, kind, what <> ", and there was no room for it now"}
    end
  end

  defp run_claimed(source, hash, env, limits, calls, {body_bytes, max_heap}) do
    timeout = Keyword.get(limits, :timeout_ms, @timeout_ms)
    cache = {Keyword.get(limits, :cache, Cache), Keyword.get(limits, :tenant_id)}
    max_bytes = max_heap * :erlang.system_info(:wordsize)

    spawn_opts = [
      :monitor,
      max_heap_size: %{
        size: max_heap,
        kill: true,
        error_logger: false,
        include_shared_binaries: true
      },
      min_heap_size: start_heap_words(limits, body_bytes, max_heap)
    ]

    caller = self()
    ref = make_ref()
    env = if calls, do: Map.put(env, :call, %{pid: caller, ref: ref}), else: env
    job = fn -> work(source, hash, env, cache, div(max_bytes, 4)) end
    deadline = System.monotonic_time(:millisecond) + timeout

    reaper = Keyword.get(limits, :reaper, Reaper)
    reaper_table = Keyword.get(limits, :reaper_table, ReaperTable.table())

    # The call process puts itself under the reaper before it runs anything:
    # were this process to do it after the spawn, a kill between the two
    # would leave a call nobody watches. Its result goes with its own
    # reductions, which count toward the step's (`Plugin.Provisional.Reductions`).
    # Its peak is metered from this process (`Plugin.Provisional.HeapPeak`),
    # so a call killed at its limit still leaves one: a call that takes in
    # more than the inline threshold, as the runner meters a step, and any
    # call of a step with a Starting heap, which is set by that peak.
    metered? =
      body_bytes > Host.inline_threshold_bytes() or
        Keyword.get(limits, :starting_heap_kib) != nil

    peak_meter = if metered?, do: HeapPeak.start()

    {worker, monitor} =
      :erlang.spawn_opt(
        fn ->
          :ok = Reaper.watch(caller, self(), deadline, reaper, reaper_table)
          HeapPeak.watch(peak_meter, self())
          result = job.()
          HeapPeak.done(peak_meter)
          send(caller, {ref, {:done, result, Reductions.own()}})
        end,
        spawn_opts
      )

    # Where the memory readings come back (`measure/1`); closed when the call
    # is settled, so a reading still on its way is dropped, not left in this
    # process's mailbox.
    meter = :erlang.alias()

    call = %{
      ref: ref,
      worker: worker,
      monitor: monitor,
      deadline: deadline,
      max_bytes: max_bytes,
      meter: meter,
      measuring?: false
    }

    # The meter stops whatever `await/2` does: a `pipeline.call` that
    # raises here would otherwise leave it, and its trace session, until
    # this long-lived process ends.
    result =
      try do
        await(call, calls)
      after
        HeapPeak.note(HeapPeak.stop(peak_meter), max_bytes)
      end

    # Stopped at its limit: by the VM, whose last collection the trace
    # never sees, or by the readings (`measure/1`), past it either way.
    if elem(result, 0) == :memory_limit, do: HeapPeak.note(max_bytes, max_bytes)
    :erlang.unalias(meter)
    flush_meter(meter)
    result
  end

  # The result, a pipeline call to serve, or the call process's end; every
  # #{@poll_ms} ms in between, the deadline and the memory limit.
  defp await(%{ref: ref, worker: worker, monitor: monitor, meter: meter} = call, calls) do
    remaining = call.deadline - System.monotonic_time(:millisecond)

    receive do
      {^ref, {:done, result, reductions}} ->
        Process.demonitor(monitor, [:flush])
        Reductions.add_elsewhere(reductions)
        {result, calls && calls.state}

      {:call_pipeline, ^ref, from, name} ->
        {reply, calls} = serve_call(calls, name, call.deadline)
        send(from, {ref, :call_reply, reply})
        await(call, calls)

      {^meter, bytes} when bytes > call.max_bytes ->
        {stop(call, :memory_limit), calls && calls.state}

      {^meter, _bytes} ->
        await(%{call | measuring?: false}, calls)

      {:DOWN, ^monitor, :process, ^worker, :killed} ->
        {killed_verdict(call), calls && calls.state}

      {:DOWN, ^monitor, :process, ^worker, reason} ->
        {crash_message(reason), calls && calls.state}
    after
      min(@poll_ms, max(remaining, 0)) -> tick(call, calls, remaining)
    end
  end

  defp tick(call, calls, remaining) when remaining <= 0,
    do: {stop(call, :timeout), calls && calls.state}

  defp tick(%{measuring?: true} = call, calls, _remaining), do: await(call, calls)
  defp tick(call, calls, _remaining), do: await(measure(call), calls)

  # Killed by the VM for its heap, or by the reaper's sweep, which waits
  # `Reaper.grace_ms/0` past the deadline (this process was not scheduled in
  # time to stop the call itself): before then, only the VM kills.
  defp killed_verdict(call) do
    if System.monotonic_time(:millisecond) >= call.deadline + Reaper.grace_ms(),
      do: :timeout,
      else: :memory_limit
  end

  # The call process's memory is read by a process of its own, which sends
  # back one number, so the long-lived connection that asked never waits
  # on the reading. One reading at a time.
  defp measure(%{worker: worker, meter: meter} = call) do
    _ = spawn(fn -> send(meter, {meter, memory(worker)}) end)
    %{call | measuring?: true}
  end

  defp flush_meter(meter) do
    receive do
      {^meter, _bytes} -> flush_meter(meter)
    after
      0 -> :ok
    end
  end

  # Kills the call process and waits for it to be gone, then drops what it
  # sent before it went (a result or a pipeline call arrives before its
  # `:DOWN`): the process that asked is a long-lived connection, and a
  # stray message would sit in its mailbox for good.
  defp stop(%{ref: ref, worker: worker, monitor: monitor}, verdict) do
    Process.exit(worker, :kill)

    receive do
      {:DOWN, ^monitor, :process, ^worker, _reason} -> :ok
    end

    flush_call(ref)
    verdict
  end

  defp flush_call(ref) do
    receive do
      {^ref, _late} -> flush_call(ref)
      {:call_pipeline, ^ref, _from, _name} -> flush_call(ref)
    after
      0 -> :ok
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
  The bytes of what a call gets: its bodies, its variables (a variable may
  hold a body, FR-096), and the step outputs, `input` and `context` it is
  given (`Script.Lua.run/3` turns every one of them into Lua tables in the
  call process, read or not, so each counts). A string counts its bytes,
  any other value its external size.

  A body read through its JSON document (`req.json`, a message's `json`)
  whose text is not in the call counts the document's index and
  `@json_working_bytes` for the part of it the script reads: a script
  that reads a few fields of a large body held in a file holds that, and
  one that reads it all reaches the heap limit sized from it.
  """
  @spec input_bytes(map()) :: non_neg_integer()
  def input_bytes(env) do
    bodies =
      for message <- [Map.get(env, :req), Map.get(env, :res)],
          is_map(message),
          reduce: 0,
          do: (sum -> sum + message_bytes(message))

    steps =
      for {_id, outputs} <- Map.get(env, :steps) || %{}, reduce: 0 do
        sum -> sum + values_bytes(outputs)
      end

    bodies + values_bytes(Map.get(env, :vars)) + steps +
      values_bytes(Map.get(env, :input)) + values_bytes(Map.get(env, :context))
  end

  defp values_bytes(values) when is_map(values) do
    for {_name, value} <- values, reduce: 0 do
      sum when is_binary(value) -> sum + byte_size(value)
      sum -> sum + :erlang.external_size(value)
    end
  end

  defp values_bytes(_none), do: 0

  # A body held in a file (a script run per record reads it from there)
  # counts as its size, which starts the call's peak meter. The run sets
  # its heap limit itself (`:max_heap_words`, `Plugins.Script`): it holds a
  # window of the file at a time, not the file.
  @json_working_bytes 1_048_576

  defp message_bytes(message) do
    case {Map.get(message, :body), Map.get(message, :json)} do
      {body, _doc} when is_binary(body) ->
        byte_size(body)

      {_body, %JsonDoc{source: {:inline, text}}} ->
        byte_size(text)

      {_body, %JsonDoc{} = doc} ->
        JsonDoc.index_bytes(doc) + min(JsonDoc.size(doc), @json_working_bytes)

      {body, _none} ->
        if Body.file?(body), do: Body.size(body), else: 0
    end
  end

  # ── record scripts (046 3c) ───────────────────────────────────────────

  # A record worker resets its state every this many records, or sooner
  # by their text (`Lua.reset?/2`, a held body's as well), and goes when it has
  # had no batch for this long (a stream its caller dropped).
  @records_per_reset Lua.records_per_reset()
  @records_idle_ms 120_000

  @typedoc "A running record worker (`start_records/4`)."
  @type records_worker :: %{
          worker: pid(),
          watchdog: pid(),
          ref: reference(),
          timeout: pos_integer(),
          head_out: :drop | term()
        }

  @doc """
  Starts a record worker for a record script (`each`): one sandboxed
  process for a whole streamed body. It runs the script's setup once in
  `env` (`Script.Lua.setup_records/3`) and keeps the resulting state for
  `records/2`; the handle's `head_out` is what the script's `head`
  made of the keys before an array inside the body in that setup
  (`env.head_object`), `:drop` without one. Limits (`limits`): `:timeout_ms` per batch (and for the
  setup; default #{@timeout_ms}), `:max_heap_words` (default
  `StepHeap.floor_words/0`: a record's size is not known up front), the
  step's `:memory_limit` in its place (Flat only; what it allows above
  that is claimed from the application's memory by the watchdog, until
  the worker is gone), its `:starting_heap_kib` (`Script.StartingHeap`,
  claimed there too when larger),
  `:idle_ms` (default #{@records_idle_ms}) after which a worker that got
  no batch exits, `:cache`, `:tenant_id`.

  The process has the same `max_heap_size` as a single call
  (`run_with_calls/5`) and the same #{@poll_ms} ms polling of its memory,
  done by a watchdog of its own (one per streamed body, not per call),
  monitors its caller, and goes back to
  the state just after setup every #{@records_per_reset} records or
  #{div(Lua.reset_bytes(), 1024)} KiB of their text (`Lua.reset?/2`), at the end of
  the batch that reaches either, so globals a script grows per record cannot
  grow without bound.
  """
  @spec start_records(String.t(), String.t(), Lua.env(), keyword()) ::
          {:ok, records_worker()}
          | {:error, {atom(), String.t()}}
          | {:claim_refused, :busy | :limit, String.t()}
          | :timeout
          | :memory_limit
  def start_records(source, hash, env, limits \\ []) do
    timeout = Keyword.get(limits, :timeout_ms, @timeout_ms)
    {max_heap, reserve} = records_heap(limits)
    idle_ms = Keyword.get(limits, :idle_ms, @records_idle_ms)
    cache = {Keyword.get(limits, :cache, Cache), Keyword.get(limits, :tenant_id)}
    max_bytes = max_heap * :erlang.system_info(:wordsize)

    spawn_opts = [
      :monitor,
      max_heap_size: %{
        size: max_heap,
        kill: true,
        error_logger: false,
        include_shared_binaries: true
      },
      min_heap_size: start_heap_words(limits, 0, max_heap)
    ]

    caller = self()
    ref = make_ref()

    job = fn ->
      records_worker(caller, ref, {source, hash, env, cache}, div(max_bytes, 4), idle_ms)
    end

    {watchdog, monitor} =
      spawn_monitor(fn ->
        records_claimed(reserve, caller, ref, fn ->
          records_watch(caller, ref, job, spawn_opts, max_bytes)
        end)
      end)

    receive do
      {^ref, {:ready, worker, head_out, reductions}} ->
        Process.demonitor(monitor, [:flush])
        Reductions.add_elsewhere(reductions)

        {:ok,
         %{
           worker: worker,
           watchdog: watchdog,
           ref: ref,
           timeout: timeout,
           head_out: head_out
         }}

      {^ref, result} ->
        Process.demonitor(monitor, [:flush])
        result
    after
      timeout ->
        stop_setup(watchdog, monitor, ref)
        :timeout
    end
  end

  @doc """
  The limit `start_records/4` gives a record worker under `limits`, in
  bytes, for what the step says of a script stopped at it.
  """
  @spec records_limit_bytes(keyword()) :: pos_integer()
  def records_limit_bytes(limits),
    do: elem(records_heap(limits), 0) * :erlang.system_info(:wordsize)

  @doc """
  Whether there is room now for what `start_records/4` would claim under
  `limits`: claimed and given back at once. A stream asks before its head
  goes out, when its step can still fail with a status; the worker claims
  for itself when it starts.
  """
  @spec records_room(keyword()) :: :ok | {:error, :busy | :limit, String.t()}
  def records_room(limits) do
    case records_heap(limits) do
      {_max_heap, nil} ->
        :ok

      {_max_heap, reserve} ->
        with {:ok, claim} <- reserve.(), do: Host.release_held_bytes(claim)
    end
  end

  # A record worker's limit in words, and the claim of what the step's
  # Memory limit raises it by or of its Starting heap, whichever is larger:
  # a function that makes it, nil when nothing is to be claimed.
  defp records_heap(limits) do
    automatic = Keyword.get(limits, :max_heap_words, StepHeap.floor_words())

    wordsize = :erlang.system_info(:wordsize)
    limit = Keyword.get(limits, :memory_limit)
    max_heap = if limit, do: div(MemoryLimit.bytes(limit, 0), wordsize), else: automatic
    raised = raised_bytes(max_heap, automatic)
    start = start_bytes(limits, max_heap)

    reserve =
      cond do
        start > raised -> fn -> claim_start(limits, start) end
        raised > 0 -> fn -> claim_raised(limit, raised, max_heap * wordsize) end
        true -> nil
      end

    {max_heap, reserve}
  end

  # The watchdog claims, since it lives as long as the worker, which may
  # outlast the process that started it; a watchdog that is killed has its
  # claim given back by the budget.
  defp records_claimed(nil, _caller, _ref, watch), do: watch.()

  defp records_claimed(reserve, caller, ref, watch) do
    case reserve.() do
      {:ok, claim} ->
        try do
          watch.()
        after
          Host.release_held_bytes(claim)
        end

      {:error, kind, message} ->
        send(caller, {ref, {:claim_refused, kind, message}})
    end
  end

  # A setup past its time: only the watchdog knows the worker, so it is
  # asked to kill it and go. Killing the watchdog alone would leave the
  # worker running the script's top level with nothing watching it.
  defp stop_setup(watchdog, monitor, ref) do
    send(watchdog, {ref, :stop})

    receive do
      {:DOWN, ^monitor, :process, ^watchdog, _reason} -> :ok
    after
      @poll_ms * 10 -> Process.exit(watchdog, :kill)
    end

    Process.demonitor(monitor, [:flush])
    flush_records(ref)
  end

  @doc """
  Maps a batch of decoded records with `each`: `{:ok, outputs}` (each the
  JSON text `each` returned, or `:dropped`), `{:error, reason}` for an error
  in the script, `:timeout` past the batch's time, `:memory_limit`. The
  worker is gone after anything but `{:ok, _}`. `size` is the bytes of
  the batch's text, which count toward the worker's next reset.
  """
  @spec records(records_worker(), [term()], non_neg_integer()) ::
          {:ok, [binary() | :dropped]} | {:error, {atom(), String.t()}} | :timeout | :memory_limit
  def records(%{worker: worker, ref: ref, timeout: timeout} = handle, elements, size \\ 0) do
    # A worker gone after `:idle_ms` (or killed) would never answer, and a
    # send to it is silent: fail at once rather than wait out `timeout`.
    if Process.alive?(worker) do
      send(worker, {ref, :batch, elements, size})

      receive do
        {^ref, {:batch, result, reductions}} ->
          Reductions.add_elsewhere(reductions)
          result

        # The watchdog's own verdicts (`:memory_limit`, a crash) come bare.
        {^ref, result} ->
          result
      after
        timeout ->
          stop_records(handle)
          :timeout
      end
    else
      stop_records(handle)
      :timeout
    end
  end

  @doc """
  Calls the script's `tail` on the keys after an array inside the body
  (`Script.Lua.call_tail/3`): `{:ok, out}`, `out` what it returned or
  `:drop`, or an error as `records/2`'s, the worker gone then.
  """
  @spec records_tail(records_worker(), term(), map()) ::
          {:ok, :drop | term()} | {:error, {atom(), String.t()}} | :timeout | :memory_limit
  def records_tail(%{worker: worker, ref: ref, timeout: timeout} = handle, object, stats) do
    if Process.alive?(worker) do
      send(worker, {ref, :tail, object, stats})

      receive do
        {^ref, {:tail, result, reductions}} ->
          Reductions.add_elsewhere(reductions)
          result

        {^ref, result} ->
          result
      after
        timeout ->
          stop_records(handle)
          :timeout
      end
    else
      stop_records(handle)
      :timeout
    end
  end

  @doc "Stops a record worker (and its watchdog); nothing of it is left."
  @spec stop_records(records_worker()) :: :ok
  def stop_records(%{watchdog: watchdog, worker: worker, ref: ref}) do
    # The watchdog first: killed second, it could see the worker's `:killed`
    # and report a memory limit that never was.
    Process.exit(watchdog, :kill)
    Process.exit(worker, :kill)
    flush_records(ref)
    :ok
  end

  defp flush_records(ref) do
    receive do
      {^ref, _result} -> flush_records(ref)
    after
      0 -> :ok
    end
  end

  defp records_watch(caller, ref, job, spawn_opts, max_bytes) do
    caller_monitor = Process.monitor(caller)
    {worker, worker_monitor} = :erlang.spawn_opt(job, spawn_opts)

    records_await(%{
      caller: caller,
      caller_monitor: caller_monitor,
      worker: worker,
      worker_monitor: worker_monitor,
      ref: ref,
      max_bytes: max_bytes
    })
  end

  defp records_await(
         %{worker: worker, worker_monitor: worker_monitor, caller_monitor: caller_monitor} = w
       ) do
    receive do
      {:DOWN, ^worker_monitor, :process, ^worker, :killed} ->
        send(w.caller, {w.ref, :memory_limit})

      {:DOWN, ^worker_monitor, :process, ^worker, reason} when reason in [:normal, :shutdown] ->
        :ok

      {:DOWN, ^worker_monitor, :process, ^worker, reason} ->
        send(w.caller, {w.ref, crash_message(reason)})

      {:DOWN, ^caller_monitor, :process, _caller, _reason} ->
        Process.exit(worker, :kill)

      {ref, :stop} when ref == w.ref ->
        Process.exit(worker, :kill)
    after
      @poll_ms ->
        if memory(worker) > w.max_bytes do
          Process.exit(worker, :kill)
          send(w.caller, {w.ref, :memory_limit})
        else
          records_await(w)
        end
    end
  end

  defp records_worker(caller, ref, {source, hash, env, cache}, max_string_bytes, idle_ms) do
    result =
      case fetch(hash, source, cache) do
        {:ok, prepared} -> Lua.setup_records(prepared, env, max_string_bytes)
        {:error, message} -> {:error, {:lua, message}}
      end

    case result do
      {:ok, records} ->
        reported = Reductions.own()
        send(caller, {ref, {:ready, self(), records.head_out, reported}})
        records_loop(caller, ref, {records, records, {0, 0}, reported}, idle_ms)

      other ->
        send(caller, {ref, other})
    end
  catch
    kind, reason ->
      send(caller, {ref, crash(kind, reason, __STACKTRACE__)})
  end

  # `snapshot` is the state just after setup, put back at the end of the
  # batch that reaches `@records_per_reset` records or `Lua.reset_bytes/0`
  # of their text (`Lua.reset?/2`; `count` is `{records, bytes}`). Each answer carries the reductions the
  # worker spent since its last one (`reported` is its count then), which
  # the caller adds to the step's (`Plugin.Provisional.Reductions`).
  defp records_loop(caller, ref, {records, snapshot, count, reported}, idle_ms) do
    receive do
      {^ref, :batch, elements, size} ->
        case Lua.call_each(records, elements) do
          {:ok, outputs, records} ->
            now = Reductions.own()
            send(caller, {ref, {:batch, {:ok, outputs}, now - reported}})
            {count, bytes} = count
            count = {count + length(elements), bytes + size}

            if Lua.reset?(elem(count, 0), elem(count, 1)),
              do: records_loop(caller, ref, {snapshot, snapshot, {0, 0}, now}, idle_ms),
              else: records_loop(caller, ref, {records, snapshot, count, now}, idle_ms)

          other ->
            send(caller, {ref, {:batch, other, Reductions.own() - reported}})
        end

      {^ref, :tail, object, stats} ->
        result = Lua.call_tail(records, object, stats)
        now = Reductions.own()
        send(caller, {ref, {:tail, result, now - reported}})
        records_loop(caller, ref, {records, snapshot, count, now}, idle_ms)
    after
      idle_ms -> :ok
    end
  end

  # The heap a call starts with, in words: the step's own
  # (`:starting_heap_kib`, `Script.StartingHeap`), or sized for the body when the
  # caller says the call builds it up front (`:presize_heap`; with
  # `:small_body` only when it takes in what a plain `json.decode` builds
  # at once), else the floor. A caller that says nothing gets the floor.
  defp start_heap_words(limits, body_bytes, max_heap) do
    case Keyword.get(limits, :starting_heap_kib) do
      nil -> automatic_start_words(limits, body_bytes, max_heap)
      kib -> StartingHeap.words(kib, max_heap)
    end
  end

  defp automatic_start_words(limits, body_bytes, max_heap) do
    presize? =
      case Keyword.get(limits, :presize_heap, false) do
        :small_body -> body_bytes <= Lua.eager_default_bytes()
        presize? -> presize?
      end

    if presize?,
      do: min(presized_words(body_bytes), StartingHeap.most_words(max_heap)),
      else: min_heap_words(0, max_heap)
  end

  @doc false
  # The heap a call that builds its body up front starts with, before the
  # limit caps it (`StartingHeap.most_words/1`).
  @spec presized_words(non_neg_integer()) :: pos_integer()
  def presized_words(body_bytes) do
    by_two = div(body_bytes, @presized_bytes_per_word)

    if by_two <= @presized_max_words,
      do: max(by_two, small_body_words(body_bytes)),
      else: max(div(body_bytes, @min_heap_bytes_per_word), @presized_max_words)
  end

  defp small_body_words(body_bytes) do
    (body_bytes * @presized_small_words_per_byte)
    |> max(@min_heap_floor_words)
    |> min(@presized_floor_words)
  end

  @doc false
  # A word per four body bytes, at least the floor, at most what the
  # limit allows (`StartingHeap.most_words/1`).
  @spec min_heap_words(non_neg_integer(), pos_integer()) :: pos_integer()
  def min_heap_words(body_bytes, max_heap) do
    div(body_bytes, @min_heap_bytes_per_word)
    |> max(@min_heap_floor_words)
    |> min(StartingHeap.most_words(max_heap))
  end

  # The heap and the reference-counted binaries the worker holds, in
  # bytes: what `include_shared_binaries` counts, read without waiting for
  # a garbage collection. The binaries are the virtual binary heap, a
  # counter the VM moves as each binary is made or grown, so a string
  # doubled in place shows at once; it is the sum the `:binary` list gives,
  # which the worker would build a tuple per binary for, every reading (a
  # quarter of a call's time on a body of 64,000 records).
  defp memory(worker) do
    case Process.info(worker, [:total_heap_size, :garbage_collection_info]) do
      [total_heap_size: words, garbage_collection_info: gc] ->
        (words + gc[:bin_vheap_size] + gc[:bin_old_vheap_size]) *
          :erlang.system_info(:wordsize)

      nil ->
        0
    end
  end

  # The tenant's state from `Script.Cache`: the tenant is the owner whose
  # limit keeps it.
  defp fetch(hash, source, {cache, owner}), do: Cache.fetch(hash, source, cache, owner)

  defp work(source, hash, env, cache, max_string_bytes) do
    case fetch(hash, source, cache) do
      {:ok, prepared} ->
        if Map.get(env, :records),
          do: Lua.run_records(prepared, env, max_string_bytes),
          else: Lua.run(prepared, env, max_string_bytes)

      {:error, message} ->
        {:error, {:lua, message}}
    end
  catch
    kind, reason -> crash(kind, reason, __STACKTRACE__)
  end

  # The call process ended on what was no Lua error (one the run catches,
  # `Script.Lua`): a bug of the proxy's, not the script's. The step's error
  # names the exception and never its message or reason, which may quote
  # what the process held, a value read from a secret store among them,
  # with no Luerl state left to scrub it with (`StoreApi.scrub/2`). The log
  # line says where, by the stack trace's arities, not its arguments.
  defp crash(kind, reason, stacktrace) do
    what =
      case Exception.normalize(kind, reason, stacktrace) do
        %{__struct__: module} = exception when is_exception(exception) -> inspect(module)
        _reason -> to_string(kind)
      end

    Logger.error(
      "A Script call process crashed (#{what}); its message is not kept, " <>
        "since it may quote values the script read:\n" <>
        Exception.format_stacktrace(arities(stacktrace))
    )

    {:error, {:crash, "the script process crashed (#{what})"}}
  end

  defp crash_message({exception, stacktrace}) when is_exception(exception),
    do: crash(:error, exception, stacktrace)

  defp crash_message(reason), do: crash(:exit, reason, [])

  defp arities(stacktrace) do
    Enum.map(stacktrace, fn
      {module, function, args, location} when is_list(args) ->
        {module, function, length(args), location}

      entry ->
        entry
    end)
  end
end
