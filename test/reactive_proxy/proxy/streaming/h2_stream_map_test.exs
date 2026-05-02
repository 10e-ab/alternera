defmodule ReactiveProxy.Proxy.Streaming.H2StreamMapTest do
  @moduledoc """
  TDD Phase 3.2 (T009) — failing-first tests for the streaming H2 stream map.

  Adapted from `test/reactive_proxy/proxy/h2_stream_map_test.exs` onto the
  new `Streaming.*` namespace.

  Contract: `specs/023-streaming-proxy/contracts/h2-codec.md` — bidirectional
  remap inbound_id ↔ outbound_id, monotonically increasing odd IDs per side,
  GC on stream completion.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Proxy.Streaming.H2StreamMap

  describe "new/0" do
    test "returns an empty map with no completed streams" do
      m = H2StreamMap.new()
      assert H2StreamMap.last_completed_inbound_id(m) == 0
      assert H2StreamMap.to_upstream(m, 1) == :error
    end
  end

  describe "allocate/2 — monotonically increasing odd IDs" do
    test "the first inbound stream maps to upstream stream 1" do
      m = H2StreamMap.new()
      assert {:ok, 1, _m} = H2StreamMap.allocate(m, 1)
    end

    test "subsequent allocations return the next monotonic odd integer" do
      {:ok, 1, m} = H2StreamMap.allocate(H2StreamMap.new(), 1)
      {:ok, 3, m} = H2StreamMap.allocate(m, 3)
      {:ok, 5, m} = H2StreamMap.allocate(m, 5)
      assert {:ok, 7, _m} = H2StreamMap.allocate(m, 7)
    end

    test "allocations stay monotonic regardless of inbound stream IDs" do
      {:ok, 1, m} = H2StreamMap.allocate(H2StreamMap.new(), 11)
      {:ok, 3, m} = H2StreamMap.allocate(m, 3)
      assert {:ok, 5, _m} = H2StreamMap.allocate(m, 99)
    end
  end

  describe "bidirectional remap (to_upstream / to_inbound)" do
    test "are inverse lookups for an allocated pair" do
      {:ok, up, m} = H2StreamMap.allocate(H2StreamMap.new(), 7)
      assert {:ok, ^up} = H2StreamMap.to_upstream(m, 7)
      assert {:ok, 7} = H2StreamMap.to_inbound(m, up)
    end

    test "to_upstream returns :error for an unknown inbound ID" do
      m = H2StreamMap.new()
      assert H2StreamMap.to_upstream(m, 999) == :error
    end

    test "to_inbound returns :error for an unknown upstream ID" do
      m = H2StreamMap.new()
      assert H2StreamMap.to_inbound(m, 999) == :error
    end
  end

  describe "mark_state/3 + get_state/2" do
    test "records and reads back lifecycle states" do
      {:ok, _up, m} = H2StreamMap.allocate(H2StreamMap.new(), 1)
      m = H2StreamMap.mark_state(m, 1, :open)
      assert {:ok, :open} = H2StreamMap.get_state(m, 1)

      m = H2StreamMap.mark_state(m, 1, :half_closed_remote)
      assert {:ok, :half_closed_remote} = H2StreamMap.get_state(m, 1)
    end

    test "valid transition :idle → :open succeeds" do
      {:ok, _up, m} = H2StreamMap.allocate(H2StreamMap.new(), 1)
      m = H2StreamMap.mark_state(m, 1, :idle)
      m = H2StreamMap.mark_state(m, 1, :open)
      assert {:ok, :open} = H2StreamMap.get_state(m, 1)
    end

    test "invalid transition :closed → :open is rejected" do
      {:ok, _up, m} = H2StreamMap.allocate(H2StreamMap.new(), 1)
      m = H2StreamMap.mark_state(m, 1, :open)
      m = H2StreamMap.mark_state(m, 1, :closed)

      assert_raise ArgumentError, fn ->
        H2StreamMap.mark_state(m, 1, :open)
      end
    end
  end

  describe "GC on stream completion (prune_closed)" do
    test "removes only :closed streams; preserves all others" do
      {:ok, _, m} = H2StreamMap.allocate(H2StreamMap.new(), 1)
      {:ok, _, m} = H2StreamMap.allocate(m, 3)
      {:ok, _, m} = H2StreamMap.allocate(m, 5)

      m = H2StreamMap.mark_state(m, 1, :open)
      m = H2StreamMap.mark_state(m, 3, :closed)
      m = H2StreamMap.mark_state(m, 5, :half_closed_local)

      pruned = H2StreamMap.prune_closed(m)

      assert {:ok, :open} = H2StreamMap.get_state(pruned, 1)
      assert :error = H2StreamMap.get_state(pruned, 3)
      assert {:ok, :half_closed_local} = H2StreamMap.get_state(pruned, 5)
    end
  end

  describe "last_completed_inbound_id/1" do
    test "returns 0 for an empty map" do
      assert H2StreamMap.last_completed_inbound_id(H2StreamMap.new()) == 0
    end

    test "returns the highest inbound stream ID whose state is :closed" do
      {:ok, _, m} = H2StreamMap.allocate(H2StreamMap.new(), 1)
      {:ok, _, m} = H2StreamMap.allocate(m, 3)
      {:ok, _, m} = H2StreamMap.allocate(m, 5)
      {:ok, _, m} = H2StreamMap.allocate(m, 7)

      m = H2StreamMap.mark_state(m, 1, :closed)
      m = H2StreamMap.mark_state(m, 5, :closed)
      m = H2StreamMap.mark_state(m, 3, :open)
      m = H2StreamMap.mark_state(m, 7, :half_closed_remote)

      assert H2StreamMap.last_completed_inbound_id(m) == 5
    end

    test "ignores non-closed states even if they have higher IDs" do
      {:ok, _, m} = H2StreamMap.allocate(H2StreamMap.new(), 1)
      {:ok, _, m} = H2StreamMap.allocate(m, 99)

      m = H2StreamMap.mark_state(m, 1, :closed)
      m = H2StreamMap.mark_state(m, 99, :open)

      assert H2StreamMap.last_completed_inbound_id(m) == 1
    end
  end
end
