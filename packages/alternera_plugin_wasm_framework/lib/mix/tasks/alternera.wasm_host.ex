defmodule Mix.Tasks.Alternera.WasmHost do
  @shortdoc "Builds or fetches the WebAssembly host program of the port runtime"

  @moduledoc """
  Puts `alternera_wasm_host`, the host program of
  `PluginWasmFramework.Runtime.Port`, at
  `priv/native/<target>/alternera_wasm_host` in the framework package.

      mix alternera.wasm_host            # build from source with cargo
      mix alternera.wasm_host --fetch    # download a release binary
      mix alternera.wasm_host --check    # say whether one is in place

  **Build** runs `cargo build --release --locked` in the package's
  `native/alternera_wasm_host/` and copies the binary, mode 0755 (a
  worktree copy drops execute bits, so the mode is set every time). It
  needs a Rust toolchain.

  **Fetch** downloads `alternera_wasm_host-<version>-<target>.tar.gz`
  from `ALTERNERA_WASM_HOST_URL` (the base of the package's releases) and
  checks it against `priv/native/checksums.term`, the SHA-256 per target
  for the package's version; a target with no entry there is refused, so
  nothing unverified is put in place. The package has no releases of its
  own yet, so the file lists none and building is the way today.

  A node on `Runtime.Wasmex` needs neither.
  """

  use Mix.Task

  alias AlterneraProxy.PluginWasmFramework.Runtime.Port.Binary

  @root Path.expand("../../..", __DIR__)

  @impl Mix.Task
  def run(args) do
    {opts, _rest} = OptionParser.parse!(args, strict: [fetch: :boolean, check: :boolean])

    cond do
      opts[:check] -> check()
      opts[:fetch] -> fetch()
      true -> build()
    end
  end

  defp target_path, do: Path.join([@root, "priv", "native", Binary.target(), Binary.name()])

  defp check do
    case Binary.available() do
      :ok -> Mix.shell().info("#{Binary.path()} is in place")
      {:error, reason} -> Mix.raise(reason)
    end
  end

  defp build do
    crate = Path.join(@root, "native/alternera_wasm_host")

    unless System.find_executable("cargo"),
      do: Mix.raise("cargo is not on the PATH: install a Rust toolchain, or use --fetch")

    Mix.shell().info("Building #{Binary.name()} in #{crate}")

    case System.cmd("cargo", ["build", "--release", "--locked"],
           cd: crate,
           into: IO.stream(),
           stderr_to_stdout: true
         ) do
      {_out, 0} -> install(Path.join([crate, "target", "release", Binary.name()]))
      {_out, status} -> Mix.raise("cargo build failed with status #{status}")
    end
  end

  defp fetch do
    version = package_version()
    target = Binary.target()
    base = System.get_env("ALTERNERA_WASM_HOST_URL") || Mix.raise("set ALTERNERA_WASM_HOST_URL")
    sums = checksums()

    expected =
      Map.get(sums, {version, target}) ||
        Mix.raise("no checksum for #{version} on #{target} in priv/native/checksums.term")

    url = "#{base}/alternera_wasm_host-#{version}-#{target}.tar.gz"
    Mix.shell().info("Fetching #{url}")
    {:ok, _apps} = Application.ensure_all_started([:inets, :ssl])

    request = {String.to_charlist(url), []}
    http = [ssl: [verify: :verify_peer, cacerts: :public_key.cacerts_get()]]

    case :httpc.request(:get, request, http, body_format: :binary) do
      {:ok, {{_v, 200, _r}, _headers, body}} ->
        actual = :crypto.hash(:sha256, body) |> Base.encode16(case: :lower)

        if actual != expected,
          do: Mix.raise("checksum mismatch for #{url}: #{actual}, expected #{expected}")

        dir = Path.join(System.tmp_dir!(), "alternera_wasm_host_fetch_#{System.unique_integer()}")
        File.mkdir_p!(dir)

        try do
          :ok = :erl_tar.extract({:binary, body}, [:compressed, {:cwd, String.to_charlist(dir)}])
          install(Path.join(dir, Binary.name()))
        after
          File.rm_rf!(dir)
        end

      other ->
        Mix.raise("could not fetch #{url}: #{inspect(other, limit: 5)}")
    end
  end

  # Data, never evaluated: one `{{version, target}, sha256}` term each.
  defp checksums do
    path = Path.join(@root, "priv/native/checksums.term")

    case :file.consult(path) do
      {:ok, terms} ->
        Map.new(terms, fn
          {{version, target}, sum}
          when is_binary(version) and is_binary(target) and is_binary(sum) ->
            # Compared with lowercase hex, however the file writes it.
            {{version, target}, String.downcase(sum)}

          other ->
            Mix.raise("#{path} holds #{inspect(other)}, not {{version, target}, sha256}")
        end)

      {:error, reason} ->
        Mix.raise("could not read #{path}: #{:file.format_error(reason)}")
    end
  end

  # The package's own version, from its loaded application spec rather
  # than from whichever project Mix runs in.
  defp package_version do
    app = :alternera_plugin_wasm_framework

    case Application.load(app) do
      :ok -> :ok
      {:error, {:already_loaded, ^app}} -> :ok
      {:error, reason} -> Mix.raise("could not load #{app}: #{inspect(reason)}")
    end

    case Application.spec(app, :vsn) do
      nil -> Mix.raise("#{app} has no version")
      vsn -> List.to_string(vsn)
    end
  end

  # Copied beside the target and renamed over it: a new file, never the
  # old one rewritten. macOS kills a binary rewritten in place (the
  # kernel keeps the old file's code signature), and a process that has
  # the old one open keeps it.
  defp install(from) do
    to = target_path()
    File.mkdir_p!(Path.dirname(to))
    staged = to <> ".new"
    File.cp!(from, staged)
    File.chmod!(staged, 0o755)
    File.rename!(staged, to)
    Mix.shell().info("Installed #{to}")
  end
end
