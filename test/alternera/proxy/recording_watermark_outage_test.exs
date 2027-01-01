defmodule Alternera.Proxy.RecordingWatermarkOutageTest do
  @moduledoc """
  `RecordingWatermark.hold/2` while the database is away: a producer the
  marks would hold is shed when its tenant's policy is `:pass` or
  `:refuse`, and held as ever when it is `:hold` or the database is
  reachable. The spec here is a test's own: a private table, marks of
  three and one, a policy read from the test.
  """
  # async: false — the outage flag and the shed table are the node's.
  use ExUnit.Case, async: false

  alias Alternera.Proxy.RecordingOutage
  alias Alternera.Proxy.RecordingWatermark

  setup do
    table = :ets.new(:watermark_outage_test, [:set, :public])
    {:ok, policies} = Agent.start_link(fn -> %{} end)

    spec = %{
      flusher: :no_such_flusher,
      table: table,
      tenant_rows: nil,
      high_water: fn -> 3 end,
      low_water: fn -> 1 end,
      policy: fn tenant -> Agent.get(policies, &Map.get(&1, tenant, :hold)) end,
      kind: :exchanges,
      event: [:alternera, :watermark_outage_test, :backpressure],
      label: "[WatermarkOutageTest]"
    }

    # No buffer's flush may set or clear the flag under these tests.
    Alternera.RecordingBuffers.suspend()

    # The shed counts go first: `database_up/0` reports any it finds, and
    # the report writes notifications, which this test has no database for.
    :ets.delete_all_objects(:recording_outage_shed)
    RecordingOutage.database_up()

    on_exit(fn ->
      :ets.delete_all_objects(:recording_outage_shed)
      RecordingOutage.database_up()
    end)

    %{spec: spec, policies: policies}
  end

  defp fill(table, count) do
    for n <- 1..count, do: :ets.insert(table, {{:row, n}, :row})
    :ok
  end

  defp set_policy(policies, tenant, policy),
    do: Agent.update(policies, &Map.put(&1, tenant, policy))

  test "a row that was written during the wait is not shed", ctx do
    fill(ctx.spec.table, 4)
    set_policy(ctx.policies, "t", :pass)
    RecordingOutage.database_down(%RuntimeError{message: "away"})

    assert RecordingWatermark.hold(ctx.spec, "t", fn -> false end) == :ok
    assert RecordingOutage.shed_counts() == %{}
    assert RecordingWatermark.hold(ctx.spec, "t", fn -> true end) == :shed
    assert RecordingOutage.shed_counts() == %{{"t", :exchanges} => 1}
  end

  test "below the marks nothing is held or shed, whatever the policy", ctx do
    fill(ctx.spec.table, 1)
    set_policy(ctx.policies, "t", :pass)
    RecordingOutage.database_down(%RuntimeError{message: "away"})

    assert RecordingWatermark.reason_to_hold(ctx.spec, "t") == nil
    assert RecordingWatermark.hold(ctx.spec, "t") == :ok
    assert RecordingOutage.shed_counts() == %{}
  end

  test "above high water with the database away, pass and refuse shed, hold holds", ctx do
    fill(ctx.spec.table, 4)
    RecordingOutage.database_down(%RuntimeError{message: "away"})
    assert RecordingWatermark.reason_to_hold(ctx.spec, "t") == :high_water

    set_policy(ctx.policies, "t", :pass)
    assert RecordingWatermark.hold(ctx.spec, "t") == :shed

    set_policy(ctx.policies, "t", :refuse)
    assert RecordingWatermark.hold(ctx.spec, "t") == :shed
    assert RecordingOutage.shed_counts() == %{{"t", :exchanges} => 2}

    # `:hold` waits on the flusher; there is none, so the producer keeps
    # waiting — which is the hold. Seen from outside: it does not return.
    set_policy(ctx.policies, "t", :hold)
    refute RecordingWatermark.shed?(ctx.spec, "t")
    holder = Task.async(fn -> RecordingWatermark.hold(ctx.spec, "t") end)
    refute Task.yield(holder, 150)
    Task.shutdown(holder, :brutal_kill)
  end

  test "with the database reachable a pass tenant is held like any other", ctx do
    fill(ctx.spec.table, 4)
    set_policy(ctx.policies, "t", :pass)

    refute RecordingWatermark.shed?(ctx.spec, "t")
    holder = Task.async(fn -> RecordingWatermark.hold(ctx.spec, "t") end)
    refute Task.yield(holder, 150)
    Task.shutdown(holder, :brutal_kill)
    assert RecordingOutage.shed_counts() == %{}
  end

  test "a shed hold emits the buffer's event with shed: true", ctx do
    fill(ctx.spec.table, 4)
    set_policy(ctx.policies, "t", :pass)
    RecordingOutage.database_down(%RuntimeError{message: "away"})

    test = self()
    handler = "watermark-outage-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      ctx.spec.event,
      fn _event, measurements, metadata, _config ->
        send(test, {:event, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    assert RecordingWatermark.hold(ctx.spec, "t") == :shed
    # Measured, so a busy machine may make it a few milliseconds; a wait for
    # the flusher, of which there is none here, would not end.
    assert_receive {:event, %{wait_ms: wait_ms}, %{reason: :high_water, shed: true}}
    assert wait_ms < 100
  end
end
