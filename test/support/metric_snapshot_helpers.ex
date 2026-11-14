defmodule AlterneraProxy.MetricSnapshotHelpers do
  @moduledoc """
  Finds the metric snapshot rows one `PerformanceMetrics` flush wrote.

  Do not take `List.last/1` of a read to find "the row the flush wrote":
  - `system_metric_snapshots` is shared by the whole installation and can
    already hold rows committed outside any sandbox (a periodic flush that
    ran after `after_suite` in `test_helper.exs` switched the sandbox to
    `:auto`). Every test sees those rows.
  - An unsorted read comes back in heap order, and an insert can reuse the
    space a rolled-back row of an earlier test left, so the newest row is
    not reliably last.
  - Sorting does not settle it either: consecutive flushes in a test land in
    the same millisecond, which is the precision of both the UUIDv7 `id` and
    the monotonic `start_time` that `snapshot_at` derives from.

  `flushed_rows!/2` reads the ids before the flush and returns only the rows
  that are new afterwards, asserting that there is exactly one of each.
  """
  use Boundary, top_level?: true, check: [in: false, out: false]

  import ExUnit.Assertions

  alias AlterneraProxy.Proxy.TrafficQuery
  alias AlterneraProxy.Telemetry.PerformanceMetricSnapshot
  alias AlterneraProxy.Telemetry.SystemMetricSnapshot

  @doc "Every system snapshot row, in no particular order."
  def system_rows, do: Ash.read!(SystemMetricSnapshot, authorize?: false)

  @doc "Every snapshot row of `tenant_id`, in no particular order."
  def tenant_rows(tenant_id) do
    PerformanceMetricSnapshot
    |> TrafficQuery.all_history("test assertion: every row a flush wrote")
    |> Ash.read!(authorize?: false, tenant: tenant_id)
  end

  @doc """
  Runs `flush_fun` and returns `%{result: …, system: row, tenant: row | nil}`:
  its return value, the one system row it wrote and, with `tenant: id`, the
  one row it wrote for that tenant.
  """
  def flushed_rows!(flush_fun, opts \\ []) when is_function(flush_fun, 0) do
    tenant_id = Keyword.get(opts, :tenant)
    system_before = ids(system_rows())
    tenant_before = if tenant_id, do: ids(tenant_rows(tenant_id))

    result = flush_fun.()

    %{
      result: result,
      system: only_new!(system_rows(), system_before, "system"),
      tenant: if(tenant_id, do: only_new!(tenant_rows(tenant_id), tenant_before, "tenant"))
    }
  end

  defp ids(rows), do: MapSet.new(rows, & &1.id)

  defp only_new!(rows, before, kind) do
    case Enum.reject(rows, &MapSet.member?(before, &1.id)) do
      [row] -> row
      new -> flunk("expected the flush to write one #{kind} row, it wrote #{length(new)}")
    end
  end
end
