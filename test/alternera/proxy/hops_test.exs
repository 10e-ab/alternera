defmodule Alternera.Proxy.HopsTest do
  @moduledoc "The round count a reverse site's request carries upstream (F14)."
  use ExUnit.Case, async: true

  alias Alternera.Proxy.ControlHeaders
  alias Alternera.Proxy.Hops

  test "a head without the header, or with no number in it, is a first round" do
    assert Hops.inbound([]) == 0
    assert Hops.inbound([{"host", "a"}]) == 0
    assert Hops.inbound([{"alternera-hops", "x"}]) == 0
    assert Hops.inbound([{"alternera-hops", "-3"}]) == 0
    assert Hops.inbound(nil) == 0
  end

  test "several lines count as their largest number, any case of the name" do
    assert Hops.inbound([{"alternera-hops", "2"}, {"Alternera-Hops", " 5 "}]) == 5
    assert Hops.inbound([{"alternera-hops", "99999999999"}]) == Hops.limit()
  end

  test "a header-sized run of digits is the limit, read without building the number" do
    assert Hops.inbound([{"alternera-hops", String.duplicate("9", 60_000)}]) == Hops.limit()
    assert Hops.inbound([{"alternera-hops", "007"}]) == 7
    assert Hops.inbound([{"alternera-hops", "1 2"}]) == 0
  end

  test "the limit refuses; the proxy writes the count plus one" do
    refute Hops.loop?(Hops.limit() - 1)
    assert Hops.loop?(Hops.limit())
    assert Hops.outbound(0) == "1"
    assert Hops.outbound(3) == "4"

    assert Hops.put([{":path", "/"}, {"alternera-hops", "0"}, {"a", "b"}], 2) ==
             [{":path", "/"}, {"a", "b"}, {"alternera-hops", "3"}]
  end

  test "is one of the proxy's own headers, not a client's control header" do
    assert Hops.header() in ControlHeaders.own()
    refute ControlHeaders.control?("Alternera-Hops")
  end
end
