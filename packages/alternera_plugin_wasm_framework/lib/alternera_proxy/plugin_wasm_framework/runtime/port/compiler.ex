defmodule AlterneraProxy.PluginWasmFramework.Runtime.Port.Compiler do
  @moduledoc """
  Compiles a module for `Runtime.Port` in a host process of its own
  (`alternera_wasm_host compile IN OUT`), never in a serving one: a
  compile then has a time limit (the process is killed past
  `compile_timeout_ms/0`), a fault of the compiler on a hostile module
  costs that process, and no serving process stalls behind a compile.

  The process compiles the module, checks the interface's exports, runs
  `alternera_abi` in a throwaway instance from the same pooling allocator
  the serving processes use (so a module that does not fit their slots is
  refused here) and writes the compiled form to the cache.

  ## The cache

  A directory of compiled modules, `<digest>-<fingerprint>-<n>.cwasm`
  (`Binary.fingerprint/0`: the binary and its engine settings; `n` makes
  each compile's file its own, so discarding one never removes a file
  another prepare of the same bytes uses). A serving
  process loads a compiled file as native code without checking it, so
  the directory is made fresh when the node first needs it, by a `mkdir`
  that fails on any existing name (a symlink planted at a guessed name
  included), then checked without following links to be a directory of
  mode 0700. Nothing an earlier boot left is read: a boot compiles its
  modules again. This user's directories of earlier boots whose node is
  gone (its OS process no longer runs, or its pid is this node's own) are
  removed then; a link is never followed. It goes under `:cache_dir` in the framework's env, by
  default the system's temporary directory; a host whose temporary
  directory is mounted `noexec` needs another, since the processes map
  the files as code.
  """

  require Logger

  alias AlterneraProxy.PluginWasmFramework.Runtime.Port.Binary

  @default_timeout_ms 120_000
  @dir_key {__MODULE__, :dir}
  @prefix "alternera_wasm_cache-"

  @typedoc "A compiled module: where its file is and what calls need of it."
  @type compiled :: %{path: Path.t(), initialize?: boolean()}

  @doc "How long a compile may take before its process is killed."
  @spec compile_timeout_ms() :: pos_integer()
  def compile_timeout_ms do
    case Application.get_env(:alternera_plugin_wasm_framework, :compile_timeout_ms) do
      ms when is_integer(ms) and ms > 0 -> ms
      _unset -> @default_timeout_ms
    end
  end

  @doc """
  Compiles `wasm` (`digest` is its lower-case hex SHA-256) into the cache.
  The errors are `Runtime.Wasmex.prepare/1`'s texts, so what the upload
  shows does not depend on the runtime; the host's own words are logged.
  """
  @spec compile(binary(), String.t()) :: {:ok, compiled()} | {:error, String.t()}
  def compile(wasm, digest) do
    with :ok <- Binary.available(),
         {:ok, print} <- Binary.fingerprint(),
         {:ok, dir} <- dir() do
      # A file of its own per compile: whoever prepared it may discard it
      # (`Runtime.Port.discard/1`) without touching another's, a shipped
      # module's included when an upload has the same bytes.
      unique = System.unique_integer([:positive])
      out = Path.join(dir, "#{digest}-#{print}-#{unique}.cwasm")
      input = Path.join(dir, "#{digest}-#{unique}.wasm")

      try do
        File.write!(input, wasm)

        case run(input, out, digest) do
          {:ok, compiled} ->
            {:ok, compiled}

          {:error, _reason} = error ->
            _ = File.rm(out)
            error
        end
      after
        _ = File.rm(input)
      end
    end
  end

  defp run(input, out, digest) do
    port =
      Port.open({:spawn_executable, Binary.path()}, [
        :binary,
        :exit_status,
        :use_stdio,
        {:line, 65_536},
        env: Binary.env(),
        args: ["compile", input, out | Binary.args()]
      ])

    {:os_pid, os_pid} = Port.info(port, :os_pid)
    deadline = System.monotonic_time(:millisecond) + compile_timeout_ms()

    case collect(port, deadline, []) do
      {:ok, line, 0} ->
        answer(line, out, digest)

      {:ok, line, status} ->
        Logger.error(
          "The WebAssembly host's compile of #{short(digest)} exited with #{status}: #{line}"
        )

        {:error, "the module does not compile"}

      :timeout ->
        kill(os_pid)
        Port.close(port)

        Logger.error(
          "The WebAssembly host's compile of #{short(digest)} ran past " <>
            "#{compile_timeout_ms()} ms and was killed"
        )

        {:error, "the module does not compile"}
    end
  end

  defp collect(port, deadline, lines) do
    receive do
      {^port, {:data, {_eol, line}}} -> collect(port, deadline, [line | lines])
      {^port, {:exit_status, status}} -> {:ok, lines |> Enum.reverse() |> Enum.join(" "), status}
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> :timeout
    end
  end

  defp answer("ok " <> rest, out, digest) do
    case String.split(rest) do
      [init, "0"] ->
        {:ok, %{path: out, initialize?: init == "1"}}

      [_init, abi] ->
        _ = File.rm(out)
        Logger.info("WebAssembly module #{short(digest)} speaks interface version #{abi}")
        {:error, "the module is built for interface version #{abi}; this proxy speaks 0"}
    end
  end

  defp answer("missing " <> names, _out, _digest),
    do: {:error, "the module does not export #{names |> String.split(",") |> Enum.join(", ")}"}

  defp answer("error compile " <> reason, _out, digest) do
    Logger.warning("A WebAssembly module (#{short(digest)}) did not compile: #{reason}")
    {:error, "the module does not compile"}
  end

  defp answer("error abi " <> rest, _out, digest) do
    {kind, reason} =
      case String.split(rest, " ", parts: 2) do
        ["2", reason] -> {:timeout, reason}
        ["3", reason] -> {:memory_limit, reason}
        [_trap, reason] -> {:trap, reason}
        [other] -> {:trap, other}
      end

    Logger.warning(
      "A WebAssembly module's (#{short(digest)}) interface version could not be read: " <>
        "#{kind} #{reason}"
    )

    {:error, "the module's interface version could not be read: #{inspect(kind)}"}
  end

  defp answer("error " <> reason, _out, digest) do
    Logger.warning("A WebAssembly module (#{short(digest)}) could not be prepared: #{reason}")
    {:error, "the module's interface version could not be read: it could not be instantiated"}
  end

  defp answer(other, _out, digest) do
    Logger.error("The WebAssembly host answered a compile of #{short(digest)} with #{other}")
    {:error, "the module does not compile"}
  end

  @doc "The node's cache directory, made on first use."
  @spec dir() :: {:ok, Path.t()} | {:error, String.t()}
  def dir do
    case :persistent_term.get(@dir_key, nil) do
      nil -> :global.trans({@dir_key, self()}, &make_dir/0, [node()])
      dir -> {:ok, dir}
    end
  end

  defp cache_root do
    case Application.get_env(:alternera_plugin_wasm_framework, :cache_dir) do
      dir when is_binary(dir) and dir != "" -> dir
      _unset -> System.tmp_dir!()
    end
  end

  defp make_dir do
    case :persistent_term.get(@dir_key, nil) do
      nil ->
        with {:ok, dir} <- make_dir_in(cache_root()) do
          :persistent_term.put(@dir_key, dir)
          {:ok, dir}
        end

      dir ->
        {:ok, dir}
    end
  end

  @doc false
  # A fresh cache directory under `root`, with the stale ones removed.
  @spec make_dir_in(Path.t()) :: {:ok, Path.t()} | {:error, String.t()}
  def make_dir_in(root) do
    with :ok <- File.mkdir_p(root),
         {:ok, dir, uid} <- fresh_dir(root, 3) do
      remove_stale(root, dir, uid)
      {:ok, dir}
    else
      {:error, reason} ->
        message = "could not make the WebAssembly cache under #{root}: #{format_reason(reason)}"
        Logger.error(message)
        {:error, message}
    end
  end

  # A directory this call made, never one that was there: `mkdir` fails on
  # any existing name, a symlink planted at it included (the root may be a
  # shared temporary directory where the name can be guessed). Checked
  # afterwards without following links: a directory, mode 0700. A taken
  # name is tried again under a new one.
  defp fresh_dir(_root, 0), do: {:error, :eexist}

  defp fresh_dir(root, tries) do
    dir = Path.join(root, "#{@prefix}#{System.pid()}-#{System.unique_integer([:positive])}")

    case File.mkdir(dir) do
      :ok ->
        with :ok <- File.chmod(dir, 0o700),
             {:ok, %File.Stat{type: :directory, mode: mode, uid: uid}} <- File.lstat(dir),
             0o700 <- Bitwise.band(mode, 0o777) do
          {:ok, dir, uid}
        else
          {:ok, %File.Stat{type: type}} -> {:error, {:not_a_directory, dir, type}}
          {:error, reason} -> {:error, reason}
          mode when is_integer(mode) -> {:error, {:mode, dir, mode}}
        end

      {:error, :eexist} ->
        Logger.warning("The WebAssembly cache name #{dir} was taken; trying another")
        fresh_dir(root, tries - 1)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp format_reason({:not_a_directory, dir, type}), do: "#{dir} is a #{type}, not a directory"

  defp format_reason({:mode, dir, mode}),
    do: "#{dir} has mode #{Integer.to_string(mode, 8)}, not 700"

  defp format_reason(reason), do: :file.format_error(reason)

  # Directories left by nodes that are gone, among this user's own
  # directories (by lstat, so a link is never followed): one whose OS
  # process no longer runs, or one under this node's own pid that is not
  # this node's directory. That pid is this node's, so whoever made the
  # other is gone: a container whose node gets the same pid each boot
  # would otherwise keep every earlier boot's directory, its pid alive.
  # Best effort; a failure is logged and leaves them.
  defp remove_stale(root, own, uid) do
    me = System.pid()

    case File.ls(root) do
      {:ok, names} ->
        for @prefix <> rest = name <- names,
            path = Path.join(root, name),
            path != own,
            mine?(path, uid),
            [pid | _] = String.split(rest, "-"),
            pid == me or not alive?(pid) do
          case File.rm_rf(path) do
            {:ok, _removed} ->
              :ok

            {:error, reason, failed} ->
              Logger.warning("Could not remove #{failed}: #{:file.format_error(reason)}")
          end
        end

        :ok

      {:error, reason} ->
        Logger.warning("Could not list #{root}: #{:file.format_error(reason)}")
    end
  end

  defp mine?(path, uid) do
    match?({:ok, %File.Stat{type: :directory, uid: ^uid}}, File.lstat(path))
  end

  defp alive?(pid) do
    case Integer.parse(pid) do
      {n, ""} when n > 0 -> alive_pid?(n)
      _other -> true
    end
  end

  # Signals go through the shell's own `kill`, not a `kill` program: a
  # slim container (CI's) may have no procps.
  # Only a real process's pid: `kill` of 0 would signal the whole group.
  @doc false
  @spec alive_pid?(pos_integer()) :: boolean()
  def alive_pid?(os_pid) when is_integer(os_pid) and os_pid > 0,
    do: match?({_out, 0}, signal("-0", os_pid))

  @doc false
  @spec kill(pos_integer()) :: :ok
  def kill(os_pid) when is_integer(os_pid) and os_pid > 0 do
    _ = signal("-KILL", os_pid)
    :ok
  end

  defp signal(flag, os_pid),
    do: System.cmd("sh", ["-c", ~s(kill #{flag} "$0" 2>/dev/null), Integer.to_string(os_pid)])

  defp short(digest), do: String.slice(digest, 0, 12)
end
