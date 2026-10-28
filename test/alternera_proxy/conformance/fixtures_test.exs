defmodule AlterneraProxy.Conformance.FixturesTest do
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

  alias AlterneraProxy.Conformance.Fixtures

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

  # An installation reserves the hostname its dashboard is served on: a
  # deployment with PHX_HOST=localhost refuses a site for `localhost`, one of
  # the names every suite registered, and no suite could run there.
  describe "reserved_hostname/1" do
    defp refusal(meta),
      do: %{"errors" => [%{"code" => "invalid_hostname", "meta" => meta}]}

    test "names the hostname the installation reserves" do
      assert Fixtures.reserved_hostname(
               refusal(%{"hostname" => "localhost", "reason" => "reserved"})
             ) == "localhost"
    end

    test "any other refusal is not a reserved name" do
      assert Fixtures.reserved_hostname(
               refusal(%{"hostname" => "*.com", "reason" => "wildcard_too_broad"})
             ) == nil

      assert Fixtures.reserved_hostname(%{"errors" => [%{"code" => "forbidden"}]}) == nil
      assert Fixtures.reserved_hostname("not json") == nil
    end
  end

  describe "interfering_tests/1" do
    defp test_record(name, type), do: %{"attributes" => %{"name" => name, "type" => type}}

    test "mocks and spies are reported" do
      records = [test_record("catch-all mock", "mock"), test_record("watcher", "spy")]

      assert Fixtures.interfering_tests(records) == records
    end

    # The trap this exists for: a probe with empty conditions reads like a
    # catch-all mock, but `Testing.TestMatcher` rejects `:probe` before
    # matching, so it can never answer a corpus request. A 2026-08-29 triage
    # blamed seven leftover probes for a garden run they could not have
    # touched.
    test "probes are not reported, however they look" do
      assert Fixtures.interfering_tests([
               test_record("Host Auth Probe 17730", "probe"),
               test_record("Host Auth Probe 18914", "probe")
             ]) == []
    end

    test "probes are filtered out of a mixed list" do
      mock = test_record("catch-all mock", "mock")

      assert Fixtures.interfering_tests([test_record("probe", "probe"), mock]) == [mock]
    end

    test "a record with no type is reported rather than assumed harmless" do
      record = %{"attributes" => %{"name" => "unknown"}}

      assert Fixtures.interfering_tests([record]) == [record]
    end

    test "nothing enabled is nothing to warn about" do
      assert Fixtures.interfering_tests([]) == []
    end
  end

  describe "steer_warnings/1" do
    # The 2026-08-29 http-garden-reverse failure: a killed bridge system test
    # left `outbound_protocol_preference: :http2` on the shared tenant, the
    # H1→H2 bridge auto-engaged for every request, and the door spoke h2c at
    # an HTTP/1.1-only echo. 0 / 53, every case `[poisoned]`.
    test "an H2 outbound preference is warned about" do
      assert [warning] = Fixtures.steer_warnings(%{"outbound_protocol_preference" => "http2"})
      assert warning =~ "bridges to h2c"
    end

    test "the tenant default is silent" do
      assert Fixtures.steer_warnings(%{
               "outbound_protocol_preference" => "http1",
               "allowed_outbound_protocols" => ["http1", "https1", "h2c", "h2"]
             }) == []
    end

    test "an allowed list with no H1 variant is warned about" do
      assert [warning] = Fixtures.steer_warnings(%{"allowed_outbound_protocols" => ["h2c", "h2"]})
      assert warning =~ "no H1 variant"
    end

    test "both problems are reported together" do
      assert length(
               Fixtures.steer_warnings(%{
                 "outbound_protocol_preference" => "h2c",
                 "allowed_outbound_protocols" => ["h2"]
               })
             ) == 2
    end

    # A tenant that never narrowed the list reads back as nil, which is the
    # resource default and allows H1.
    test "attributes the API did not return are not guessed at" do
      assert Fixtures.steer_warnings(%{}) == []
      assert Fixtures.steer_warnings(%{"allowed_outbound_protocols" => nil}) == []
    end
  end
end
