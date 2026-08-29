defmodule ReactiveProxy.Telemetry.SystemMetricSnapshotTest do
  @moduledoc """
  Feature 033 (T007) — resource-level tests for the new
  installation-global snapshot table (`data-model.md` §2).

  This table exists to fix the N×-duplication defect: installation-global
  counters (secure-ingress handshakes, connection-admission rejections, DB
  queue time, recording-buffer depth) used to be copied verbatim into
  EVERY tenant's row, so any cross-tenant aggregate over-reported them by
  the tenant count. They live here instead — one row per flush per node,
  written even when no tenant served traffic, so the global timeline
  series have no holes while the node runs.

  Unlike `PerformanceMetricSnapshot` this resource is NOT multitenant and
  NOT partitioned: reads and writes take no tenant context.
  """
  use ReactiveProxy.DataCase, async: false

  alias Ash.Domain.Info, as: DomainInfo
  alias ReactiveProxy.Telemetry.SystemMetricSnapshot

  defp attrs(overrides \\ %{}) do
    Map.merge(
      %{
        node: to_string(Node.self()),
        snapshot_at: DateTime.utc_now(),
        interval_seconds: 60
      },
      overrides
    )
  end

  defp create!(overrides \\ %{}) do
    SystemMetricSnapshot
    |> Ash.Changeset.for_create(:create, attrs(overrides))
    |> Ash.create!(authorize?: false)
  end

  describe "create" do
    test "creates a row with no tenant context at all" do
      snapshot = create!()

      assert snapshot.id
      assert snapshot.node == to_string(Node.self())
      assert snapshot.interval_seconds == 60
    end

    test "node is required" do
      assert {:error, error} =
               SystemMetricSnapshot
               |> Ash.Changeset.for_create(:create, Map.put(attrs(), :node, nil))
               |> Ash.create(authorize?: false)

      assert Exception.message(error) =~ "node"
    end

    test "node must be non-empty" do
      assert {:error, _} =
               SystemMetricSnapshot
               |> Ash.Changeset.for_create(:create, Map.put(attrs(), :node, ""))
               |> Ash.create(authorize?: false)
    end

    test "counters default to zero" do
      snapshot = create!()

      assert snapshot.secure_handshakes == 0
      assert snapshot.secure_refusals == 0
      assert snapshot.reverse_accepts == 0
      assert snapshot.admission_rejected == 0
      assert snapshot.recording_errors == 0
      assert snapshot.db_queue_samples == 0
    end

    test "rejects a negative counter" do
      assert {:error, _} =
               SystemMetricSnapshot
               |> Ash.Changeset.for_create(:create, attrs(%{secure_handshakes: -1}))
               |> Ash.create(authorize?: false)
    end

    test "rejects a negative duration" do
      assert {:error, _} =
               SystemMetricSnapshot
               |> Ash.Changeset.for_create(:create, attrs(%{secure_handshake_avg: -1.0}))
               |> Ash.create(authorize?: false)
    end

    test "rejects a non-positive interval" do
      assert {:error, _} =
               SystemMetricSnapshot
               |> Ash.Changeset.for_create(:create, attrs(%{interval_seconds: 0}))
               |> Ash.create(authorize?: false)
    end

    test "accepts the full recording-buffer depth gauge set" do
      snapshot =
        create!(%{
          exchange_depth_min: 0,
          exchange_depth_avg: 12.5,
          exchange_depth_max: 40,
          ws_message_depth_min: 1,
          ws_message_depth_avg: 2.0,
          ws_message_depth_max: 3,
          ws_session_depth_min: 0,
          ws_session_depth_avg: 0.0,
          ws_session_depth_max: 0,
          test_execution_depth_min: 0,
          test_execution_depth_avg: 1.5,
          test_execution_depth_max: 5,
          recording_errors: 2
        })

      assert snapshot.exchange_depth_avg == 12.5
      assert snapshot.exchange_depth_max == 40
      assert snapshot.recording_errors == 2
    end
  end

  describe "in_range read action" do
    test "returns only rows inside the window, oldest first" do
      # UUIDv7 ids are time-ordered and the range filter works on them, so
      # rows must be created in the order their timestamps imply.
      old = create!(%{secure_handshakes: 1})
      recent = create!(%{secure_handshakes: 2})

      from = DateTime.add(DateTime.utc_now(), -60, :second)
      to = DateTime.add(DateTime.utc_now(), 60, :second)

      ids =
        SystemMetricSnapshot
        |> Ash.Query.for_read(:in_range, %{from_time: from, to_time: to})
        |> Ash.read!(authorize?: false)
        |> Enum.map(& &1.id)

      assert old.id in ids
      assert recent.id in ids
      assert Enum.find_index(ids, &(&1 == old.id)) < Enum.find_index(ids, &(&1 == recent.id))
    end

    test "excludes rows outside the window" do
      snapshot = create!()

      from = DateTime.add(DateTime.utc_now(), -7200, :second)
      to = DateTime.add(DateTime.utc_now(), -3600, :second)

      ids =
        SystemMetricSnapshot
        |> Ash.Query.for_read(:in_range, %{from_time: from, to_time: to})
        |> Ash.read!(authorize?: false)
        |> Enum.map(& &1.id)

      refute snapshot.id in ids
    end

    test "a row written this second is inside a window ending now" do
      # Regression: `to_time` used to be `:utc_datetime`, which truncates to
      # the second, while `UUIDv7.upper_bound/1` builds the ceiling for a
      # single MILLISECOND. A row written at 10:30:36.184 therefore fell
      # OUTSIDE a window ending at 10:30:36.184 — the newest snapshot was
      # invisible for up to a second after it was written, which is exactly
      # the row an operator watching a live range cares about most.
      snapshot = create!()

      ids =
        SystemMetricSnapshot
        |> Ash.Query.for_read(:in_range, %{
          from_time: DateTime.add(DateTime.utc_now(), -60, :second),
          to_time: DateTime.utc_now()
        })
        |> Ash.read!(authorize?: false)
        |> Enum.map(& &1.id)

      assert snapshot.id in ids
    end

    test "a nil to_time is an open-ended window" do
      snapshot = create!()

      from = DateTime.add(DateTime.utc_now(), -60, :second)

      ids =
        SystemMetricSnapshot
        |> Ash.Query.for_read(:in_range, %{from_time: from, to_time: nil})
        |> Ash.read!(authorize?: false)
        |> Enum.map(& &1.id)

      assert snapshot.id in ids
    end
  end

  describe "multitenancy" do
    test "reads need no tenant and are never tenant-filtered" do
      snapshot = create!()

      ids =
        SystemMetricSnapshot
        |> Ash.read!(authorize?: false)
        |> Enum.map(& &1.id)

      assert snapshot.id in ids
    end
  end

  test "is registered in the Telemetry domain" do
    assert SystemMetricSnapshot in DomainInfo.resources(ReactiveProxy.Telemetry)
  end
end
