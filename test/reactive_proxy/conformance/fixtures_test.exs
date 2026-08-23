defmodule ReactiveProxy.Conformance.FixturesTest do
  @moduledoc """
  Reverse-site hostnames are globally unique and the conformance suites use
  fixed ones ("a", "http11probe"), so a run killed before its cleanup blocks
  every later run with a 409. `create_site/5` reclaims its own leftovers —
  these are the two predicates that decide whether a site is ours to delete.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Conformance.Fixtures

  defp site(name, hostnames), do: %{"attributes" => %{"name" => name, "hostnames" => hostnames}}

  describe "holds_hostname?/2" do
    test "matches when any hostname overlaps" do
      wanted = MapSet.new(["a", "b"])

      assert Fixtures.holds_hostname?(site("x", ["a"]), wanted)
      assert Fixtures.holds_hostname?(site("x", ["z", "b"]), wanted)
      refute Fixtures.holds_hostname?(site("x", ["z"]), wanted)
    end

    test "tolerates a site with no hostnames" do
      refute Fixtures.holds_hostname?(%{"attributes" => %{}}, MapSet.new(["a"]))
      refute Fixtures.holds_hostname?(site("x", nil), MapSet.new(["a"]))
    end
  end

  describe "conformance_site?/1" do
    test "only a site this suite named is ours to delete" do
      assert Fixtures.conformance_site?(site("conformance-http-garden-reverse-123", ["a"]))
      assert Fixtures.conformance_site?(site("conformance-http11probe-reverse-1", ["x"]))
    end

    test "an operator's site holding the same hostname is never reclaimed" do
      # The guard that keeps a self-healing cleanup from deleting real
      # traffic configuration that happens to use the hostname.
      refute Fixtures.conformance_site?(site("production-api", ["a"]))
      refute Fixtures.conformance_site?(site("my conformance site", ["a"]))
      refute Fixtures.conformance_site?(%{"attributes" => %{"hostnames" => ["a"]}})
    end
  end
end
