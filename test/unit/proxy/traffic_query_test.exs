defmodule AlterneraProxy.Proxy.TrafficQueryTest do
  @moduledoc """
  The two bounds every partitioned-table reader falls back to: a default
  window of ONE retention unit, and an id floor derived from the row that
  caused the row being looked up.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Partition.UUIDv7
  alias AlterneraProxy.Proxy.TrafficQuery

  describe "default_lookback_start/2" do
    # An unknown tenant is the shape every non-tenant-scoped caller passes
    # (the cross-tenant sweep, an MCP call before the tenant is resolved).
    test "falls back to one week for an unknown tenant" do
      now = ~U[2026-09-03 12:00:00.000000Z]
      assert TrafficQuery.default_lookback_start(nil, now) == ~U[2026-08-27 12:00:00.000000Z]
    end

    test "an unresolvable tenant id gets the same default, not a crash" do
      now = ~U[2026-09-03 12:00:00.000000Z]

      assert TrafficQuery.default_lookback_start(Ecto.UUID.generate(), now) ==
               ~U[2026-08-27 12:00:00.000000Z]
    end
  end

  describe "window_start/3 and retention_horizon_start/3" do
    @now ~U[2026-09-03 12:00:00.000000Z]

    test "a window is counted in the tenant's own interval" do
      assert TrafficQuery.window_start(:day, 3, @now) == ~U[2026-08-31 12:00:00.000000Z]
      assert TrafficQuery.window_start(:week, 2, @now) == ~U[2026-08-20 12:00:00.000000Z]
      assert TrafficQuery.window_start(:month, 2, @now) == ~U[2026-07-03 12:00:00.000000Z]
    end

    test "the retention horizon spans the whole configured retention" do
      assert TrafficQuery.retention_horizon_start(:week, 4, @now) ==
               ~U[2026-08-06 12:00:00.000000Z]
    end

    # 0 means "keep forever": no bounded query can promise closure, so the
    # window opens as wide as the installation allows rather than collapsing
    # to one interval (which would silently skip most rows).
    test "keep-forever retention falls back to the maximum allowed, not to one interval" do
      horizon = TrafficQuery.retention_horizon_start(:week, 0, @now)

      assert DateTime.compare(horizon, TrafficQuery.window_start(:week, 1, @now)) == :lt
      assert DateTime.compare(horizon, TrafficQuery.window_start(:week, 4, @now)) == :lt
    end
  end

  describe "id_floor_for/2" do
    test "floors at the related row's own timestamp, minus slack" do
      related = UUIDv7.from_datetime(~U[2026-09-03 12:00:00.000000Z])

      {:ok, floor_time} = UUIDv7.to_datetime(TrafficQuery.id_floor_for(related))

      assert DateTime.compare(floor_time, ~U[2026-09-03 11:00:00.000Z]) == :eq
    end

    test "the floor sorts below the related id, so the related row's own window is never cut off" do
      related = UUIDv7.from_datetime(~U[2026-09-03 12:00:00.000000Z])

      assert TrafficQuery.id_floor_for(related) < related
    end

    # A caller with a non-UUID id (a stale link, a hand-typed value) must get a
    # legal query back rather than an exception in the middle of a template.
    test "an undecodable id yields a bound that prunes nothing" do
      assert TrafficQuery.id_floor_for("not-a-uuid") == "00000000-0000-0000-0000-000000000000"
    end

    # The slack can push the floor before the epoch, and UUIDv7 encodes the
    # timestamp UNSIGNED — a negative one wraps to the year 10889 and produces
    # a floor that matches NOTHING, emptying the modal instead of filling it.
    test "an id from the first hour of the epoch does not wrap into the far future" do
      floor = TrafficQuery.id_floor_for("00000000-0000-7000-8000-000000000000")

      assert floor <= "00000000-0000-7000-8000-000000000000"
    end

    # These ids arrive from client params. A well-formed UUID whose leading 48
    # bits are not a real millisecond parses fine and then blows up in
    # `DateTime.from_unix!/2` — it must not take the LiveView with it.
    test "a well-formed UUID that is not a UUIDv7 does not raise" do
      assert TrafficQuery.id_floor_for("ffffffff-ffff-ffff-ffff-ffffffffffff") ==
               "00000000-0000-0000-0000-000000000000"
    end
  end
end
