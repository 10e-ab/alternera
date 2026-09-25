defmodule ReactiveProxyWeb.Live.Shared.FrozenWindowTest do
  @moduledoc """
  Unit tests for the pause anchor.

  The anchor is the only pause signal in the URL: present means paused *and*
  frozen at that instant, absent means live. These tests pin that round trip
  and the window arithmetic every list depends on.
  """

  use ExUnit.Case, async: true

  alias ReactiveProxy.Partition.UUIDv7
  alias ReactiveProxyWeb.Live.Shared.FrozenWindow

  @at ~U[2026-08-12 10:00:00.000Z]

  describe "parse/1" do
    test "reads the anchor out of URL params" do
      assert FrozenWindow.parse(%{"paused_at" => "1786514400000"}) ==
               DateTime.from_unix!(1_786_514_400_000, :millisecond)
    end

    test "absent param means live" do
      assert FrozenWindow.parse(%{}) == nil
      assert FrozenWindow.parse(%{"paused_at" => ""}) == nil
    end

    test "an unreadable anchor means live rather than some other freeze point" do
      assert FrozenWindow.parse(%{"paused_at" => "not-a-number"}) == nil
      assert FrozenWindow.parse(%{"paused_at" => "123abc"}) == nil
    end

    test "passes an already-parsed anchor through" do
      assert FrozenWindow.parse(@at) == @at
    end
  end

  describe "put_param/2 and to_param/1" do
    test "round trips through the URL" do
      params = FrozenWindow.put_param(%{}, @at)

      assert FrozenWindow.parse(params) == @at
    end

    test "resuming removes the param entirely, so live is the absence of it" do
      params = FrozenWindow.put_param(%{"monitor_tab" => "http"}, @at)

      assert FrozenWindow.put_param(params, nil) == %{"monitor_tab" => "http"}
    end
  end

  describe "anchor_now/0" do
    # The URL carries milliseconds. An anchor stamped at microsecond precision
    # would not equal the one parsed back out of the param it just produced, and
    # that inequality reads as "the anchor changed" — work on a pause where
    # nothing moved.
    test "survives a round trip through the URL unchanged" do
      anchor = FrozenWindow.anchor_now()

      assert %{} |> FrozenWindow.put_param(anchor) |> FrozenWindow.parse() == anchor
    end

    test "is truncated to milliseconds" do
      assert {_value, 3} = FrozenWindow.anchor_now().microsecond
    end
  end

  describe "paused?/1" do
    test "is driven by the anchor alone" do
      assert FrozenWindow.paused?(@at)
      refute FrozenWindow.paused?(nil)
      assert FrozenWindow.paused?(%{"paused_at" => "1786514400000"})
      refute FrozenWindow.paused?(%{})
    end
  end

  describe "now/1" do
    test "is the anchor while paused" do
      assert FrozenWindow.now(@at) == @at
    end

    test "is the id clock while live" do
      before = UUIDv7.now()
      now = FrozenWindow.now(nil)

      assert DateTime.compare(now, before) in [:eq, :gt]
    end

    # Ids take Erlang system time, `DateTime.utc_now/0` the OS clock; while
    # the OS slews a correction the two part by tens of milliseconds, and a
    # bound on the OS clock fell below the id of a row recorded just before
    # it. On one clock this holds by construction — there is no seam to make
    # the OS clock slew, so it pins the contract rather than replaying the
    # failure.
    test "admits a row id minted just before it" do
      for _ <- 1..1_000 do
        id = Ash.UUIDv7.generate()
        {_from, to} = FrozenWindow.relative_range(60, nil)

        assert id <= UUIDv7.upper_bound(to)
      end
    end
  end

  describe "cap/2 and cap_range/2" do
    test "an open-ended window closes at the anchor" do
      assert FrozenWindow.cap(nil, @at) == @at

      assert FrozenWindow.cap_range({~U[2026-08-12 09:00:00Z], nil}, @at) ==
               {~U[2026-08-12 09:00:00Z], @at}
    end

    test "an upper bound past the anchor is pulled back to it" do
      assert FrozenWindow.cap(~U[2026-08-12 23:59:59Z], @at) == @at
    end

    test "an upper bound before the anchor is left alone" do
      earlier = ~U[2026-08-12 09:30:00Z]

      assert FrozenWindow.cap(earlier, @at) == earlier
    end

    test "a live window is untouched" do
      range = {~U[2026-08-12 09:00:00Z], nil}

      assert FrozenWindow.cap_range(range, nil) == range
    end

    test "an entirely unset range stays unset so callers can fall back" do
      assert FrozenWindow.cap_range({nil, nil}, @at) == {nil, nil}
    end
  end

  describe "relative_range/2" do
    test "ends at the anchor while paused, pinning both ends" do
      assert FrozenWindow.relative_range(60, @at) == {~U[2026-08-12 09:00:00.000Z], @at}
    end

    test "ends at now while live" do
      {from, to} = FrozenWindow.relative_range(60, nil)

      assert DateTime.diff(to, from, :minute) == 60
      assert DateTime.compare(to, UUIDv7.now()) in [:eq, :lt]
    end
  end

  describe "id_ceiling/1" do
    test "is the largest id belonging to the frozen window" do
      assert FrozenWindow.id_ceiling(@at) == UUIDv7.upper_bound(@at)
    end

    test "is absent while live" do
      assert FrozenWindow.id_ceiling(nil) == nil
    end
  end

  describe "extend_minutes/2" do
    test "adds the time elapsed since the freeze so the window keeps its floor" do
      five_minutes_ago = DateTime.add(DateTime.utc_now(), -5, :minute)

      assert FrozenWindow.extend_minutes(60, five_minutes_ago) in 65..66
    end

    test "leaves a live lookback alone" do
      assert FrozenWindow.extend_minutes(60, nil) == 60
    end
  end
end
