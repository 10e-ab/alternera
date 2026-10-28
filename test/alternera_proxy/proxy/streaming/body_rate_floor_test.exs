defmodule AlterneraProxy.Proxy.Streaming.BodyRateFloorTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.Streaming.BodyRateFloor

  @idle 30_000
  @rate 500

  describe "idle bound (floor disabled)" do
    test "the first byte gets a full idle window of grace" do
      floor = BodyRateFloor.new(@idle, 0, 0)
      assert BodyRateFloor.remaining(floor, 0) == @idle
      assert BodyRateFloor.remaining(floor, @idle - 1) == 1
      assert BodyRateFloor.remaining(floor, @idle) == 0
      assert BodyRateFloor.expired_reason(floor, @idle) == :inbound_body_timeout
    end

    test "progress resets the idle window regardless of size" do
      floor = BodyRateFloor.new(@idle, 0, 0) |> BodyRateFloor.progress(1, 29_000)
      assert BodyRateFloor.remaining(floor, 29_000) == @idle
    end
  end

  describe "throughput floor" do
    test "a one-byte drip just inside the idle window dies on its second frame" do
      floor = BodyRateFloor.new(@idle, @rate, 0)
      t1 = @idle - 1
      floor = BodyRateFloor.progress(floor, 1, t1)
      # One byte at 500 B/s is worth 2ms of deadline, not a fresh 30s window.
      assert BodyRateFloor.remaining(floor, t1) == 3
      t2 = t1 + @idle - 1
      assert BodyRateFloor.remaining(floor, t2) == 0
      assert BodyRateFloor.expired_reason(floor, t2) == :inbound_body_too_slow
    end

    test "a client exactly at the floor keeps pace" do
      # 500 bytes every second for a minute: the deadline never falls behind.
      floor =
        Enum.reduce(1..60, BodyRateFloor.new(@idle, @rate, 0), fn s, floor ->
          now = s * 1000
          assert BodyRateFloor.remaining(floor, now) > 0, "fell behind at second #{s}"
          BodyRateFloor.progress(floor, @rate, now)
        end)

      assert BodyRateFloor.remaining(floor, 60_000) == @idle
    end

    test "a client above the floor sees exactly the idle bound" do
      floor = BodyRateFloor.new(@idle, @rate, 0) |> BodyRateFloor.progress(65_536, 100)
      # 64 KiB is worth 131s of credit, but the deadline is clamped to one
      # idle window from now — the idle guarantee is unchanged above the floor.
      assert BodyRateFloor.remaining(floor, 100) == @idle
    end

    test "sub-millisecond remainders carry over exactly" do
      # 1 byte at 1500 B/s is 0.67ms — div/1 alone would credit nothing and a
      # stream of tiny frames at a healthy rate would be killed.
      floor = BodyRateFloor.new(@idle, 1_500, 0)
      floor = Enum.reduce(1..3, floor, &BodyRateFloor.progress(&2, 1, &1))
      assert floor.deadline == @idle + 2
      assert floor.carry == 0
    end

    test "a burst then a long pause is judged by the idle bound, not the average" do
      floor = BodyRateFloor.new(@idle, @rate, 0) |> BodyRateFloor.progress(100_000, 1_000)
      assert BodyRateFloor.remaining(floor, 1_000 + @idle) == 0
      assert BodyRateFloor.expired_reason(floor, 1_000 + @idle) == :inbound_body_timeout
    end
  end

  describe "exclude/2" do
    test "time blocked on the upstream is not charged to the client" do
      floor = BodyRateFloor.new(@idle, @rate, 0)
      # Client sent 500 bytes at t=1s; we then sat 20s in the upstream write.
      floor = BodyRateFloor.progress(floor, @rate, 1_000) |> BodyRateFloor.exclude(20_000)
      # Without the exclusion the deadline would be 31s; with it 51s, so at
      # t=41s the client is still within its window.
      assert BodyRateFloor.remaining(floor, 41_000) == 10_000
      # ...and the progress stamp moved too, so the expiry label stays honest.
      assert BodyRateFloor.expired_reason(floor, 51_000) == :inbound_body_timeout
    end
  end
end
