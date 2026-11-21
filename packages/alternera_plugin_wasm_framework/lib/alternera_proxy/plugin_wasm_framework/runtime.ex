defmodule AlterneraProxy.PluginWasmFramework.Runtime do
  @moduledoc """
  The WebAssembly runtime a language step runs its module on, as a
  behaviour, so the binding underneath can be replaced without touching
  anything above it. Nothing outside an implementation names the binding,
  its engine, epochs or fuel: callers speak in `t:limits/0` and
  `t:host/0`.

  `prepare/1` compiles a module once (`PluginWasmFramework.Modules` keeps
  the result per node). `call/5` runs one export of it in a **fresh store
  and instance**, never reused, with the call's limits; the instance is
  gone when it returns. The implementation is configured under `:runtime`:

      config :alternera_plugin_wasm_framework, :runtime,
        AlterneraProxy.PluginWasmFramework.Runtime.Wasmex

  `Runtime.Wasmex` is the default.

  ## A call

  `input` is written into the guest through its `alternera_alloc` export
  and the export is called with its pointer and length; the export answers
  `(ptr << 32) | len` of its reply, which is read back. Host calls the
  guest makes on the way (`alternera.host_call`, `alternera.body_read`;
  `c_src/alternera_guest.h`) are served by `host` **in the process that
  called `call/5`**, so a host function may use what lives there (a
  `pipeline.call` runs the pipeline in the request's process).

  The result is one of:

    * `{:ok, reply}`: the export's reply bytes;
    * `{:error, {:trap, message}}`: the guest trapped (a fault, an
      unreachable, a host call that failed at the runtime's level);
    * `:timeout`: the call ran past `timeout_ms` and was interrupted;
    * `:memory_limit`: the guest could not even start or take its input
      within `memory_bytes`.

  A refusal inside the call (the guest's allocator got no memory) is not
  a runtime result: the guest reports it in its reply frame
  (`PluginWasmFramework.Frame`). A guest whose language aborts on a
  refused allocation (Rust's does) traps instead; when it exports
  `alternera_allocation_refused` and that answers 1 after the trap, the
  result is `:memory_limit`. Beside the result comes what the call
  used (`t:stats/0`): the guest's memory at the end of the call, which is
  its peak, since WebAssembly memory only grows.
  """

  @typedoc """
  What one call may use: wall-clock milliseconds and bytes of guest
  memory, and optionally the `tenant` the call runs for, which the node's
  limit on guests running at once shares its slots between
  (`Runtime.Wasmex.Slots`); a call with none counts under `nil`.
  """
  @type limits :: %{
          required(:timeout_ms) => pos_integer(),
          required(:memory_bytes) => pos_integer(),
          optional(:tenant) => term()
        }

  @typedoc """
  What serves the guest's host calls, in the calling process, threading
  `state` from one host call to the next:

    * `call`: `(op, arg, state) -> {{:ok, answer} | {:error, type,
      message}, state}`, for `alternera.host_call`; `answer` is the
      operation's JSON text;
    * `body`: `(which, offset, len, state) -> {binary | :none, state}`, for
      `alternera.body_read`; `which` is `:request` or `:response`, and
      `:none` says the step holds no such body.

  `call/5` answers the last state beside its result.
  """
  @type host :: %{
          state: term(),
          call: (String.t(), binary(), term() ->
                   {{:ok, iodata()} | {:error, String.t(), String.t()}, term()}),
          body: (:request | :response, non_neg_integer(), non_neg_integer(), term() ->
                   {binary() | :none, term()})
        }

  @type result :: {:ok, binary()} | {:error, {:trap, String.t()}} | :timeout | :memory_limit

  @typedoc "What a call used: `memory_bytes`, the guest's memory at its end (its peak)."
  @type stats :: %{memory_bytes: non_neg_integer()}

  @doc "Compiles `wasm` once, for any number of calls."
  @callback prepare(wasm :: binary()) :: {:ok, term()} | {:error, String.t()}

  @doc "Runs `export` of a prepared module on `input` in a fresh instance."
  @callback call(
              prepared :: term(),
              export :: String.t(),
              input :: iodata(),
              limits(),
              host()
            ) :: {result(), stats(), host_state :: term()}

  @doc "The configured implementation."
  @spec impl() :: module()
  def impl,
    do:
      Application.get_env(
        :alternera_plugin_wasm_framework,
        :runtime,
        AlterneraProxy.PluginWasmFramework.Runtime.Wasmex
      )

  @doc "A host that serves nothing: every host call fails and no body is held."
  @spec no_host() :: host()
  def no_host do
    %{
      state: nil,
      call: fn op, _arg, state ->
        {{:error, "unavailable", "#{op} is not available here"}, state}
      end,
      body: fn _which, _offset, _len, state -> {:none, state} end
    }
  end
end
