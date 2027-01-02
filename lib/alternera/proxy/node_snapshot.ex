defmodule Alternera.Proxy.NodeSnapshot do
  @moduledoc """
  What this node needs to start without the database, in an encrypted file on
  its own disk, kept while the installation's Database offline mode is on.

  It holds the rows behind what the node read into its caches
  (`Alternera.KeptReads`) and the copy of the sign-ins
  (`Alternera.Proxy.SignInCopy`): settings, the licence, pipelines, tests,
  sites, certificates, clients and users. Secrets among them are encrypted as
  they are in the database, and the whole file is encrypted once more with the
  installation's key (`SealedTerm`). Recorded traffic is not in it.

  ## At start

  `take_up/1` runs before the first child that reads the database. With a file
  there, the database has five seconds to answer. If it does, the file is left
  aside. If it does not, or an administrator has declared the database offline,
  the node starts from the file: `KeptReads` and `SignInCopy` are filled from
  it and `DatabaseHealth` begins as `:offline`, so that every read is answered
  from them at once. Without a file the node waits for the database, as it does
  with the mode off.

  A file written by another version of Alternera is not used: its rows may not
  be what this version's code expects.

  ## When the database is back

  The function given as `:on_back` runs when `DatabaseHealth` says that it is
  online: it starts what was left out at start, and has the caches read again
  what they took from the file. It runs again every ten seconds with the database
  there until it has answered `:ok`.

  ## The file

  Written two seconds after something in it changed, when the first complete
  set has been read (`warmed/1`), and when the node stops. What did not change
  is not written again: every five minutes the file's time is moved up, so that
  it says when the file was last as the database is. In an outage it is written
  only when access is taken away, and its time stays. It is removed when the
  mode is turned off.
  """

  use GenServer

  require Logger

  alias Alternera.DatabaseOfflineMode
  alias Alternera.InstanceIdentity
  alias Alternera.KeptReads
  alias Alternera.Proxy.DatabaseHealth
  alias Alternera.Proxy.SealedTerm
  alias Alternera.Proxy.SignInCopy
  alias Alternera.Proxy.SiteCache
  alias Alternera.Repo

  @format 1
  @what "what this node starts from without its database"
  @source {__MODULE__, :source}
  @warmed {__MODULE__, :warmed}
  @look_ms 2_000
  @touch_ms 300_000
  @answer_ms 5_000
  @again_ms 10_000

  # Without one of these a node started from the file would serve nobody, or
  # serve them otherwise than the installation says.
  @needed [
    {:installation_settings},
    {:plugin_switches},
    {:trust_store},
    {:tenant_settings},
    {:usage_plans},
    {:client_certificates},
    {:client_identities}
  ]

  @typedoc "What this node started from: the database, or its file as it was at a time."
  @type source :: :database | {:snapshot, DateTime.t()}

  # -- at start ----------------------------------------------------------------

  @doc "A child that runs `take_up/1` in its supervisor's start, and is no process."
  @spec take_up_spec() :: Supervisor.child_spec()
  def take_up_spec,
    do: %{
      id: {__MODULE__, :take_up},
      start: {__MODULE__, :start_take_up, []},
      restart: :temporary
    }

  @doc false
  def start_take_up do
    take_up()
    :ignore
  end

  @doc "Decides what this node starts from. Options, for tests: `:path`, and `:answers?` in place of asking the database."
  @spec take_up(keyword()) :: source()
  def take_up(opts \\ []) do
    path = opts[:path] || path()
    answers? = opts[:answers?] || (&database_answers?/0)

    source =
      with true <- File.exists?(path),
           false <- not declared_offline?() and answers?.(),
           {:ok, at} <- restore(path) do
        begin(at)
      else
        _database -> :database
      end

    :persistent_term.put(@source, source)
    source
  end

  @doc "What this node started from."
  @spec source() :: source()
  def source, do: :persistent_term.get(@source, :database)

  @doc "Whether this node started without the database."
  @spec started_without_database?() :: boolean()
  def started_without_database?, do: source() != :database

  defp declared_offline? do
    path = SealedTerm.path(InstanceIdentity.id(), "declared")
    match?(%{offline?: true}, SealedTerm.read(path, "that the database is declared offline"))
  end

  # A query's timeout does not count its wait for a connection.
  defp database_answers? do
    task = Task.async(fn -> Repo.query("SELECT 1", [], timeout: @answer_ms) end)
    match?({:ok, {:ok, _result}}, Task.yield(task, @answer_ms) || Task.shutdown(task))
  end

  defp restore(path) do
    with {:ok, %{mtime: mtime}} <- File.stat(path, time: :posix),
         {:ok, held} <- read(path) do
      KeptReads.restore(held.reads)
      SignInCopy.init_cache()
      SignInCopy.put(:all, held.sign_ins)
      {:ok, DateTime.from_unix!(mtime)}
    end
  end

  defp read(path) do
    case SealedTerm.read(path, @what) do
      nil -> :error
      sealed when is_binary(sealed) -> sealed |> decode() |> checked(path)
    end
  end

  # Not `:safe`: the modules that own its atoms may not be loaded yet, and only
  # a holder of the installation's key can have written it.
  defp decode(binary), do: Plug.Crypto.non_executable_binary_to_term(binary)

  defp checked(%{format: @format, version: version} = held, path) do
    if version == version() do
      {:ok, held}
    else
      Logger.error(
        "[NodeSnapshot] #{path} was written by version #{version} and this is #{version()}: " <>
          "not used. This node waits for the database"
      )

      :error
    end
  end

  defp checked(_other, path) do
    Logger.error("[NodeSnapshot] #{path} has a format this version does not know: not used")
    :error
  end

  defp begin(at) do
    DatabaseHealth.begin_offline("it did not answer when this node started")

    Logger.warning(
      "[NodeSnapshot] the database is away: starting from this node's file, " <>
        "as the database was at #{DateTime.to_iso8601(at)}"
    )

    {:snapshot, at}
  end

  defp version, do: :alternera |> Application.spec(:vsn) |> to_string()
  defp path, do: SealedTerm.path(InstanceIdentity.id(), "start")

  # -- the file ----------------------------------------------------------------

  @doc """
  Every tenant's rows have been read (`SignInCopy.Loader.warm_tenants/0`), of
  these `tenants`. From the first time on the file is written.
  """
  @spec warmed([String.t()]) :: :ok
  def warmed(tenants) do
    KeptReads.forget_other_tenants(MapSet.new(tenants))
    if not warmed?(), do: :persistent_term.put(@warmed, true)
    :ok
  end

  @doc "Whether `warmed/1` has been told since the offline mode was turned on, or since the start."
  @spec warmed?() :: boolean()
  def warmed?, do: :persistent_term.get(@warmed, false)

  @typedoc """
  For the Offline mode page: what the node started from, when the file was last
  as the database is (nil without a file), its size, and what is still to be
  read before the first one can be written.
  """
  @type status :: %{
          source: source(),
          saved_at: DateTime.t() | nil,
          bytes: non_neg_integer(),
          missing: [atom()]
        }

  @spec status() :: status()
  def status do
    {saved_at, bytes} =
      case File.stat(path(), time: :posix) do
        {:ok, %{mtime: mtime, size: size}} -> {DateTime.from_unix!(mtime), size}
        {:error, _reason} -> {nil, 0}
      end

    %{source: source(), saved_at: saved_at, bytes: bytes, missing: missing()}
  end

  defp missing do
    # Only an installation with reverse sites has the process that reads them.
    sites = if Process.whereis(SiteCache), do: [{:sites}], else: []
    for scope <- @needed ++ sites, not KeptReads.kept?(scope), do: elem(scope, 0)
  end

  @doc "Options: `:on_back` (see the moduledoc), and for tests `:path` and `:name`."
  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "Writes the file now if something in it changed. For tests, and before a planned stop."
  @spec save(GenServer.server()) :: :ok
  def save(server \\ __MODULE__), do: GenServer.call(server, :save, 30_000)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    :ok = DatabaseOfflineMode.subscribe_local()
    :ok = DatabaseHealth.subscribe_local()

    state = %{
      path: opts[:path] || path(),
      on_back: opts[:on_back] || fn -> :ok end,
      again_ms: opts[:again_ms] || @again_ms,
      waits?: started_without_database?(),
      # The task that runs `on_back`, and when it may run again.
      starting: nil,
      start_at: now_ms(),
      # After a write that failed: when the next may be tried.
      write_at: now_ms(),
      # What the file held when this node took it up.
      written: if(started_without_database?(), do: versions()),
      touched: now_ms()
    }

    # Nothing is to be found out of a setting that could not be read.
    if DatabaseOfflineMode.known?() and not DatabaseOfflineMode.enabled?(), do: remove(state)
    Process.send_after(self(), :look, @look_ms)
    {:ok, back(state)}
  end

  @impl true
  def handle_call(:save, _from, state), do: {:reply, :ok, look(state)}

  @impl true
  def handle_info(:look, state) do
    Process.send_after(self(), :look, @look_ms)
    {:noreply, state |> look() |> back()}
  end

  def handle_info({:database_health, _status}, state), do: {:noreply, back(state)}

  def handle_info({:database_offline_mode, _settings}, state) do
    if DatabaseOfflineMode.enabled?() do
      {:noreply, state}
    else
      :persistent_term.put(@warmed, false)
      remove(state)
      {:noreply, %{state | written: nil}}
    end
  end

  def handle_info({ref, result}, %{starting: ref} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, started(state, result)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{starting: ref} = state),
    do: {:noreply, started(state, reason)}

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  def handle_info(message, state) do
    Logger.warning("[NodeSnapshot] unexpected message ignored: #{inspect(message, limit: 5)}")
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, state) do
    look(%{state | write_at: now_ms()})
    :ok
  end

  # In a process of its own: it reads much.
  defp back(%{waits?: true, starting: nil} = state) do
    if DatabaseHealth.up?() and DatabaseHealth.readable?() and now_ms() >= state.start_at do
      Logger.info("[NodeSnapshot] the database is back: starting what waited for it")
      task = Task.Supervisor.async_nolink(Alternera.TaskSupervisor, state.on_back)
      %{state | starting: task.ref}
    else
      state
    end
  end

  defp back(state), do: state

  defp started(state, :ok), do: %{state | starting: nil, waits?: false}

  defp started(state, reason) do
    Logger.error(
      "[NodeSnapshot] what waited for the database did not start, tried again in " <>
        "#{div(state.again_ms, 1000)} s: #{inspect(reason, limit: 5)}"
    )

    %{state | starting: nil, start_at: now_ms() + state.again_ms}
  end

  defp look(state) do
    cond do
      not complete?() -> state
      state.written != versions() -> if now_ms() >= state.write_at, do: write(state), else: state
      current?() and now_ms() - state.touched >= @touch_ms -> touch(state)
      true -> state
    end
  end

  defp complete? do
    DatabaseOfflineMode.enabled?() and SignInCopy.loaded?() and
      (warmed?() or started_without_database?()) and missing() == []
  end

  defp current?, do: DatabaseHealth.readable?() and not DatabaseHealth.offline?()

  defp versions, do: {KeptReads.version(), SignInCopy.version()}

  defp write(state) do
    versions = versions()
    was = File.stat(state.path, time: :posix)

    held = %{
      format: @format,
      version: version(),
      reads: KeptReads.dump(),
      sign_ins: SignInCopy.dump()
    }

    case SealedTerm.save(state.path, :erlang.term_to_binary(held, compressed: 1), @what) do
      :ok ->
        # Written in an outage it is no newer than it was.
        with false <- current?(), {:ok, %{mtime: mtime}} <- was, do: touch_to(state.path, mtime)
        %{state | written: versions, touched: now_ms()}

      # Logged. What is there is older than what this node holds, and is not
      # said to be current until a write has succeeded.
      {:error, _reason} ->
        %{state | written: :failed, write_at: now_ms() + @again_ms}
    end
  end

  defp touch(state) do
    case touch_to(state.path, System.os_time(:second)) do
      :ok -> %{state | touched: now_ms()}
      # It is gone, or its disk is: written anew.
      {:error, _reason} -> write(state)
    end
  end

  defp touch_to(path, time) do
    with {:ok, _stat} <- File.stat(path), {:error, reason} <- File.touch(path, time) do
      Logger.error("[NodeSnapshot] could not set the time of #{path}: #{inspect(reason)}")
      {:error, reason}
    else
      :ok -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp remove(state), do: SealedTerm.save(state.path, nil, @what)
  defp now_ms, do: System.monotonic_time(:millisecond)
end
