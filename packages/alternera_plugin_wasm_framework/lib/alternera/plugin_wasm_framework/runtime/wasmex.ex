defmodule Alternera.PluginWasmFramework.Runtime.Wasmex do
  @moduledoc """
  `PluginWasmFramework.Runtime` on wasmex 0.18.1, a precompiled NIF over
  Wasmtime. Experimental: the binding is chosen for good at the gate after
  the first language plugin, with numbers from the Observatory.

  One engine per node (`engine/0`, Cranelift optimising for speed), every
  module compiled with it once (`prepare/1`). A call (`call/5`):

    1. spawns a worker process and takes a slot for it
       (`PluginWasmFramework.Slots`, the node's limit on guests running at
       once); the worker then creates a WASI store with nothing
       granted (no directories, no environment, no arguments; standard
       streams go nowhere) and the store memory limit `memory_bytes`, and
       instantiates the module in it, with `alternera.host_call` and
       `alternera.body_read` as its imports;
    2. calls `_initialize` when the module exports it (a reactor that was
       not pre-initialised), then `alternera_alloc` for the input, writes
       it, and calls the export with the input's pointer and length;
    3. reads the reply and the memory's size, and exits: the store and the
       instance go with the worker's references, at once rather than at
       the calling process's next garbage collection (the calling process
       is the request's, long-lived, and a store holds up to the call's
       whole memory limit).

  wasmex delivers each import call to the process that made the instance,
  as `{:invoke_callback, …}`, and takes the answer through
  `Wasmex.Native.instance_receive_callback_result/3`. The worker reads the
  call's arguments out of guest memory, relays the request to the calling
  process, which serves it with the call's `host` functions (so a
  `pipeline.call` runs there), and writes the answer back: a buffer from
  the guest's own `alternera_alloc`, called through the callback's caller.

  The timeout is wasmex's, per export call: on expiry it interrupts the
  guest at its next epoch check (its ticker runs every 10 ms) and sends
  **no reply**, so the worker's own `receive … after` is the answer. For
  50 ms past the deadline the worker answers every host call with a
  failure, which unwinds the guest, rather than leave a store blocked on a
  callback nobody answers; anything later that reaches the dead worker's
  mailbox is dropped with it, and wasmex fails the import once the
  callback's token is collected. The calling process keeps its own
  deadline a second past the worker's and kills the worker when it is
  missed, then drops what the worker sent before it went
  (`flush/1`), as `Script.Sandbox` does for its call process.
  """

  @behaviour Alternera.PluginWasmFramework.Runtime

  require Logger

  alias Alternera.PluginWasmFramework.Runtime
  alias Alternera.PluginWasmFramework.Slots
  alias Wasmex.Engine
  alias Wasmex.EngineConfig
  alias Wasmex.Instance
  alias Wasmex.Memory
  alias Wasmex.Module
  alias Wasmex.Store
  alias Wasmex.StoreLimits
  alias Wasmex.Wasi.WasiOptions

  # How long past the deadline host calls are refused before the worker
  # gives up on the guest: past wasmex's 10 ms epoch tick, with room.
  @grace_ms 50
  # How long past the worker's deadline the caller waits for its answer.
  @caller_slack_ms 1_000
  # How long a timed-out worker keeps its slot waiting for the guest to stop.
  @settle_ms 5_000

  @engine_key {__MODULE__, :engine}
  @required_exports ~w(alternera_abi alternera_alloc alternera_run alternera_check memory)
  @abi 0

  # What a store may hold besides its memory: a module may declare a table
  # with millions of elements or more than one memory, which the memory
  # limit does not count. One instance, one memory, a few tables.
  @max_tables 4
  @max_table_elements 1_000_000

  @enforce_keys [:module, :initialize?]
  defstruct [:module, :initialize?]

  @typedoc "A compiled module: the wasmex module and whether it needs `_initialize`."
  @type t :: %__MODULE__{module: Module.t(), initialize?: boolean()}

  @doc """
  The node's engine, made on first use. Two first calls at once make it
  once: a module compiled with an engine that lost the race cannot be
  instantiated in a store of the winner, and its epoch ticker stops when
  it is collected.
  """
  @spec engine() :: Engine.t()
  def engine do
    case :persistent_term.get(@engine_key, nil) do
      nil -> :global.trans({@engine_key, self()}, &make_engine/0, [node()])
      engine -> engine
    end
  end

  defp make_engine do
    case :persistent_term.get(@engine_key, nil) do
      nil ->
        {:ok, engine} = Engine.new(%EngineConfig{cranelift_opt_level: :speed})
        :persistent_term.put(@engine_key, engine)
        engine

      engine ->
        engine
    end
  end

  @doc """
  One guest fewer than wasmex's threads (the processors the node may use):
  a guest keeps its thread until the next epoch tick, which is a task on
  the same threads, so one stays free for the tick (`Slots`).
  """
  @impl Runtime
  def max_running, do: max(Slots.processors() - 1, 1)

  @impl Runtime
  def prepare(wasm) when is_binary(wasm) do
    {:ok, store} = Store.new(nil, engine())

    with {:ok, module} <- compile(store, wasm),
         exports = Module.exports(module),
         :ok <- required_exports(exports),
         prepared = %__MODULE__{module: module, initialize?: Map.has_key?(exports, "_initialize")},
         :ok <- abi(prepared) do
      {:ok, prepared}
    end
  end

  defp compile(store, wasm) do
    case Module.compile(store, wasm) do
      {:ok, module} ->
        {:ok, module}

      {:error, reason} ->
        # The runtime's reason names its own internals: logged, not shown.
        Logger.warning("A WebAssembly module did not compile: #{reason}")
        {:error, "the module does not compile"}
    end
  end

  defp required_exports(exports) do
    case Enum.reject(@required_exports, &Map.has_key?(exports, &1)) do
      [] -> :ok
      missing -> {:error, "the module does not export #{Enum.join(missing, ", ")}"}
    end
  end

  # The interface version the module was built for, from a throwaway
  # instance.
  defp abi(prepared) do
    limits = %{timeout_ms: 5_000, memory_bytes: 64 * 1024 * 1024}

    case call(prepared, "alternera_abi", :none, limits, Runtime.no_host()) do
      {{:ok, @abi}, _stats, _state} ->
        :ok

      {{:ok, other}, _stats, _state} ->
        {:error, "the module is built for interface version #{other}; this proxy speaks #{@abi}"}

      {other, _stats, _state} ->
        {:error, "the module's interface version could not be read: #{inspect(other)}"}
    end
  end

  @impl Runtime
  def call(%__MODULE__{} = prepared, export, input, limits, host) do
    caller = self()
    ref = make_ref()
    deadline = now() + limits.timeout_ms

    {worker, monitor} =
      spawn_monitor(fn ->
        # A worker outlives no caller: a host call it waits on would never
        # be answered, and it would hold its store until the node stops.
        watch = Process.monitor(caller)

        receive do
          {^ref, :go} -> :ok
          {:DOWN, ^watch, :process, ^caller, _reason} -> exit(:normal)
        end

        link = %{caller: caller, ref: ref, watch: watch}
        {outcome, unwinding} = work(prepared, export, input, limits, link, deadline)
        send(caller, {ref, :done, outcome})
        settle(unwinding)
      end)

    # `ran_us` is the guest's running time so far (`stopped_running/1`), 0
    # until a slot is granted.
    call = %{
      ref: ref,
      worker: worker,
      monitor: monitor,
      host: host,
      deadline: deadline,
      ran_us: 0,
      running_since: nil
    }

    # The slot is the worker's: it goes back when the worker exits.
    tenant = Map.get(limits, :tenant)
    call = Map.put(call, :tenant, tenant)

    case Slots.acquire_first(worker, tenant, deadline, Map.get(limits, :nested, false)) do
      {:ok, slot} ->
        send(worker, {ref, :go})

        call
        |> Map.merge(%{slot: slot, running_since: now_us()})
        |> serve(deadline + @caller_slack_ms)

      :busy ->
        stop(call)
    end
  end

  # The calling process: serves the worker's host requests until it
  # answers, stops, or misses its deadline.
  defp serve(%{ref: ref, worker: worker, monitor: monitor} = call, deadline) do
    receive do
      {^ref, :host, request} ->
        # The guest waits off its thread while the host call runs, which
        # may run another language step.
        Slots.release(call.slot)
        call = stopped_running(call)
        {reply, state} = host_reply(call.host, request)
        call = %{call | host: %{call.host | state: state}}

        case Slots.resume(worker, call.tenant, call.deadline) do
          {:ok, slot} ->
            send(worker, {ref, :host_reply, reply})
            serve(%{call | slot: slot, running_since: now_us()}, deadline)

          :busy ->
            stop(call)
        end

      {^ref, :done, {result, stats}} ->
        Process.demonitor(monitor, [:flush])
        {result, Map.put(stats, :guest_us, stopped_running(call).ran_us), call.host.state}

      {:DOWN, ^monitor, :process, ^worker, reason} ->
        flush(ref)
        # The reason may hold what the guest held: logged, never answered.
        Logger.error("A language module's runtime worker stopped: #{inspect(reason)}")

        {{:error, {:trap, "the runtime stopped unexpectedly"}},
         Map.put(no_stats(), :guest_us, stopped_running(call).ran_us), call.host.state}
    after
      max(deadline - now(), 0) -> stop(call)
    end
  end

  # A time-out: the worker is killed, and what it sent before it went is
  # dropped.
  defp stop(%{ref: ref, worker: worker, monitor: monitor} = call) do
    Process.exit(worker, :kill)

    receive do
      {:DOWN, ^monitor, :process, ^worker, _reason} -> :ok
    end

    flush(ref)
    {:timeout, Map.put(no_stats(), :guest_us, stopped_running(call).ran_us), call.host.state}
  end

  # The guest runs while it holds a slot, on wasmex's own threads, outside
  # the BEAM's schedulers: from the slot's grant to the host call that
  # gives it back, or to the end (`Runtime.t:stats/0`'s `guest_us`).
  defp stopped_running(%{running_since: since, ran_us: ran} = call) when is_integer(since),
    do: %{call | ran_us: ran + now_us() - since, running_since: nil}

  defp stopped_running(call), do: call

  defp now_us, do: System.monotonic_time(:microsecond)

  defp host_reply(host, {:call, op, arg}) do
    case host.call.(op, arg, host.state) do
      {{:ok, answer}, state} ->
        {[0 | answer], state}

      {{:error, type, message}, state} ->
        {[1, field(type), field(message)], state}
    end
  end

  defp host_reply(host, {:body, which, offset, len}),
    do: host.body.(which, offset, len, host.state)

  defp field(text) do
    text = IO.iodata_to_binary(text)
    [<<byte_size(text)::little-32>>, text]
  end

  # What the worker sent before it was killed: a host request, its answer.
  defp flush(ref) do
    receive do
      {^ref, _kind, _message} -> flush(ref)
    after
      0 -> :ok
    end
  end

  ## The worker

  # The outcome, and the store and memory of a guest that may still be
  # unwinding from its interrupt.
  defp work(prepared, export, input, limits, link, deadline) do
    store_limits = %StoreLimits{
      memory_size: limits.memory_bytes,
      memories: 1,
      instances: 1,
      tables: @max_tables,
      table_elements: @max_table_elements
    }

    with {:ok, store} <- Store.new_wasi(%WasiOptions{}, store_limits, engine()),
         {:ok, instance} <- instantiate(store, prepared.module),
         {:ok, memory} <- Instance.memory(store, instance) do
      call =
        Map.merge(link, %{store: store, instance: instance, memory: memory, deadline: deadline})

      case start(call, prepared, export, input) do
        # The store may still be unwinding the interrupted guest: its size
        # is not asked for.
        :timeout -> {{:timeout, no_stats()}, {store, memory}}
        {:error, {:trap, _}} = trap -> {{refused(call, trap), stats(store, memory)}, nil}
        outcome -> {{outcome, stats(store, memory)}, nil}
      end
    else
      {:error, _reason} = error -> {{runtime_error(error), no_stats()}, nil}
    end
  end

  defp stats(store, memory), do: %{memory_bytes: Memory.size(store, memory)}

  # A trap after a refused allocation is the memory limit, when the guest
  # says so: a language that aborts on a refused allocation cannot answer
  # it in its reply.
  defp refused(call, trap) do
    case Instance.function_export_exists(
           call.store,
           call.instance,
           "alternera_allocation_refused"
         ) &&
           invoke(call, "alternera_allocation_refused", []) do
      {:ok, [1]} -> :memory_limit
      _other -> trap
    end
  end

  defp start(call, prepared, export, input) do
    case initialize(call, prepared) do
      :ok -> run(call, export, input)
      {:error, _reason} = error -> runtime_error(error)
      other -> other
    end
  end

  # wasmex sends nothing when an interrupted guest has stopped, and the
  # guest holds a runtime thread until the next epoch tick: the worker,
  # which owns the slot, waits for a store request queued behind it.
  defp settle(nil), do: :ok

  defp settle({%Wasmex.StoreOrCaller{resource: store}, %Memory{resource: memory}}) do
    tag = make_ref()
    :ok = Wasmex.Native.memory_size(store, memory, {self(), tag})

    receive do
      {^tag, _size} -> :ok
    after
      @settle_ms ->
        Logger.warning(
          "A language module's guest was still running #{@settle_ms} ms past its time-out"
        )
    end
  end

  defp instantiate(store, module) do
    case Instance.new(store, module, imports()) do
      {:ok, instance} -> {:ok, instance}
      {:error, reason} -> {:error, "the module could not be instantiated: #{reason}"}
    end
  end

  # The callbacks are never called: wasmex sends each import call to this
  # process as a message, which `await/2` serves.
  defp imports do
    %{
      "alternera" => %{
        "host_call" => {:fn, [:i32, :i32, :i32, :i32], [:i64], fn _context, _, _, _, _ -> 0 end},
        "body_read" => {:fn, [:i32, :i64, :i32, :i32], [:i32], fn _context, _, _, _, _ -> -1 end}
      }
    }
  end

  defp initialize(_call, %{initialize?: false}), do: :ok

  defp initialize(call, _prepared) do
    case invoke(call, "_initialize", []) do
      {:ok, _values} -> :ok
      other -> other
    end
  end

  # An export that takes no input (`alternera_abi`) is called bare.
  defp run(call, export, :none) do
    case invoke(call, export, []) do
      {:ok, [value]} -> {:ok, value}
      other -> runtime_error(other)
    end
  end

  defp run(call, export, input) do
    input = IO.iodata_to_binary(input)

    with {:ok, ptr} <- alloc(call, byte_size(input)),
         :ok <- Memory.write_binary(call.store, call.memory, ptr, input),
         {:ok, [packed]} <- invoke(call, export, [ptr, byte_size(input)]) do
      read_packed(call, packed)
    else
      other -> runtime_error(other)
    end
  end

  # Room for the input, from the guest's own allocator: none is the memory
  # limit, met before the script ran.
  defp alloc(call, len) do
    case invoke(call, "alternera_alloc", [len]) do
      {:ok, [0]} -> :memory_limit
      {:ok, [ptr]} -> {:ok, ptr}
      other -> other
    end
  end

  defp read_packed(call, packed) do
    <<ptr::32, len::32>> = <<packed::64>>

    if ptr == 0,
      do: {:ok, <<>>},
      else: {:ok, Memory.read_binary(call.store, call.memory, ptr, len)}
  end

  # Calls an export and serves the import calls it makes until it answers.
  defp invoke(call, name, params) do
    left = call.deadline - now()

    if left <= 0 do
      :timeout
    else
      tag = make_ref()

      case Instance.call_exported_function(
             call.store,
             call.instance,
             name,
             params,
             {self(), tag},
             left
           ) do
        :ok -> await(call, tag)
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp await(call, tag) do
    receive do
      {^tag, result} ->
        result

      {:invoke_callback, "alternera", import, context, params, token} ->
        if now() >= call.deadline,
          do: refuse(token),
          else: answer(call, import, wrap(context), params, token)

        await(call, tag)

      {:DOWN, watch, :process, _caller, _reason} when watch == call.watch ->
        exit(:normal)
    after
      max(call.deadline - now(), 0) + @grace_ms ->
        refuse_waiting()
        :timeout
    end
  end

  # One import call: read its arguments, have the calling process serve it,
  # write the answer back.
  defp answer(call, "host_call", %{caller: caller, memory: memory}, params, token) do
    [op_ptr, op_len, arg_ptr, arg_len] = params
    op = Memory.read_binary(caller, memory, op_ptr, op_len)
    arg = if arg_len > 0, do: Memory.read_binary(caller, memory, arg_ptr, arg_len), else: <<>>
    reply = call |> relay({:call, op, arg}) |> IO.iodata_to_binary()

    packed =
      case guest_alloc(call, caller, byte_size(reply)) do
        0 ->
          0

        ptr ->
          :ok = Memory.write_binary(caller, memory, ptr, reply)
          <<packed::signed-64>> = <<ptr::32, byte_size(reply)::32>>
          packed
      end

    reply(token, [packed])
  end

  defp answer(call, "body_read", %{caller: caller, memory: memory}, params, token) do
    [which, offset, ptr, len] = params
    which = if which == 1, do: :response, else: :request

    # No more than fits in the guest's memory from `ptr`: the host reads
    # what is asked for before the write could refuse it.
    room = max(Memory.size(caller, memory) - max(ptr, 0), 0)
    len = len |> max(0) |> min(room)

    case relay(call, {:body, which, max(offset, 0), len}) do
      :none ->
        reply(token, [-1])

      bytes ->
        if byte_size(bytes) > 0, do: :ok = Memory.write_binary(caller, memory, ptr, bytes)
        reply(token, [byte_size(bytes)])
    end
  end

  defp answer(_call, _import, _context, _params, token), do: refuse(token)

  # The callback's caller and memory come as bare resources.
  defp wrap(%{caller: caller, memory: memory}),
    do: %{
      caller: Wasmex.StoreOrCaller.__wrap_resource__(caller),
      memory: Memory.__wrap_resource__(memory)
    }

  defp relay(%{caller: caller, ref: ref, watch: watch}, request) do
    send(caller, {ref, :host, request})

    receive do
      {^ref, :host_reply, reply} -> reply
      {:DOWN, ^watch, :process, ^caller, _reason} -> exit(:normal)
    end
  end

  # A buffer for a host call's answer, from inside the import call: through
  # its caller, the only way back into the guest while it waits.
  defp guest_alloc(call, caller, len) do
    tag = make_ref()

    :ok =
      Instance.call_exported_function(
        caller,
        call.instance,
        "alternera_alloc",
        [len],
        {self(), tag}
      )

    receive do
      {^tag, {:ok, [ptr]}} -> ptr
      {^tag, {:error, _reason}} -> 0
    end
  end

  defp reply(token, values),
    do: Wasmex.Native.instance_receive_callback_result(token, true, values)

  defp refuse(token), do: Wasmex.Native.instance_receive_callback_result(token, false, [])

  defp refuse_waiting do
    receive do
      {:invoke_callback, _namespace, _import, _context, _params, token} ->
        refuse(token)
        refuse_waiting()
    after
      0 -> :ok
    end
  end

  defp runtime_error({:error, reason}) when is_binary(reason) do
    if memory_refusal?(reason),
      do: :memory_limit,
      else: {:error, {:trap, reason}}
  end

  defp runtime_error(other), do: other

  # Instantiation over the limit: the module's initial memory alone is more
  # than the store allows.
  defp memory_refusal?(reason),
    do: String.contains?(reason, ["memory minimum size", "exceeds memory limits"])

  defp no_stats, do: %{memory_bytes: 0}

  defp now, do: System.monotonic_time(:millisecond)
end
