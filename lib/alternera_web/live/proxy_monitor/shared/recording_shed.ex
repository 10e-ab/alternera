defmodule AlterneraWeb.ProxyMonitor.Shared.RecordingShed do
  @moduledoc """
  What the viewer's tenant sheds while the recording database is away, as
  the monitor holds it: the last counts of each node, summed for the HTTP
  tab's warning.

  `Alternera.Proxy.RecordingOutage.announce_shed/1` broadcasts a node's
  counts about once a second for as long as it sheds, and an empty map when
  its database is back. A node that dies mid-outage says neither, so counts
  not renewed within `stale_ms/0` are left out.
  """

  alias Alternera.Proxy.RecordingOutage

  @stale_ms 10_000

  @typedoc "By node: its counts, and when they came (monotonic ms)."
  @type t :: %{optional(node()) => {RecordingOutage.counts(), integer()}}

  @doc "How long a node's counts stand without being renewed."
  def stale_ms, do: @stale_ms

  @doc """
  Subscribes the calling process to the tenant's counts. Starts from this
  node's own, so a page opened during an outage shows them at once.
  """
  @spec subscribe(String.t(), integer()) :: t()
  def subscribe(tenant_id, now \\ now()) do
    :ok = RecordingOutage.subscribe(tenant_id)
    put(%{}, node(), RecordingOutage.shed_counts(tenant_id), now)
  end

  @doc "Stores a node's latest counts; empty ones clear it."
  @spec put(t(), node(), RecordingOutage.counts(), integer()) :: t()
  def put(shed, node, counts, now \\ now())
  def put(shed, node, counts, _now) when counts == %{}, do: Map.delete(shed, node)
  def put(shed, node, counts, now), do: Map.put(shed, node, {counts, now})

  @doc "The nodes' counts added up, in words; nil when nothing is shed."
  @spec summary(t(), integer()) :: String.t() | nil
  def summary(shed, now \\ now()) do
    shed
    |> Map.values()
    |> Enum.filter(fn {_counts, at} -> now - at < @stale_ms end)
    |> Enum.reduce(%{}, fn {counts, _at}, acc ->
      Map.merge(acc, counts, fn _kind, a, b -> a + b end)
    end)
    |> RecordingOutage.shed_summary()
  end

  defp now, do: System.monotonic_time(:millisecond)
end
