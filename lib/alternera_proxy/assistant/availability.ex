defmodule AlterneraProxy.Assistant.Availability do
  @moduledoc """
  Whether the assistant can be offered on this installation (spec 057, R10,
  D5). Three independent questions, answered separately because the UI
  words each differently:

    * `found?/0` (with `executable/0`, `version/0`, `reason/0`) — is a coding
      agent installed on the proxy's machine? A fact about the machine and
      licence-free. Detected at boot by `init/0` and kept in
      `:persistent_term`; `redetect/0` detects again without a restart (the
      Admin Assistant page's **Detect again**, and a saved path). The executable is
      `config :alternera_proxy, :assistant_executable` when set (operators may
      pin a path; the test suite points it at
      `test/support/fake_agent/fake_agent.sh`), else the path a super admin
      stored on the Admin Assistant page (`stored_executable/0`, applied once the
      database is up by `apply_stored_path/0`), else `claude` on the `PATH`.
      It counts as found only when it is an executable file that prints a
      version for `--version` within a few seconds.
    * `in_container?/0` — does the proxy run in a container (Docker, or
      Podman)? Detected beside the agent, from the marker file the runtime
      leaves at the root (`/.dockerenv`, `/run/.containerenv`). The coding
      agent then runs inside the container, not on the computer that hosts
      it, so `Assistant.Backends` keeps that backend off by default there
      and the Admin Assistant page says why.
    * `licensed?/0` — the `:assistant` licensing gate, read live on every
      call. It is one of `AlterneraProxy.Licensing`'s free features, so it is
      on without a licence; only a `config :alternera_proxy, :features`
      override turns it off, which hides the sidebar on the next render and
      refuses the next turn.
    * `enabled?/0` — all of: licensed, the installation switch on
      (`AlterneraProxy.SystemSettings.assistant_enabled?/0`), and at least one
      backend usable (`Assistant.Backends.usable/0`: the CLI found, or an API
      backend switched on with its key): the installation's own answer, as
      the Admin Assistant page shows it. The sidebar, `Assistant.Conversation.start`
      and each turn ask `Assistant.Access` instead, which adds the tenant's
      rule and the tenant's own backends.

  Like `AlterneraProxy.InstanceIdentity`, a missing term is computed on first
  use, so tests need no boot step.

  ## Test overrides

  `detect/1` is pure given its options, so detection itself is tested by
  calling it. For everything that merely READS availability,
  `put_test_override(:detection, map)` replaces what `found?/0` and friends
  report in the calling process and the processes that list it in
  `$callers`, the same mechanism as `AlterneraProxy.Licensing`'s; compiled
  only when `config :alternera_proxy, :licensing_test_overrides` is set.
  """

  require Logger

  alias AlterneraProxy.Assistant.Backends
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.SystemSettings

  @key {__MODULE__, :detection}
  @executable_name "claude"
  @version_timeout_ms 5_000
  # Left at the filesystem root by Docker and by Podman respectively.
  @container_markers ["/.dockerenv", "/run/.containerenv"]
  @test_overrides Application.compile_env(:alternera_proxy, :licensing_test_overrides, false)

  @type reason :: :not_on_path | :not_executable | :version_failed
  @type detection :: %{
          found?: boolean(),
          executable: Path.t() | nil,
          version: String.t() | nil,
          reason: reason() | nil,
          container?: boolean(),
          checked_at: DateTime.t()
        }

  @doc """
  Detects the coding agent and caches the result. Call once at application
  boot, beside `AlterneraProxy.InstanceIdentity.init/0`.
  """
  @spec init() :: :ok
  def init do
    :persistent_term.put(@key, detect())
    :ok
  end

  @doc """
  The program path a super admin set on Admin → Assistant
  (`backends["claude_code"]["executable"]`), or nil. Unused while
  `config :alternera_proxy, :assistant_executable` is set, which wins.
  """
  @spec stored_executable() :: String.t() | nil
  def stored_executable do
    case get_in(SystemSettings.assistant().backends, ["claude_code", "executable"]) do
      path when is_binary(path) and path != "" -> String.trim(path)
      _ -> nil
    end
  end

  @doc "The program path the configuration sets, which the UI cannot change, or nil."
  @spec configured_executable() :: String.t() | nil
  def configured_executable, do: Application.get_env(:alternera_proxy, :assistant_executable)

  @doc """
  Detects the coding agent again, without a restart, with the path in force:
  the configuration's, else the stored one, else a search of the `PATH`; the
  result replaces the cached one and is returned. The Admin Assistant page's **Detect
  again** and a saved path call it.
  """
  @spec redetect() :: detection()
  def redetect do
    detection = detect(executable: configured_executable() || stored_executable())
    :persistent_term.put(@key, detection)
    detection
  end

  @doc """
  At boot, once the database is up: a stored path replaces what `init/0`
  found, which could only use the configuration and the `PATH`. A child of
  the application supervisor right after the Repo; does nothing without a
  stored path or when the configuration sets one.
  """
  @spec apply_stored_path() :: :ok
  def apply_stored_path do
    if configured_executable() == nil and stored_executable() != nil, do: redetect()
    :ok
  end

  @doc """
  Looks for the coding agent and describes what it found. Options:

    * `:executable` — the path to use instead of
      `config :alternera_proxy, :assistant_executable` (`nil` means "search
      the `PATH`")
    * `:path` — the `PATH` string to search, instead of the process's
    * `:container_markers` — the files whose presence means the proxy runs
      in a container, instead of `/.dockerenv` and `/run/.containerenv`
  """
  @spec detect(keyword()) :: detection()
  def detect(opts \\ []) do
    configured = Keyword.get_lazy(opts, :executable, &configured_executable/0)
    container? = container_marker?(Keyword.get(opts, :container_markers, @container_markers))
    now = DateTime.utc_now()

    result =
      with {:ok, executable} <- locate(configured, opts[:path]),
           :ok <- check_executable(executable),
           {:ok, version} <- read_version(executable) do
        {:ok, executable, version}
      end

    case result do
      {:ok, executable, version} ->
        Logger.info("[Assistant] coding agent found: #{executable} (#{version})")

        %{
          found?: true,
          executable: executable,
          version: version,
          reason: nil,
          container?: container?,
          checked_at: now
        }

      {:error, reason} ->
        Logger.warning(
          "[Assistant] no usable coding agent (#{reason}); configured: #{inspect(configured)}" <>
            if(container?, do: "; the proxy runs in a container", else: "")
        )

        %{
          found?: false,
          executable: nil,
          version: nil,
          reason: reason,
          container?: container?,
          checked_at: now
        }
    end
  end

  @doc "Whether a usable coding agent was found on this machine at boot."
  @spec found?() :: boolean()
  def found?, do: detection().found?

  @doc "The absolute path of the coding agent found at boot, or nil."
  @spec executable() :: Path.t() | nil
  def executable, do: detection().executable

  @doc "The first line of the agent's `--version` output, or nil when none was found."
  @spec version() :: String.t() | nil
  def version, do: detection().version

  @doc "Why no agent was found: `:not_on_path`, `:not_executable` or `:version_failed`; nil when found."
  @spec reason() :: reason() | nil
  def reason, do: detection().reason

  @doc """
  Whether the proxy runs in a container, so a coding agent it starts runs
  there rather than on the host.
  """
  @spec in_container?() :: boolean()
  def in_container?, do: Map.get_lazy(detection(), :container?, &container_marker?/0) == true

  # A detection cached by code older than the `container?` field (a hot
  # reload) has no answer; the markers give it.
  defp container_marker?(markers \\ @container_markers), do: Enum.any?(markers, &File.exists?/1)

  @doc """
  Whether the installation is licensed for the assistant (the `:assistant`
  gate), read live.
  """
  @spec licensed?() :: boolean()
  def licensed?, do: Licensing.feature_enabled?(:assistant)

  @doc """
  Whether the installation can run the assistant at all: licensed, the
  installation switch on, and a backend usable on the installation. Whether
  it is offered to a user in a tenant is `Assistant.Access.offered?/2`.
  """
  @spec enabled?() :: boolean()
  def enabled? do
    licensed?() and SystemSettings.assistant_enabled?() and Backends.usable() != []
  end

  defp locate(nil, path) do
    found =
      case path do
        nil ->
          :os.find_executable(String.to_charlist(@executable_name))

        path ->
          :os.find_executable(String.to_charlist(@executable_name), String.to_charlist(path))
      end

    case found do
      false -> {:error, :not_on_path}
      charlist -> {:ok, List.to_string(charlist)}
    end
  end

  defp locate(configured, _path) when is_binary(configured), do: {:ok, configured}

  defp check_executable(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular, mode: mode}} when Bitwise.band(mode, 0o111) != 0 -> :ok
      _ -> {:error, :not_executable}
    end
  end

  # Runs `<executable> --version` and takes the first line. The port is
  # killed through its OS pid on a timeout, so a hung binary cannot linger.
  defp read_version(executable) do
    port =
      Port.open({:spawn_executable, executable}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: ["--version"]
      ])

    collect_version(port, "")
  rescue
    error in ErlangError ->
      Logger.warning("[Assistant] could not run #{executable} --version: #{inspect(error)}")
      {:error, :version_failed}
  end

  defp collect_version(port, acc) do
    receive do
      {^port, {:data, data}} ->
        collect_version(port, acc <> data)

      {^port, {:exit_status, 0}} ->
        first_line(acc)

      {^port, {:exit_status, status}} ->
        Logger.warning("[Assistant] --version exited with status #{status}: #{inspect(acc)}")
        {:error, :version_failed}
    after
      @version_timeout_ms ->
        Logger.warning("[Assistant] --version did not finish in #{@version_timeout_ms} ms")
        kill(port)
        {:error, :version_failed}
    end
  end

  defp first_line(output) do
    case output |> String.split("\n", parts: 2) |> hd() |> String.trim() do
      "" -> {:error, :version_failed}
      line -> {:ok, line}
    end
  end

  # The shell's builtin `kill`: a slim image has no `kill` program.
  defp kill(port) do
    with info when is_list(info) <- Port.info(port),
         pid when is_integer(pid) <- info[:os_pid] do
      System.cmd("/bin/sh", ["-c", "kill -9 #{pid}"], stderr_to_stdout: true)
    end

    Port.close(port)
  catch
    :error, :badarg -> :ok
  end

  if @test_overrides do
    @pdict_key :alternera_proxy_assistant_detection_override

    @doc """
    Test-only. Replaces what `found?/0`, `executable/0`, `version/0` and
    `reason/0` report, for the calling process and every process that lists
    it in `$callers`. `detection` is merged over a "not found" detection
    outside a container, so `%{found?: true, executable: "/x"}` is enough
    for a found agent and `%{container?: true}` for a container.
    """
    @spec put_test_override(:detection, map()) :: :ok
    def put_test_override(:detection, detection) when is_map(detection) do
      Process.put(@pdict_key, detection)
      :ok
    end

    @doc "Test-only. Drops an override placed by `put_test_override/2`."
    @spec delete_test_override(:detection) :: :ok
    def delete_test_override(:detection) do
      Process.delete(@pdict_key)
      :ok
    end

    defp detection do
      case test_override(Process.get(@pdict_key, :__no_override__)) do
        {:ok, override} -> Map.merge(not_found(), override)
        nil -> cached_detection()
      end
    end

    defp not_found do
      %{
        found?: false,
        executable: nil,
        version: nil,
        reason: :not_on_path,
        container?: false,
        checked_at: DateTime.utc_now()
      }
    end

    defp test_override(:__no_override__), do: caller_override(Process.get(:"$callers", []))
    defp test_override(value), do: {:ok, value}

    defp caller_override([]), do: nil

    defp caller_override([pid | rest]) do
      with {:dictionary, dict} <- Process.info(pid, :dictionary),
           {@pdict_key, value} <- List.keyfind(dict, @pdict_key, 0) do
        {:ok, value}
      else
        _ -> caller_override(rest)
      end
    end
  else
    @spec put_test_override(:detection, map()) :: no_return()
    def put_test_override(_kind, _value) do
      raise "Assistant test overrides are only available when :licensing_test_overrides is set"
    end

    @spec delete_test_override(:detection) :: no_return()
    def delete_test_override(_kind) do
      raise "Assistant test overrides are only available when :licensing_test_overrides is set"
    end

    defp detection, do: cached_detection()
  end

  # Computes on first use when `init/0` did not run (tests). The computation
  # is deterministic for a boot, so a race between first callers only repeats
  # the same work.
  defp cached_detection do
    case :persistent_term.get(@key, nil) do
      nil ->
        computed = detect()
        :persistent_term.put(@key, computed)
        computed

      cached ->
        cached
    end
  end
end
