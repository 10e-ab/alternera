defmodule Alternera.Proxy.RecordingWatermarkTest do
  @moduledoc """
  Which held producers `RecordingWatermark.release/2` lets go: as many as
  there is room for, tenants within their share first and then the longest
  held, within each tenant's share.
  The flusher's side of the watermark on tables of the test's own; the
  buffers' tests cover it with a flusher and real producers.
  """
  use ExUnit.Case, async: true

  alias Alternera.Proxy.RecordingWatermark

  setup do
    table = :ets.new(:rows, [:public, :set])
    tenant_rows = :ets.new(:tenant_rows, [:public, :set])

    spec = %{
      flusher: __MODULE__,
      table: table,
      tenant_rows: tenant_rows,
      high_water: fn -> 10 end,
      low_water: fn -> 4 end,
      policy: fn _tenant -> :hold end,
      kind: :exchanges,
      event: [:alternera, :recording_watermark_test],
      label: "[Test]"
    }

    %{spec: spec}
  end

  test "lets go as many as there is room for, the longest held first", %{spec: spec} do
    fill(spec, "a", 11)
    held = hold(spec, [{1, "a"}, {2, "a"}, {3, "a"}], :high_water)

    fill(spec, "a", 10)
    held = RecordingWatermark.release(spec, held)
    assert released() == []

    fill(spec, "a", 8)
    held = RecordingWatermark.release(spec, held)
    assert released() == [1, 2]
    assert RecordingWatermark.held_count(held) == 1

    fill(spec, "a", 9)
    held = RecordingWatermark.release(spec, held)
    assert released() == [3]
    assert RecordingWatermark.held_count(held) == 0
  end

  test "a producer that comes while others are held waits behind them", %{spec: spec} do
    fill(spec, "a", 11)
    held = hold(spec, [{1, "a"}], :high_water)

    fill(spec, "a", 9)
    assert {:noreply, held} = RecordingWatermark.await(spec, held, from(2), "a", :high_water)

    held = RecordingWatermark.release(spec, held)
    assert released() == [1]
    RecordingWatermark.release(spec, held)
    assert released() == [2]
  end

  test "a flooding tenant's producers do not take the room before another's", %{spec: spec} do
    fill(spec, "a", 11)
    held = hold(spec, [{1, "a"}, {2, "a"}, {3, "b"}, {4, "a"}], :high_water)

    # Tenant b has no row yet; it waits to add its first.
    fill(spec, "a", 9)
    held = RecordingWatermark.release(spec, held)
    assert released() == [3]

    # With nobody else waiting the flood goes on, in its order.
    fill(spec, "a", 8)
    held = RecordingWatermark.release(spec, held)
    assert released() == [1, 2]
    assert RecordingWatermark.held_count(held) == 1
  end

  test "a producer with nobody held before it goes on when there is room", %{spec: spec} do
    fill(spec, "a", 9)
    none = RecordingWatermark.none_held()
    assert {:reply, :ok, ^none} = RecordingWatermark.await(spec, none, from(1), "a", :high_water)
  end

  test "a producer held for its share finds no room above the high mark", %{spec: spec} do
    # Three tenants with rows: a share of three each, and a is under it. The
    # table passed the mark after the producer read its reason.
    fill(spec, "a", 1)
    fill(spec, "b", 5)
    fill(spec, "c", 5)
    none = RecordingWatermark.none_held()

    assert {:noreply, held} = RecordingWatermark.await(spec, none, from(1), "a", :tenant_share)
    assert RecordingWatermark.held_count(held) == 1
  end

  test "a tenant over its share does not keep the others back", %{spec: spec} do
    # Two tenants with rows: a share of five each.
    fill(spec, "a", 6)
    fill(spec, "b", 2)
    held = hold(spec, [{1, "a"}, {2, "a"}, {3, "b"}, {4, "b"}], :tenant_share)

    # Room for two in all, none of it tenant a's.
    held = RecordingWatermark.release(spec, held)
    assert released() == [3, 4]

    # One row under its share: one of the two.
    fill(spec, "a", 4)
    held = RecordingWatermark.release(spec, held)
    assert released() == [1]

    # At low water the share does not apply.
    fill(spec, "b", 0)
    held = RecordingWatermark.release(spec, held)
    assert released() == [2]
    assert held == RecordingWatermark.none_held()
  end

  test "a stretch of holding ends at low water, not when nobody is held", %{spec: spec} do
    fill(spec, "a", 11)
    held = hold(spec, [{1, "a"}], :high_water)

    fill(spec, "a", 8)
    held = RecordingWatermark.release(spec, held)
    assert %{producers: [], episode: %{count: 1}} = held

    assert {:reply, :ok, %{episode: %{count: 1}} = held} =
             RecordingWatermark.await(spec, held, from(2), "a", :high_water)

    fill(spec, "a", 4)
    assert RecordingWatermark.release(spec, held) == RecordingWatermark.none_held()
  end

  # ── helpers ────────────────────────────────────────────────────────────

  # Each held in turn, `{number, tenant}`; the table leaves no room or the
  # first one is held for its share.
  defp hold(spec, producers, reason) do
    Enum.reduce(producers, RecordingWatermark.none_held(), fn {number, tenant}, held ->
      {:noreply, held} = RecordingWatermark.await(spec, held, from(number), tenant, reason)
      held
    end)
  end

  # A caller of this process: `GenServer.reply/2` sends `{number, :ok}` here.
  defp from(number), do: {self(), number}

  defp released(acc \\ []) do
    receive do
      {number, :ok} when is_integer(number) -> released([number | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # Exactly `count` rows of `tenant` in the table, and counted.
  defp fill(spec, tenant, count) do
    :ets.match_delete(spec.table, {{tenant, :_}})
    for n <- 1..count//1, do: :ets.insert(spec.table, {{tenant, n}})
    RecordingWatermark.put_tenant_row_count(spec.tenant_rows, tenant, count)
  end
end
