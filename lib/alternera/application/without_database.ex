defmodule Alternera.Application.WithoutDatabase do
  @moduledoc """
  A start without the database (`Alternera.Proxy.NodeSnapshot`): what is left
  out of it, and what happens when the database is back. And a stop without it.
  """

  require Logger

  alias Alternera.Application.AfterStart
  alias Alternera.ObanRepo
  alias Alternera.Proxy.DatabaseHealth
  alias Alternera.Proxy.NodeSnapshot
  alias Alternera.Proxy.SignInCopy.Loader
  alias Alternera.Proxy.SiteCache
  alias Alternera.SettingsCache
  alias Alternera.Workers.HourlyPartitionBoot

  @supervisor Alternera.Supervisor
  @back {__MODULE__, :back}

  @doc "Oban, which refuses to start without its tables: `:ignore` then, and `back/1` starts it."
  @spec oban_spec() :: Supervisor.child_spec()
  def oban_spec do
    config = Application.fetch_env!(:alternera, Oban)
    Supervisor.child_spec({Oban, config}, start: {__MODULE__, :start_oban, [config]})
  end

  @doc false
  def start_oban(config) do
    if NodeSnapshot.started_without_database?() and not :persistent_term.get(@back, false),
      do: :ignore,
      else: Oban.start_link(config)
  end

  @doc """
  The database is back: the background jobs start, what follows a start is
  done, and what the caches took from the file is read again. The loaders with
  a timer of their own (licence, offline mode, plugin switches, trusted roots)
  do so within a minute.

  An error when the jobs could not be started, and then it is to be called
  again. A cache that could not be read holds up nothing: it is logged, and the
  cache reads again by its own timer.
  """
  @spec back(DateTime.t()) :: :ok | {:error, term()}
  def back(boot_time) do
    :persistent_term.put(@back, true)
    attempt("the tenants' settings", &SettingsCache.refresh/0)
    attempt("the reverse sites", &SiteCache.refresh/0)
    attempt("the tenants' caches", &Loader.forget_tenants/0)
    attempt("the partitions ahead", &HourlyPartitionBoot.run/0)

    case Supervisor.restart_child(@supervisor, Oban) do
      {:ok, _pid} -> AfterStart.run(boot_time)
      {:error, :running} -> AfterStart.run(boot_time)
      {:error, reason} -> {:error, {:background_jobs, reason}}
    end
  end

  @doc """
  The node is stopping. Without the database its job queues stop asking for
  jobs, and one that is asking no longer waits for a connection: each would try
  five times before it stopped, 20 to 30 seconds in all, and 30 is what Docker
  and Kubernetes give a container.

  Told to the queues themselves, as `Oban.pause_queue/2` with `local_only`
  would: that goes by way of the database. A job that runs is left to end.
  """
  @spec stopping() :: :ok
  def stopping do
    unless DatabaseHealth.readable?() do
      :ok = ObanRepo.wait_for_connection(false)
      match = [{{{Oban, {:producer, :_}}, :"$1", :_}, [], [:"$1"]}]

      for producer <- Oban.Registry.select(match),
          do: send(producer, {:notification, :signal, %{"action" => "pause", "queue" => "*"}})
    end

    :ok
  end

  defp attempt(what, fun) do
    fun.()
  rescue
    error -> not_read(what, Exception.message(error))
  catch
    :exit, reason -> not_read(what, inspect(reason, limit: 5))
  end

  defp not_read(what, reason) do
    Logger.error("The database is back, and #{what} could not be seen to: #{reason}")
    :error
  end
end
