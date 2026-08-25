defmodule ReactiveProxy.Conformance.WaiversTest do
  @moduledoc """
  The waiver register is the one place a conformance case can be turned from a
  failure into a documented skip, so these pin the properties that make it
  trustworthy rather than merely present: every waiver carries real evidence,
  and no waiver is broader than its reason.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Conformance.Waivers

  describe "for_suite/1" do
    test "a suite with no waivers gets an empty map" do
      for suite <- ["autobahn-client", "http11probe-reverse", "http-garden-forward"] do
        assert Waivers.for_suite(suite) == %{}, "#{suite} must not waive anything"
      end
    end

    test "http2/5.1.2/1 is waived at BOTH doors" do
      # It is codec behaviour, identical at both doors — waiving one and not
      # the other would leave the same decision reported two different ways.
      for suite <- ["h2spec-reverse", "h2spec-forward"] do
        assert Map.has_key?(Waivers.for_suite(suite), "http2/5.1.2/1"),
               "#{suite} must waive http2/5.1.2/1"
      end
    end

    test "http2/3.5/2 is waived on the FORWARD suite ONLY" do
      # The reverse listener has ALPN and genuinely passes this case. Waiving
      # it there would blind the one door that can actually see it.
      assert Map.has_key?(Waivers.for_suite("h2spec-forward"), "http2/3.5/2")
      refute Map.has_key?(Waivers.for_suite("h2spec-reverse"), "http2/3.5/2")
    end

    test "COMP-METHOD-CONNECT is waived on the FORWARD probe suite ONLY" do
      # CONNECT is the forward port's whole purpose, so the 200 cannot change.
      # The reverse listener does not tunnel, answers 405, and PASSES the case
      # — waiving it there would hide a real regression in Host routing.
      assert Map.has_key?(
               Waivers.for_suite("http11probe-forward"),
               "compliance/COMP-METHOD-CONNECT"
             )

      assert Waivers.for_suite("http11probe-reverse") == %{}
    end

    test "Autobahn 6.1.2 is waived on the SERVER suite ONLY" do
      # The 1008 comes from the Bandit echo fixture behind the relay. The
      # client suite talks to Autobahn's own server — no Bandit in that path,
      # so a red 6.1.2 there would be ours.
      assert Map.has_key?(Waivers.for_suite("autobahn-server"), "6.1.2")
      refute Map.has_key?(Waivers.for_suite("autobahn-client"), "6.1.2")
    end

    test "cert_chain_of_trust is waived on the testssl INGRESS suite ONLY" do
      assert Map.has_key?(
               Waivers.for_suite("testssl-ingress"),
               "serverDefaults/cert_chain_of_trust"
             )

      # The reverse suite trusts a real CA and its chain check is the one that
      # proves the listener serves its intermediate — never blind it. (It has
      # its own waiver, N10, for a different case entirely.)
      refute Map.has_key?(
               Waivers.for_suite("testssl-reverse"),
               "serverDefaults/cert_chain_of_trust"
             )
    end

    test "waived ids carry the category prefix the probe report uses" do
      # Http11Probe case ids are `category/CASE-ID`; a bare `COMP-METHOD-CONNECT`
      # would silently match nothing and the waiver would look applied while the
      # case stayed red.
      for {suite, waivers} <- Waivers.all(),
          String.starts_with?(suite, "http11probe"),
          {case_id, _reason} <- waivers do
        assert case_id =~ ~r{^[a-z-]+/[A-Z0-9-]+$},
               "#{suite} #{case_id}: probe waivers must use the `category/CASE-ID` form"
      end
    end
  end

  describe "the reasons carry their evidence" do
    test "every waiver names its finding and is long enough to be an explanation" do
      for {suite, waivers} <- Waivers.all(), {case_id, reason} <- waivers do
        where = "#{suite} #{case_id}"

        assert reason =~ ~r/\b(N\d+|F\d+)\b/,
               "#{where}: a waiver must name its finding in CONFORMANCE_FINDINGS.md"

        assert String.length(reason) > 200,
               "#{where}: a one-line reason is not a reason — say what the tool sends and why we answer as we do"
      end
    end

    test "the MAX_CONCURRENT_STREAMS waiver records what stays open and what reopens it" do
      reason = Waivers.reason("h2spec-reverse", "http2/5.1.2/1")

      assert reason =~ "N5"
      assert reason =~ "REVISIT"
      assert reason =~ "2026-07-10"
      assert reason =~ "bypass"
      assert reason =~ "load run"
    end

    test "the zero-byte continuation waiver names the fixture and what reopens it" do
      reason = Waivers.reason("autobahn-server", "6.1.2")

      assert reason =~ "N9"
      assert reason =~ "Bandit"
      assert reason =~ "1008"
      assert reason =~ "REVISIT"
    end

    test "the invalid-preface waiver records the bytes h2spec actually sends" do
      reason = Waivers.reason("h2spec-forward", "http2/3.5/2")

      assert reason =~ "N7"
      assert reason =~ "INVALID CONNECTION PREFACE"
      assert reason =~ "captured"
    end
  end

  describe "reason/2" do
    test "returns nil for a case that is not waived" do
      refute Waivers.reason("h2spec-reverse", "http2/6.9/1")
      refute Waivers.reason("autobahn-client", "6.1.2")
    end
  end

  describe "the testssl KEM waiver" do
    test "FS_KEMs is waived on BOTH testssl suites" do
      # Unlike N8 (ingress-only, because the reverse suite's chain check is
      # real), this one is about the runtime's group list, which both
      # listeners share — and neither is visible to the probe.
      assert Map.has_key?(Waivers.for_suite("testssl-ingress"), "fs/FS_KEMs")
      assert Map.has_key?(Waivers.for_suite("testssl-reverse"), "fs/FS_KEMs")
    end

    test "the reason carries the measurement, not just the claim" do
      reason = Waivers.reason("testssl-ingress", "fs/FS_KEMs")

      assert reason =~ "N10"
      assert reason =~ "X25519MLKEM768"
      assert reason =~ "HelloRetryRequest"
      assert reason =~ "1210-byte", "the ServerHello sizes ARE the evidence"
      assert reason =~ "REVISIT"
    end

    test "the waived id carries the section prefix testssl report ids use" do
      # testssl case ids are `<section>/<id>`; a bare `FS_KEMs` would match
      # nothing and the case would stay red with the waiver looking applied.
      for suite <- ["testssl-ingress", "testssl-reverse"],
          {case_id, _} <- Waivers.for_suite(suite) do
        assert case_id =~ ~r{^[a-zA-Z]+/}, "#{suite} #{case_id}: needs the section prefix"
      end
    end
  end
end
