defmodule AlterneraProxy.Licensing.Loader do
  @moduledoc """
  Supervisor child that reads the stored licence key once the database is
  reachable, keeps re-reading it, and re-reads it at once when another node
  announces a change.

  `Application.start/2` runs before the supervision tree, so nothing there can
  query the `installation_settings` row. This process is placed right after
  the repos and PubSub in the tree, ahead of Oban and of every child that
  reads the boot feature snapshot. `init/1` subscribes to
  `Licensing.pubsub_topic/0`, then calls `Licensing.reload/0`, retrying with
  backoff for up to `boot_wait_ms/0` when the database is not ready (the Repo
  starts before its first connection succeeds), and only then takes the boot
  feature snapshot. If the database is still unreachable when that budget is
  spent, the node boots in Free mode and the periodic reload keeps trying;
  the first successful read after that is logged as needing a restart,
  because the supervisor children that consulted the snapshot will not start
  on their own.

  The periodic reload, every `reload_interval_ms/0`, is what carries a key
  saved on one instance to the others when they share the database without
  being an Erlang cluster; the PubSub announcement only makes it immediate
  where clustering exists. A change announced by this node is ignored, since
  `install_key/1` and `remove_key/0` already applied it locally. A key that
  has not changed costs one indexed row read per interval and no log line.

  In the Free edition (`Licensing.pro_edition?/0` false) none of that
  happens: the store is read once at boot only to warn if a key is stored
  there, no reload is scheduled, and the boot feature snapshot is taken
  from the free features and the `:features` overrides.
  """

  use GenServer

  require Logger

  alias AlterneraProxy.Licensing

  @boot_backoffs_ms [1_000, 2_000, 4_000, 8_000, 15_000]

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "How often the stored key is re-read, in milliseconds (`:license_reload_interval_ms`, default one minute)."
  @spec reload_interval_ms() :: pos_integer()
  def reload_interval_ms,
    do: Application.get_env(:alternera_proxy, :license_reload_interval_ms, 60_000)

  @doc "The most a boot waits for the first successful read, in milliseconds."
  @spec boot_wait_ms() :: pos_integer()
  def boot_wait_ms, do: Enum.sum(@boot_backoffs_ms)

  @impl true
  def init(_opts) do
    if Licensing.pro_edition?() do
      :ok = Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, Licensing.pubsub_topic())
      loaded? = load_at_boot(@boot_backoffs_ms)

      # Taken once per node. A restart of this process must not retake it:
      # the snapshot exists so that supervisor children see one licensing
      # verdict for the life of the node.
      unless Licensing.boot_snapshot_taken?(), do: Licensing.snapshot_features_at_boot()

      schedule_reload()
      {:ok, %{booted_without_key: not loaded?}}
    else
      warn_if_key_stored()
      unless Licensing.boot_snapshot_taken?(), do: Licensing.snapshot_features_at_boot()
      {:ok, %{booted_without_key: false}}
    end
  end

  @impl true
  def handle_info(:reload, state) do
    state =
      case Licensing.reload() do
        :ok -> note_recovery(state)
        {:error, _reason} -> state
      end

    # This process is the snapshot's single writer: hot-reloaded code can add
    # feature atoms the boot snapshot predates, and healing them here keeps
    # the `:persistent_term.put/2` global GC cost off the connection paths
    # that read the snapshot. One get and a list diff when nothing is missing.
    Licensing.heal_boot_snapshot()

    schedule_reload()
    {:noreply, state}
  end

  def handle_info({:license_changed, origin}, state) when origin == node(), do: {:noreply, state}

  def handle_info({:license_changed, origin}, state) do
    Logger.info("License key changed on #{origin}; reloading")

    case Licensing.reload() do
      :ok -> {:noreply, note_recovery(state)}
      {:error, _reason} -> {:noreply, state}
    end
  end

  # A message this code does not know, from a node on newer code during a
  # rolling deploy (`multi-instance.adoc`, Rolling deploys). A crash here
  # would lose what the sender broadcast next.
  def handle_info(message, state) do
    Logger.warning(
      "Licensing.Loader ignored an unknown message: #{inspect(message, limit: 5, printable_limit: 200)}"
    )

    {:noreply, state}
  end

  defp load_at_boot(backoffs) do
    case Licensing.reload() do
      :ok ->
        true

      {:error, _reason} ->
        case backoffs do
          [] ->
            Logger.error(
              "License key could not be read within #{boot_wait_ms()} ms of boot; " <>
                "starting in Free mode and retrying every #{reload_interval_ms()} ms"
            )

            false

          [wait | rest] ->
            Logger.warning("License key not readable yet; retrying in #{wait} ms")
            Process.sleep(wait)
            load_at_boot(rest)
        end
    end
  end

  # One read, no retry: the key is not going to be used, so a database that
  # is not ready yet is not worth waiting for here.
  defp warn_if_key_stored do
    if Licensing.key_stored?() do
      Logger.warning(
        "A license key is stored but this is the Free edition (ALTERNERA_PROXY_PRO is not " <>
          "true); the key is ignored and licensed features stay off"
      )
    end
  end

  defp note_recovery(%{booted_without_key: true} = state) do
    if Licensing.license() do
      Logger.warning(
        "License key read after the boot snapshot was taken without it: licensed " <>
          "surfaces are on now, but the reverse proxy and metrics collection start " <>
          "at boot and need a restart"
      )
    end

    %{state | booted_without_key: false}
  end

  defp note_recovery(state), do: state

  defp schedule_reload, do: Process.send_after(self(), :reload, reload_interval_ms())
end
