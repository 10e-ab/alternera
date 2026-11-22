defmodule AlterneraProxy.PluginWasmFramework.Modules do
  @moduledoc """
  The node's compiled language modules, one per module digest (SHA-256 of
  the `.wasm` bytes), kept in `:persistent_term`: compiling an interpreter
  takes 150 to 500 ms, so it happens once per node, when the language
  plugin's package starts (`load/2` from its application's `start/2`),
  not on the first request. A call finds its module by digest
  (`fetch/1`); a module not loaded yet is compiled then, once.

  A digest's entry is never replaced: a new build of a language is a new
  file with a new digest. `load/2` also remembers the entry by path, so a
  step's call does not read and hash the file each time; a file replaced
  in place is picked up when the node restarts. Two processes that miss at
  the same moment compile once: the second waits for the first's entry.
  """

  alias AlterneraProxy.PluginWasmFramework.Runtime

  require Logger

  @typedoc "A loaded module: its digest and what the runtime prepared."
  @type t :: %{digest: String.t(), runtime: module(), prepared: term()}

  @doc """
  Compiles the module at `path` (once per node) and answers its entry.
  Logs and answers the error when the file cannot be read or compiled.
  """
  @spec load(Path.t(), module()) :: {:ok, t()} | {:error, String.t()}
  def load(path, runtime \\ Runtime.impl()) do
    # A step calls this on every run: after the first load the path finds
    # its entry without reading or hashing the file again.
    case :persistent_term.get({__MODULE__, :path, runtime, path}, nil) do
      nil -> read(path, runtime)
      entry -> {:ok, entry}
    end
  end

  defp read(path, runtime) do
    case File.read(path) do
      {:ok, wasm} ->
        with {:ok, entry} <- prepare(wasm, runtime) do
          # A shipped language's module: every call of its plugin wants it.
          if function_exported?(runtime, :preload, 1), do: runtime.preload(entry.prepared)
          :persistent_term.put({__MODULE__, :path, runtime, path}, entry)
          {:ok, entry}
        end

      {:error, reason} ->
        message = "could not read the language module #{path}: #{:file.format_error(reason)}"
        Logger.error(message)
        {:error, message}
    end
  end

  @doc "Compiles `wasm` (once per node per digest) and answers its entry."
  @spec prepare(binary(), module()) :: {:ok, t()} | {:error, String.t()}
  def prepare(wasm, runtime \\ Runtime.impl()) when is_binary(wasm) do
    digest = digest(wasm)

    case :persistent_term.get(key(runtime, digest), nil) do
      nil ->
        :global.trans(
          {key(runtime, digest), self()},
          fn -> compile_once(wasm, digest, runtime) end,
          [node()]
        )

      entry ->
        {:ok, entry}
    end
  end

  # Under the digest's lock: a process that waited on another's compile
  # finds its entry instead of compiling again.
  defp compile_once(wasm, digest, runtime) do
    case :persistent_term.get(key(runtime, digest), nil) do
      nil -> compile(wasm, digest, runtime)
      entry -> {:ok, entry}
    end
  end

  defp compile(wasm, digest, runtime) do
    started = System.monotonic_time(:millisecond)

    case runtime.prepare(wasm) do
      {:ok, prepared} ->
        entry = %{digest: digest, runtime: runtime, prepared: prepared}
        :persistent_term.put(key(runtime, digest), entry)

        Logger.info(
          "Compiled language module #{String.slice(digest, 0, 12)} " <>
            "(#{byte_size(wasm)} bytes) in #{System.monotonic_time(:millisecond) - started} ms"
        )

        {:ok, entry}

      {:error, message} ->
        Logger.error("Could not prepare language module #{digest}: #{message}")
        {:error, message}
    end
  end

  @doc "The digest of `wasm`, lower-case hex SHA-256."
  @spec digest(binary()) :: String.t()
  def digest(wasm), do: :sha256 |> :crypto.hash(wasm) |> Base.encode16(case: :lower)

  defp key(runtime, digest), do: {__MODULE__, runtime, digest}
end
