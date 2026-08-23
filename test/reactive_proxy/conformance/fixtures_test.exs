defmodule ReactiveProxy.Conformance.FixturesTest do
  @moduledoc """
  Reverse-site hostnames are globally unique and the conformance suites use
  fixed ones ("a", "http11probe"), so a run killed before its cleanup blocks
  every later run with a 409. `create_site/5` reclaims its own leftovers —
  this is the predicate that decides whether a site is ours to delete.

  It matches on the NAME this suite writes, not on the conflicting hostname:
  the JSON:API reports `hostnames` as `[]` for every reverse site, so a
  hostname match could never fire.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Conformance.Fixtures

  defp site(name), do: %{"attributes" => %{"name" => name}}

  describe "suite_site?/2" do
    test "a site this suite named is ours to delete" do
      assert Fixtures.suite_site?(
               site("conformance-http11probe-reverse-13762"),
               "http11probe-reverse"
             )

      assert Fixtures.suite_site?(
               site("conformance-http-garden-reverse-12611"),
               "http-garden-reverse"
             )
    end

    test "another suite's site is left alone" do
      # The forward and reverse variants share a tenant, and only one of them
      # is being unblocked.
      refute Fixtures.suite_site?(
               site("conformance-http11probe-forward-1"),
               "http11probe-reverse"
             )

      refute Fixtures.suite_site?(
               site("conformance-http-garden-reverse-1"),
               "http11probe-reverse"
             )
    end

    test "an operator's site is never reclaimed" do
      refute Fixtures.suite_site?(site("production-api"), "http11probe-reverse")

      refute Fixtures.suite_site?(
               site("my conformance-http11probe-reverse-1"),
               "http11probe-reverse"
             )

      refute Fixtures.suite_site?(%{"attributes" => %{}}, "http11probe-reverse")
    end
  end
end
