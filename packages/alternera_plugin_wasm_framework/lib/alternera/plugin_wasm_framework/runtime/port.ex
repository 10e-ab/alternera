defmodule Alternera.PluginWasmFramework.Runtime.Port do
  @moduledoc """
  `PluginWasmFramework.Runtime` in OS processes: the package's own host
  program, `alternera_wasm_host` (`native/alternera_wasm_host/`, Wasmtime
  47.0.2, the version wasmex 0.15.1 carries), run as Erlang ports by
  `Runtime.Port.Pool`. A fault, a hang or a compiler bug costs one OS
  process, never the node.

      config :alternera_plugin_wasm_framework, runtime: :port

  `prepare/1` compiles in a process of its own into the node's cache of
  compiled modules (`Runtime.Port.Compiler`) and answers a handle to the
  file. `call/5`:

    1. checks a process out of the pool (the caller becomes its port's
       owner), or, for a call made while a holder up the caller's chain is
       parked in a host call, borrows that holder's port
       (`Pool.held_port/0`): a nested call runs in a second instance in the
       same process. The port is lent only for the host call's length,
       and taken back only once every borrow deeper ended (`Pool.lend/3`,
       `Pool.reclaim/4`);
    2. takes a slot (`PluginWasmFramework.Slots`);
    3. sends one `C` frame and serves what the guest asks for until its
       result: host calls with `host.call` (the slot goes back meanwhile,
       as with wasmex), body pieces with `host.body`, and growth past the
       call's free floor, claimed through `Plugin.Host.claim_held_bytes/2`
       when the limits say `claim: true`;
    4. hands the port back. The host drops the instance after it answered,
       so Wasmtime resets its slot while the node already has the result.

  The time a slot is held is the guest's running time, reported as
  `guest_us`: the guest's work outside the BEAM, which its reductions
  leave out.

  A module a process has not loaded answers "not loaded" and is loaded
  from its compiled file and called again, once. The host interrupts a
  guest at its deadline itself (an epoch ticker on a thread of its own) and
  answers a time-out; past the deadline the caller cancels a host call it
  cannot resume, and kills the OS process when no result came
  `@backstop_ms` after the deadline (or after its last answer, when a host
  call ran past the deadline). A host function that raises or exits kills
  the process too, since its guest waits for an answer that will not come,
  and the error goes on.
  """

  @behaviour Alternera.PluginWasmFramework.Runtime

  require Logger

  alias Alternera.Plugin.Host
  alias Alternera.PluginWasmFramework.Modules
  alias Alternera.PluginWasmFramework.Runtime
  alias Alternera.PluginWasmFramework.Runtime.Port.Compiler
  alias Alternera.PluginWasmFramework.Runtime.Port.Pool
  alias Alternera.PluginWasmFramework.Runtime.Port.Protocol
  alias Alternera.PluginWasmFramework.Slots

  # How long past the deadline a missing result is waited for before the
  # OS process is killed: the host interrupts within 2 ms of the deadline.
  @backstop_ms 250
  @default_free_mib 8
  @mib 1_048_576

  @enforce_keys [:digest, :raw, :path, :initialize?]
  defstruct [:digest, :raw, :path, :initialize?]

  @typedoc "A compiled module: its digest (hex and raw) and its compiled file."
  @type t :: %__MODULE__{
          digest: String.t(),
          raw: binary(),
          path: Path.t(),
          initialize?: boolean()
        }

  @impl Runtime
  def max_running, do: Slots.processors()

  @impl Runtime
  def prepare(wasm) when is_binary(wasm) do
    digest = Modules.digest(wasm)

    with {:ok, compiled} <- Compiler.compile(wasm, digest) do
      {:ok,
       %__MODULE__{
         digest: digest,
         raw: Base.decode16!(digest, case: :lower),
         path: compiled.path,
         initialize?: compiled.initialize?
       }}
    end
  end

  @impl Runtime
  def preload(%__MODULE__{} = module), do: Pool.preload(module)

  @impl Runtime
  def discard(%__MODULE__{path: path}) do
    case File.rm(path) do
      :ok ->
        :ok

      {:error, :enoent} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "Could not remove a compiled module #{path}: #{:file.format_error(reason)}"
        )
    end
  end

  @doc """
  The bytes of guest memory a call may take before its growth is claimed
  (`:guest_free_mib` in the framework's env, 8: the Body × floor).
  """
  @spec free_bytes() :: non_neg_integer()
  def free_bytes do
    case Application.get_env(:alternera_plugin_wasm_framework, :guest_free_mib) do
      mib when is_integer(mib) and mib >= 0 -> mib * @mib
      _unset -> @default_free_mib * @mib
    end
  end

  @impl Runtime
  def call(%__MODULE__{} = module, export, input, limits, host) do
    call = %{
      module: module,
      export: export,
      input: input,
      limits: limits,
      host: host,
      deadline: now() + limits.timeout_ms,
      tenant: Map.get(limits, :tenant),
      # A guest of a called pipeline takes its first slot as a resuming one
      # (`Slots.acquire_first/5`).
      nested?: Map.get(limits, :nested, false),
      slot: nil,
      # The guest's running time so far: a slot is held exactly while it
      # runs (`stopped_running/1`), never during a host call.
      ran_us: 0,
      running_since: nil,
      claims: [],
      # What the guest may hold without a claim: the free floor is not
      # claimed, only growth past it.
      claimed: if(Map.get(limits, :claim, false), do: free_bytes(), else: 0),
      refused: nil,
      # Whose table row says who drives the port, and this call's depth
      # in its OS process (`Pool.lend/3`).
      lender: self(),
      depth: 1,
      # When the node last answered the host, for the backstop.
      answered: nil
    }

    case Pool.held_port() do
      {:ok, holder, port, depth} -> nested(%{call | lender: holder, depth: depth}, port)
      :none -> leased(call)
    end
  end

  defp leased(call) do
    case Pool.checkout(call.deadline) do
      {:ok, lease} ->
        Pool.hold(lease.port)

        try do
          result = with_slot(call, lease.port, lease.os_pid)
          Pool.unhold(lease.port)
          Pool.checkin(lease)
          result
        catch
          # A host function failed (`guarded/3` killed the process): the
          # port is closed, never handed back for another call.
          kind, reason ->
            stack = __STACKTRACE__
            Pool.unhold(lease.port)
            close(lease.port)
            :erlang.raise(kind, reason, stack)
        end

      :busy ->
        {:timeout, no_stats(), call.host.state}

      {:error, reason} ->
        Logger.error("A WebAssembly call could not run: #{reason}")
        {{:error, {:trap, "the runtime is unavailable"}}, no_stats(), call.host.state}
    end
  end

  # A call while a holder up this process's chain is parked in a host
  # call: on its port, taken for this call (`Pool.held_port/0`), which is
  # silent until the parked driver answers. The driver it was connected
  # to gets it back, then the depth below is lendable again.
  defp nested(call, port) do
    with {:connected, owner} <- Port.info(port, :connected),
         {:os_pid, os_pid} <- Port.info(port, :os_pid) do
      borrowed? = owner != self()
      if borrowed?, do: Port.connect(port, self())

      try do
        with_slot(call, port, os_pid)
      after
        if borrowed?, do: connect_back(port, owner)
        Pool.give_back(call.lender, port, call.depth)
      end
    else
      nil -> stopped(call)
    end
  rescue
    ArgumentError -> stopped(call)
  end

  defp connect_back(port, owner) do
    Port.connect(port, owner)
    Process.unlink(port)
  rescue
    ArgumentError -> :ok
  end

  defp with_slot(call, port, os_pid) do
    case Slots.acquire_first(self(), call.tenant, call.deadline, call.nested?) do
      {:ok, slot} ->
        {result, stats, call} = run(started_running(call, slot), port, os_pid, :first)
        call = stopped_running(call)
        if call.slot, do: Slots.release(call.slot)
        release_claims(call)
        {result, %{stats | guest_us: call.ran_us}, call.host.state}

      :busy ->
        {:timeout, no_stats(), call.host.state}
    end
  end

  # The host is given the time left, not `timeout_ms`: the checkout, the
  # slot and a load came out of the call's deadline already.
  defp run(call, port, os_pid, attempt) do
    case call.deadline - now() do
      left when left > 0 -> send_call(call, port, os_pid, attempt, left)
      _none -> {:timeout, no_stats(), call}
    end
  end

  defp send_call(call, port, os_pid, attempt, left) do
    free = if Map.get(call.limits, :claim, false), do: free_bytes(), else: 0xFFFF_FFFF_FFFF_FFFF
    limits = %{call.limits | timeout_ms: left}
    frame = Protocol.call(call.module.raw, call.export, call.input, limits, free)

    if Protocol.send_frame(port, frame) do
      case serve(call, port, os_pid) do
        {:result, :not_loaded, _memory, _payload, call} when attempt == :first ->
          load(call, port, os_pid)

        {:result, kind, memory, payload, call} ->
          {result(kind, payload, call), %{memory_bytes: memory, guest_us: 0}, call}

        {:stopped, reason, call} ->
          Logger.error("A WebAssembly host process stopped in a call: #{reason}")
          {{:error, {:trap, "the runtime stopped unexpectedly"}}, no_stats(), call}

        {:timeout, call} ->
          {:timeout, no_stats(), call}
      end
    else
      {elem(stopped(call), 0), no_stats(), call}
    end
  end

  defp load(call, port, os_pid) do
    module = call.module

    wait = max(call.deadline - now(), 1)

    case Protocol.load_into(port, module.raw, Pool.preloaded?(module.raw), module.path, wait) do
      :ok ->
        run(call, port, os_pid, :again)

      {:error, reason} ->
        Logger.error("A WebAssembly host could not load #{module.digest}: #{reason}")
        {{:error, {:trap, "the runtime could not load the module"}}, no_stats(), call}

      {:no_answer, reason} ->
        # The host may still answer; that late frame would reach the
        # port's next owner in the middle of its call. The process goes.
        Logger.error("A WebAssembly host did not load #{module.digest}; killing it: #{reason}")
        kill(port, os_pid)
        {:timeout, no_stats(), call}
    end
  end

  defp result(_kind, _payload, %{refused: {kind, message}}),
    do: {:error, {:claim_refused, kind, message}}

  defp result(:ok, <<value::little-signed-64>>, %{input: :none}), do: {:ok, value}
  defp result(:ok, reply, _call), do: {:ok, reply}
  defp result(:trap, text, _call), do: {:error, {:trap, text}}
  defp result(:timeout, _payload, _call), do: :timeout
  defp result(:memory_limit, _payload, _call), do: :memory_limit
  defp result(:not_loaded, _payload, _call), do: {:error, {:trap, "the module was not loaded"}}

  # The caller's side of one call: everything the host asks until its
  # result.
  defp serve(call, port, os_pid) do
    receive do
      {^port, {:data, frame}} ->
        case Protocol.decode(frame) do
          {:host_call, op, arg} -> host_call(call, port, os_pid, op, arg)
          {:body_read, which, offset, len} -> body_read(call, port, os_pid, which, offset, len)
          {:grow, want} -> grow(call, port, os_pid, want)
          {:result, kind, memory, payload} -> {:result, kind, memory, payload, call}
          other -> violation(call, port, os_pid, other)
        end

      {^port, {:exit_status, status}} ->
        {:stopped, "exit status #{status}", call}
    after
      max(max(call.deadline, call.answered || call.deadline) + @backstop_ms - now(), 0) ->
        backstop(call, port, os_pid)
    end
  end

  defp host_call(call, port, os_pid, op, arg) do
    # The guest waits off the processor while the host call runs, which
    # may run another language step (on this same port, lent meanwhile).
    call = stopped_running(call)
    Slots.release(call.slot)
    call = %{call | slot: nil}
    Pool.lend(call.lender, port, call.depth)
    {reply, state} = guarded(call, os_pid, fn -> host_reply(call.host, op, arg) end)
    call = %{call | host: %{call.host | state: state}}

    case Pool.reclaim(call.lender, port, call.depth, call.deadline) do
      :ok ->
        case Slots.resume(self(), call.tenant, call.deadline) do
          {:ok, slot} ->
            answer(
              started_running(call, slot),
              port,
              os_pid,
              Protocol.host_reply(reply),
              "a host call"
            )

          :busy ->
            # Past the deadline: the host unwinds the guest and answers a
            # time-out.
            answer(call, port, os_pid, Protocol.cancel(), "a host call")
        end

      :closed ->
        {:stopped, "the port closed during a host call", call}

      :timeout ->
        # A borrower that outlived the host call (an Async step's task)
        # still runs in the process past this call's deadline: the host
        # runs its calls as a stack, so this one cannot resume above it.
        Logger.error(
          "A WebAssembly call's process was still borrowed at its deadline; killing it"
        )

        Compiler.kill(os_pid)
        {:timeout, call}
    end
  end

  # Sends the host what it waits for and serves on; the backstop then
  # counts from this answer when it came past the deadline.
  defp answer(call, port, os_pid, frame, during) do
    if Protocol.send_frame(port, frame),
      do: serve(%{call | answered: now()}, port, os_pid),
      else: {:stopped, "the port closed during #{during}", call}
  end

  # A host function that raises or exits leaves the guest waiting for an
  # answer that will not come: the process is killed, so it is neither
  # checked in nor lent in mid-call, what the call holds goes back, and
  # the error goes on.
  defp guarded(call, os_pid, fun) do
    fun.()
  catch
    kind, reason ->
      stack = __STACKTRACE__

      Logger.error(
        "A WebAssembly host function failed; killing its process: " <>
          Exception.format_banner(kind, reason, stack)
      )

      Compiler.kill(os_pid)
      if call.slot, do: Slots.release(call.slot)
      release_claims(call)
      :erlang.raise(kind, reason, stack)
  end

  defp host_reply(host, op, arg) do
    case host.call.(op, arg, host.state) do
      {{:ok, answer}, state} -> {[0 | answer], state}
      {{:error, type, message}, state} -> {[1, field(type), field(message)], state}
    end
  end

  defp field(text) do
    text = IO.iodata_to_binary(text)
    [<<byte_size(text)::little-32>>, text]
  end

  defp body_read(call, port, os_pid, which, offset, len) do
    {bytes, state} =
      guarded(call, os_pid, fn -> call.host.body.(which, offset, len, call.host.state) end)

    call = %{call | host: %{call.host | state: state}}
    answer(call, port, os_pid, Protocol.body(bytes), "a body read")
  end

  # Growth past the free floor: the difference claimed against the
  # application's held-bytes budget, given back when the call ends.
  defp grow(call, port, os_pid, want) do
    {allowed?, call} =
      if not Map.get(call.limits, :claim, false) or want <= call.claimed do
        {true, call}
      else
        case guarded(call, os_pid, fn -> Host.claim_held_bytes(want - call.claimed, 1) end) do
          {:ok, claim} ->
            {true, %{call | claims: [claim | call.claims], claimed: want}}

          {:error, kind, message} ->
            {false, %{call | refused: {kind, message}}}
        end
      end

    answer(call, port, os_pid, Protocol.grow(allowed?), "a growth")
  end

  defp release_claims(call), do: Enum.each(call.claims, &Host.release_held_bytes/1)

  defp violation(call, port, os_pid, frame) do
    Logger.error("A WebAssembly host process sent #{inspect(frame, limit: 8)} in a call")
    kill(port, os_pid)
    {:stopped, "a frame out of protocol", call}
  end

  # No result well past the deadline: the guest is stuck where the host's
  # interrupt does not reach, or the host is. The process goes.
  defp backstop(call, port, os_pid) do
    Logger.error(
      "A WebAssembly host process did not answer #{@backstop_ms} ms past its deadline; killing it"
    )

    kill(port, os_pid)
    {:timeout, call}
  end

  # Kills the OS process and waits for its port to close, dropping what it
  # sent before it went, so nothing reaches this process's mailbox later.
  # A port already closed means its process is gone: its pid is not
  # signalled, since it may be another process's by now.
  defp kill(port, os_pid) do
    if Port.info(port) != nil, do: Compiler.kill(os_pid)
    drain(port)
  end

  defp close(port) do
    Port.close(port)
  rescue
    ArgumentError -> :ok
  end

  defp drain(port) do
    receive do
      {^port, {:exit_status, _status}} -> :ok
      {^port, _other} -> drain(port)
    after
      1_000 -> close(port)
    end
  end

  defp stopped(call) do
    Logger.error("A WebAssembly call found its host process gone")
    {{:error, {:trap, "the runtime stopped unexpectedly"}}, no_stats(), call.host.state}
  end

  # `guest_us` is 0 where the guest never ran (no port, no slot); a call
  # that got a slot reports its running time (`with_slot/3`).
  defp no_stats, do: %{memory_bytes: 0, guest_us: 0}

  defp started_running(call, slot), do: %{call | slot: slot, running_since: now_us()}

  defp stopped_running(%{running_since: nil} = call), do: call

  defp stopped_running(call),
    do: %{call | ran_us: call.ran_us + now_us() - call.running_since, running_since: nil}

  defp now_us, do: System.monotonic_time(:microsecond)
  defp now, do: System.monotonic_time(:millisecond)
end
