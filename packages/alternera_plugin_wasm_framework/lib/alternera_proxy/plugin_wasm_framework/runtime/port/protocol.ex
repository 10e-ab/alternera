defmodule AlterneraProxy.PluginWasmFramework.Runtime.Port.Protocol do
  @moduledoc """
  The frames between the node and `alternera_wasm_host serve`, over the
  port with `{:packet, 4}`. A frame is one tag byte and fixed
  little-endian fields, then bytes to its end. The framework's own frames
  (`PluginWasmFramework.Frame`) travel inside as bytes.

  Node to host: `H` hello; `L` load (digest, pinned, the compiled file's
  path); `U` unload; `C` call (digest, flags, timeout ms, memory bytes,
  free bytes, export, input); `R` a host call's answer (1 and the reply,
  or 0: refused); `B` a body piece (1 and the bytes, or 0: no such body);
  `G` a growth answer (1 allowed, 0 refused); `X` cancel.

  Host to node: `h` hello (protocol, Wasmtime version, target); `l`
  loaded (0 and whether `_initialize` is exported, or 1 and why not);
  `c` a host call (op, arg); `b` a body read (which, offset, length);
  `g` growth (the bytes wanted in all); `r` the result (outcome, the
  memory's size, then the reply or a trap's text).

  The host speaks only to answer, and inside a call to ask: whoever owns
  the port reads every frame there is.
  """

  @version 1
  @takes_input 1

  @outcomes %{0 => :ok, 1 => :trap, 2 => :timeout, 3 => :memory_limit, 4 => :not_loaded}

  @doc "The protocol version this side speaks."
  @spec version() :: pos_integer()
  def version, do: @version

  @spec hello() :: binary()
  def hello, do: "H"

  @doc "Decodes an `h` frame."
  @spec decode_hello(binary()) ::
          {:ok, %{protocol: non_neg_integer(), wasmtime: String.t(), target: String.t()}}
          | :error
  def decode_hello(<<"h", protocol::little-16, len, wasmtime::binary-size(len), target::binary>>),
    do: {:ok, %{protocol: protocol, wasmtime: wasmtime, target: target}}

  def decode_hello(_other), do: :error

  @spec load(binary(), boolean(), Path.t()) :: iodata()
  def load(<<_::binary-size(32)>> = raw, pinned?, path),
    do: ["L", raw, if(pinned?, do: 1, else: 0), path]

  @spec call(binary(), String.t(), iodata() | :none, map(), non_neg_integer()) :: iodata()
  def call(<<_::binary-size(32)>> = raw, export, input, limits, free) do
    flags = if input == :none, do: 0, else: @takes_input
    input = if input == :none, do: [], else: input

    [
      "C",
      raw,
      flags,
      <<limits.timeout_ms::little-32, limits.memory_bytes::little-64, free::little-64,
        byte_size(export)::little-16>>,
      export,
      input
    ]
  end

  @doc "A host call's answer: the guest-facing reply, or a refusal."
  @spec host_reply(iodata() | :refused) :: iodata()
  def host_reply(:refused), do: <<"R", 0>>
  def host_reply(reply), do: ["R", 1, reply]

  @spec body(binary() | :none) :: iodata()
  def body(:none), do: <<"B", 0>>
  def body(bytes), do: ["B", 1, bytes]

  @spec grow(boolean()) :: binary()
  def grow(true), do: <<"G", 1>>
  def grow(false), do: <<"G", 0>>

  @spec cancel() :: binary()
  def cancel, do: "X"

  @doc "A frame from the host, decoded."
  @spec decode(binary()) ::
          {:host_call, String.t(), binary()}
          | {:body_read, :request | :response, non_neg_integer(), non_neg_integer()}
          | {:grow, non_neg_integer()}
          | {:result, atom(), non_neg_integer(), binary()}
          | {:loaded, boolean()}
          | {:load_failed, String.t()}
          | {:unknown, binary()}
  def decode(<<"c", len::little-32, op::binary-size(len), arg::binary>>),
    do: {:host_call, op, arg}

  def decode(<<"b", which, offset::little-64, len::little-32>>),
    do: {:body_read, if(which == 1, do: :response, else: :request), offset, len}

  def decode(<<"g", want::little-64>>), do: {:grow, want}

  def decode(<<"r", kind, memory::little-64, payload::binary>>),
    do: {:result, Map.get(@outcomes, kind, :trap), memory, payload}

  def decode(<<"l", 0, initialize>>), do: {:loaded, initialize == 1}
  def decode(<<"l", 1, reason::binary>>), do: {:load_failed, reason}
  def decode(other), do: {:unknown, other}

  @doc """
  Sends `frame`; false when the port is closed (the host died, or was
  killed by another call on it).
  """
  @spec send_frame(port(), iodata()) :: boolean()
  def send_frame(port, frame) do
    Port.command(port, frame)
    true
  rescue
    ArgumentError -> false
  end

  @doc """
  Loads a compiled module into the port this process owns and waits for
  the answer, at most `timeout` ms. `{:no_answer, reason}` when none came
  in time: the host may still answer, so the process must not serve
  another call.
  """
  @spec load_into(port(), binary(), boolean(), Path.t(), timeout()) ::
          :ok | {:error, String.t()} | {:no_answer, String.t()}
  def load_into(port, raw, pinned?, path, timeout \\ 30_000) do
    if send_frame(port, load(raw, pinned?, path)) do
      receive do
        {^port, {:data, <<"l", _::binary>> = frame}} ->
          case decode(frame) do
            {:loaded, _initialize?} -> :ok
            {:load_failed, reason} -> {:error, reason}
          end

        {^port, {:exit_status, status}} ->
          {:error, "the host exited with status #{status}"}
      after
        timeout -> {:no_answer, "the host did not answer a load within #{timeout} ms"}
      end
    else
      {:error, "the host's port is closed"}
    end
  end
end
