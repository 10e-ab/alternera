defmodule AlterneraProxy.SsrfAllowlist.Loader do
  @moduledoc """
  Supervisor child that fills the saved SSRF allowlist's snapshot
  (`AlterneraProxy.SsrfAllowlist`) from the database, keeps re-reading
  it, and re-reads it at once when another node announces a save.

  Placed right after `AlterneraProxy.Licensing.Loader`, which has already
  waited for the database, and ahead of the proxy listeners, so the first
  dial sees the saved list. `init/1` reads it once and logs what an operator
  should hear about both lists (`SsrfAllowlist.boot_notes/2`: an entry that
  does not read, and the entries without a door); if the read fails the node
  starts with the configured list alone and the periodic re-read, every
  `reload_interval_ms/0`, picks the saved one up. That re-read is also what
  carries a save to instances that share the database without being an
  Erlang cluster; the PubSub announcement only makes it immediate where
  clustering exists. A save made on this node is already in its snapshot,
  so its own announcement is ignored.
  """

  use GenServer

  require Logger

  alias AlterneraProxy.SsrfAllowlist
  alias AlterneraProxy.SystemSettings

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "How often the saved list is re-read, in milliseconds (`:ssrf_allowlist_reload_interval_ms`, default one minute)."
  @spec reload_interval_ms() :: pos_integer()
  def reload_interval_ms,
    do: Application.get_env(:alternera_proxy, :ssrf_allowlist_reload_interval_ms, 60_000)

  @impl true
  def init(_opts) do
    :ok = Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, SsrfAllowlist.pubsub_topic())

    if reload() == :error do
      Logger.error(
        "[SsrfAllowlist] the saved allowlist could not be read at boot; only the " <>
          "configured list applies until a re-read succeeds"
      )
    end

    log_boot_notes()
    schedule_reload()
    {:ok, %{}}
  end

  # Once, when the node starts: the entries that do not read, and the ones
  # that name no door (`SsrfAllowlist.boot_notes/2`). The periodic re-read
  # says nothing; the page validates what it saves. The saved list is
  # named only while the gate counts it: otherwise it allows nothing.
  defp log_boot_notes do
    configured =
      case SsrfAllowlist.configured_source() do
        :env -> "SSRF_CONNECT_ALLOWLIST"
        :config -> "the configured allowlist (:ssrf_connect_allowlist)"
      end

    saved =
      if SsrfAllowlist.saved_counts?(),
        do: SsrfAllowlist.saved(),
        else: []

    notes =
      SsrfAllowlist.boot_notes(SsrfAllowlist.configured(), configured) ++
        SsrfAllowlist.boot_notes(saved, "the list saved on Admin → Allowed addresses")

    for {level, message} <- notes, do: Logger.log(level, message)
    :ok
  end

  @impl true
  def handle_info(:reload, state) do
    _ = reload()
    schedule_reload()
    {:noreply, state}
  end

  def handle_info({:ssrf_allowlist_changed, origin}, state) when origin == node(),
    do: {:noreply, state}

  def handle_info({:ssrf_allowlist_changed, origin}, state) do
    Logger.info("[SsrfAllowlist] saved allowlist changed on #{origin}; reloading")
    _ = reload()
    {:noreply, state}
  end

  # A message this code does not know, from a node on newer code during a
  # rolling deploy (`multi-instance.adoc`, Rolling deploys). A crash here
  # would lose what the sender broadcast next.
  def handle_info(message, state) do
    Logger.warning(
      "SsrfAllowlist.Loader ignored an unknown message: #{inspect(message, limit: 5, printable_limit: 200)}"
    )

    {:noreply, state}
  end

  # `read_ssrf_allowlist/0` logs its own failure; the snapshot is kept.
  defp reload do
    case SystemSettings.read_ssrf_allowlist() do
      {:ok, hosts} -> SsrfAllowlist.put_saved(hosts)
      :error -> :error
    end
  end

  defp schedule_reload, do: Process.send_after(self(), :reload, reload_interval_ms())
end
