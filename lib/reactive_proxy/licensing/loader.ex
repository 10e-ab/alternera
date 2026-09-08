defmodule ReactiveProxy.Licensing.Loader do
  @moduledoc """
  Supervisor child that reads the stored licence key once the database is
  reachable, and re-reads it when another node changes it.

  `Application.start/2` runs before the supervision tree, so nothing there can
  query the `installation_settings` row. This process is placed right after
  the repos and PubSub in the tree and does three things in `init/1`: subscribe
  to `Licensing.pubsub_topic/0`, `Licensing.reload/0`, and then
  `Licensing.snapshot_features_at_boot/0`, so every later child that reads
  the boot snapshot sees the stored key's verdict.

  A change announced by this node is ignored: `install_key/1` and
  `remove_key/0` already applied it locally before broadcasting, and the
  re-read would only race the write. In the test environment that also keeps
  the loader from querying outside a test's sandbox.
  """

  use GenServer

  require Logger

  alias ReactiveProxy.Licensing

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    :ok = Phoenix.PubSub.subscribe(ReactiveProxy.PubSub, Licensing.pubsub_topic())
    Licensing.reload()
    Licensing.snapshot_features_at_boot()
    {:ok, %{}}
  end

  @impl true
  def handle_info({:license_changed, origin}, state) when origin == node(), do: {:noreply, state}

  def handle_info({:license_changed, origin}, state) do
    Logger.info("License key changed on #{origin}; reloading")
    Licensing.reload()
    {:noreply, state}
  end

  def handle_info(other, state) do
    Logger.warning("Licensing.Loader ignored unexpected message: #{inspect(other)}")
    {:noreply, state}
  end
end
