defmodule AlterneraProxy.PluginWasmFramework.Runtime.Port.Binary do
  @moduledoc """
  The host program of `Runtime.Port`, `alternera_wasm_host`, built from
  the package's `native/alternera_wasm_host/` crate: where it is, what
  it is started with, and whether it can run here.

  The binary is looked for, in order, at

    1. the `ALTERNERA_WASM_HOST_PATH` environment variable, a binary
       someone built or put in place;
    2. the framework's `:host_path` application env;
    3. `priv/native/<target>/alternera_wasm_host` in the package, where
       `mix alternera.wasm_host` puts it (`Mix.Tasks.Alternera.WasmHost`).

  The first two are the operator's to set and are trusted as they are:
  no checksum is checked (`--fetch` checks one for the third), only that
  the file is executable (`available/0`), and the program runs with the
  node's privileges.

  The engine settings (`args/1`) are the same for the serving processes
  and the compile process, so a module compiled by one loads in the
  others: the node's ceiling per call (`MemoryLimit.ceiling_mib/0`), how
  many instances a process may hold at once (one per nested call, the
  runner's depth limit plus one) and how much of a reset instance's
  memory stays resident (`:keep_resident_bytes`, 2 MiB).
  """

  require Logger

  alias AlterneraProxy.Plugin.Provisional.ChildEnv
  alias AlterneraProxy.PluginWasmFramework.MemoryLimit

  @name "alternera_wasm_host"
  # The runner's depth limit plus the holder's own call; the package
  # cannot read the runner, so the proxy's
  # `test/alternera_proxy/plugins/wasm_host_instances_test.exs` pins the two.
  @instances 9
  @default_keep_resident 2 * 1_048_576

  @doc "The program's file name."
  @spec name() :: String.t()
  def name, do: @name

  @doc "The binary's path; it may not exist (`available/0`)."
  @spec path() :: Path.t()
  def path do
    System.get_env("ALTERNERA_WASM_HOST_PATH") ||
      Application.get_env(:alternera_plugin_wasm_framework, :host_path) ||
      Path.join([priv_dir(), "native", target(), @name])
  end

  defp priv_dir do
    case :code.priv_dir(:alternera_plugin_wasm_framework) do
      {:error, _reason} -> Path.expand("../../../../../priv", __DIR__)
      dir -> List.to_string(dir)
    end
  end

  @doc """
  The Rust target this node runs on: `aarch64-apple-darwin`,
  `x86_64-apple-darwin`, `x86_64-unknown-linux-gnu` or
  `aarch64-unknown-linux-gnu`; another
  machine's is named as the BEAM names it.
  """
  @spec target() :: String.t()
  def target do
    arch = :erlang.system_info(:system_architecture) |> List.to_string()

    cond do
      arch =~ ~r/^(aarch64|arm64)-.*darwin/ -> "aarch64-apple-darwin"
      arch =~ ~r/^x86_64-.*darwin/ -> "x86_64-apple-darwin"
      arch =~ ~r/^x86_64-.*linux/ -> "x86_64-unknown-linux-gnu"
      arch =~ ~r/^aarch64-.*linux/ -> "aarch64-unknown-linux-gnu"
      true -> arch
    end
  end

  @doc "How many instances one process may hold at once."
  @spec instances() :: pos_integer()
  def instances, do: @instances

  @doc """
  The host's environment for `Port.open/2`. It reads its settings from its
  arguments and runs tenants' modules, so it is given nothing of the node's
  environment beyond what a process needs to start and write a temp file.
  """
  @spec env() :: [{charlist(), charlist() | false}]
  def env do
    ChildEnv.only(~w(PATH HOME TMPDIR LANG LC_ALL RUST_BACKTRACE))
  end

  @doc "The engine settings, after the mode's own arguments."
  @spec args() :: [String.t()]
  def args do
    [
      "--max-memory",
      Integer.to_string(MemoryLimit.ceiling_mib() * 1_048_576),
      "--instances",
      Integer.to_string(@instances),
      "--keep-resident",
      Integer.to_string(keep_resident())
    ]
  end

  defp keep_resident do
    case Application.get_env(:alternera_plugin_wasm_framework, :keep_resident_bytes) do
      bytes when is_integer(bytes) and bytes >= 0 -> bytes
      _unset -> @default_keep_resident
    end
  end

  @doc """
  `:ok` when the binary is there and executable, else why not, in words
  that name the path. Does not start it.
  """
  @spec available() :: :ok | {:error, String.t()}
  def available do
    path = path()

    case File.stat(path) do
      {:ok, %File.Stat{type: :regular, mode: mode}} ->
        if Bitwise.band(mode, 0o111) != 0,
          do: :ok,
          else: {:error, "#{path} is not executable (chmod +x, or run mix alternera.wasm_host)"}

      {:ok, _other} ->
        {:error, "#{path} is not a file"}

      {:error, reason} ->
        {:error,
         "the WebAssembly host program is not at #{path} (#{:file.format_error(reason)}); " <>
           "build it with mix alternera.wasm_host, or set ALTERNERA_WASM_HOST_PATH"}
    end
  end

  @doc "Whether `available/0` is `:ok`."
  @spec available?() :: boolean()
  def available?, do: available() == :ok

  @doc """
  A fingerprint of the binary and its engine settings: a compiled module
  is named by it, so a file compiled by another build or other settings
  is never loaded. Kept once per path and recomputed when the settings,
  the size, the modification time or the inode change, so a binary
  rebuilt while the node runs gets a new one: `mix alternera.wasm_host`
  installs by rename, a new inode even within the same second.
  """
  @spec fingerprint() :: {:ok, String.t()} | {:error, String.t()}
  def fingerprint do
    path = path()
    key = {__MODULE__, :fingerprint, path}

    with {:ok, %File.Stat{size: size, mtime: mtime, inode: inode}} <-
           File.stat(path, time: :posix),
         stamp = {args(), size, mtime, inode},
         {:stale, _cached} <- cached(key, stamp),
         {:ok, digest} <- hash(path, args()) do
      print = digest |> Base.encode16(case: :lower) |> binary_part(0, 16)
      # A put scans every process (persistent_term's global GC); it runs
      # once per path and again only when the binary or its settings change.
      :persistent_term.put(key, {stamp, print})
      {:ok, print}
    else
      {:fresh, print} ->
        {:ok, print}

      {:error, reason} ->
        message =
          "could not read the WebAssembly host program #{path}: #{:file.format_error(reason)}"

        Logger.error(message)
        {:error, message}
    end
  end

  defp cached(key, stamp) do
    case :persistent_term.get(key, nil) do
      {^stamp, print} -> {:fresh, print}
      other -> {:stale, other}
    end
  end

  # The binary in 1 MiB pieces, then the settings: never all of it in memory.
  defp hash(path, args) do
    with {:ok, io} <- File.open(path, [:read, :binary]) do
      try do
        read_into(io, :crypto.hash_init(:sha256), args)
      after
        File.close(io)
      end
    end
  end

  defp read_into(io, state, args) do
    case IO.binread(io, 1_048_576) do
      :eof -> {:ok, state |> :crypto.hash_update(args) |> :crypto.hash_final()}
      {:error, reason} -> {:error, reason}
      bytes -> read_into(io, :crypto.hash_update(state, bytes), args)
    end
  end
end
