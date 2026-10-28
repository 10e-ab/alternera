defmodule AlterneraProxy.Conformance.Http11ProbeReportTest do
  @moduledoc """
  The parser, and the two judgements it does make.

  `test/fixtures/conformance/http11probe_reverse_sample.json` is a REAL
  run — the 2026-08-23 spike against the reverse listener with a strict
  Bandit origin, raw fields truncated — so the schema this module reads
  is frozen against the tool rather than described from its README.

  That run is also the evidence for `ProbeUpstream`: eleven of its
  passes were the ORIGIN answering `400`, and the `origin-refused` tag
  below is what makes such a run refuse to be recorded as a matrix.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Conformance.Http11ProbeReport, as: Report
  alias AlterneraProxy.Conformance.ProbeUpstream

  @sample "test/fixtures/conformance/http11probe_reverse_sample.json"

  defp result(overrides) do
    Map.merge(
      %{
        "id" => "SMUG-CHUNK-NEGATIVE",
        "description" => "Negative chunk size",
        "category" => "Smuggling",
        "rfcReference" => "RFC 9112 §7.1",
        "scored" => true,
        "rfcLevel" => "Must",
        "expected" => "400 or close",
        "verdict" => "Fail",
        "statusCode" => 502,
        "connectionState" => "ClosedByServer",
        "durationMs" => 12.5,
        # A case that answered SOMETHING is the normal shape; tests about
        # silence pass an explicit nil.
        "rawResponse" => proxy_response(502)
      },
      overrides
    )
  end

  defp parse_one(overrides) do
    {:ok, [kase]} = Report.parse(%{"results" => [result(overrides)]})
    kase
  end

  defp origin_response(status \\ 200) do
    "HTTP/1.1 #{status} OK\r\nServer: #{ProbeUpstream.server_header()}\r\n" <>
      "Content-Length: 2\r\n\r\nOK"
  end

  defp proxy_response(status \\ 400) do
    "HTTP/1.1 #{status} Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
  end

  describe "ids and sections" do
    test "an id is prefixed with its category so it groups and sorts" do
      kase = parse_one(%{"id" => "SMUG-CHUNK-NEGATIVE", "category" => "Smuggling"})

      assert kase.id == "smuggling/SMUG-CHUNK-NEGATIVE"
      assert kase.section == "smuggling"
      # The whole reason for the prefix: bare ids are `-`-joined, and
      # `case_section/1` would return "" for every one of them.
      assert AlterneraProxy.Conformance.case_section(kase.id) == "smuggling"
    end

    test "a camel-cased category becomes a kebab-cased section" do
      assert Report.section("MalformedInput") == "malformed-input"
      assert Report.section("Compliance") == "compliance"
      assert Report.section("WebSockets") == "web-sockets"
      assert Report.section("ResourceLimits") == "resource-limits"
      assert Report.section(nil) == "other"
    end

    test "a dotted RFC id still sections on the category" do
      kase = parse_one(%{"id" => "RFC9112-5.1-OBS-FOLD", "category" => "Compliance"})

      assert kase.id == "compliance/RFC9112-5.1-OBS-FOLD"
      assert AlterneraProxy.Conformance.case_section(kase.id) == "compliance"
    end

    test "the description becomes the title, and a missing one falls back to the id" do
      assert parse_one(%{"description" => "Negative chunk size"}).title == "Negative chunk size"
      assert parse_one(%{"description" => nil}).title == "SMUG-CHUNK-NEGATIVE"
    end
  end

  describe "the five verdicts map onto four statuses" do
    test "scored Pass and Fail map straight through" do
      assert parse_one(%{"verdict" => "Pass"}).status == :pass
      assert parse_one(%{"verdict" => "Fail"}).status == :fail
    end

    test "a scored Warn passes and says so" do
      # The RFC allows both the strict and the lenient behaviour, so a
      # Warn is not a defect — but it is not a clean pass either, and the
      # tag is what keeps it visible in the tally.
      kase = parse_one(%{"verdict" => "Warn"})

      assert kase.status == :pass
      assert "warn" in kase.tags
    end

    test "an unscored case skips, whatever the tool called it" do
      for verdict <- ~w(Pass Fail Warn) do
        kase = parse_one(%{"scored" => false, "verdict" => verdict})

        assert kase.status == :skip
        assert "unscored" in kase.tags
        # The verdict is kept, because the unscored cases are where a
        # behaviour change shows up before anyone scores it.
        assert "verdict-#{String.downcase(verdict)}" in kase.tags
      end
    end

    test "Skip skips and Error errors" do
      assert parse_one(%{"verdict" => "Skip"}).status == :skip

      errored = parse_one(%{"verdict" => "Error", "error" => "connection refused"})
      assert errored.status == :error
      assert "probe-error" in errored.tags
      assert errored.detail =~ "connection refused"
    end
  end

  describe "who answered" do
    test "the origin's stamp makes a case forwarded" do
      kase = parse_one(%{"rawResponse" => origin_response()})

      assert "forwarded" in kase.tags
      refute "refused" in kase.tags
    end

    test "a response without the stamp came from the proxy" do
      kase = parse_one(%{"rawResponse" => proxy_response()})

      assert "refused" in kase.tags
    end

    test "no response at all is silent" do
      assert "silent" in parse_one(%{"rawResponse" => nil}).tags
      assert "silent" in parse_one(%{"rawResponse" => ""}).tags
    end

    test "a sequence answered by both ends is mixed, not forwarded" do
      raw = "── step 1 ──\n" <> origin_response() <> "\n── step 2 ──\n" <> proxy_response()

      kase = parse_one(%{"rawResponse" => raw})
      assert "mixed" in kase.tags
      refute "forwarded" in kase.tags
    end

    test "a sequence answered only by the origin is forwarded" do
      raw = "── step 1 ──\n" <> origin_response() <> "\n── step 2 ──\n" <> origin_response()

      assert "forwarded" in parse_one(%{"rawResponse" => raw}).tags
    end

    test "the stamp is matched case-insensitively" do
      # The proxy preserves header case, but nothing in the contract says
      # a future hop will.
      raw = String.replace(origin_response(), "Server:", "server:")

      assert "forwarded" in parse_one(%{"rawResponse" => raw}).tags
    end
  end

  describe "shape tags" do
    test "a timed-out case is a hang" do
      kase =
        parse_one(%{"connectionState" => "TimedOut", "statusCode" => nil, "rawResponse" => nil})

      assert "hang" in kase.tags
    end

    test "a multi-step case is tagged from its rendered request" do
      kase = parse_one(%{"rawRequest" => "── Poison POST ──\nPOST / HTTP/1.1\r\n\r\n"})

      assert "sequence" in kase.tags
    end

    test "an origin that refuses is tagged, because it must never happen" do
      kase = parse_one(%{"rawResponse" => origin_response(400), "statusCode" => 400})

      assert "origin-refused" in kase.tags
    end

    test "a PROXY refusal after an origin 200 is not the origin refusing" do
      # `SMUG-GET-CL-PREFIX-DESYNC`, measured 2026-08-23: the origin
      # answered the first request 200 and the proxy refused the smuggled
      # follow-up with 400. The case's single `statusCode` is that 400,
      # so pairing it with "some response was stamped" called a correct
      # proxy refusal a fixture defect — and failed the whole run.
      raw =
        "── GET with CL body ──\n" <>
          origin_response(200) <> "\n── follow-up ──\n" <> proxy_response(400)

      kase = parse_one(%{"rawResponse" => raw, "statusCode" => 400, "verdict" => "Pass"})

      refute "origin-refused" in kase.tags
      assert "mixed" in kase.tags
      assert Report.validity_problems([kase]) == []
    end

    test "responses/1 splits an exchange and attributes each status" do
      raw = origin_response(200) <> proxy_response(400)

      assert Report.responses(raw) == [{200, true, true}, {400, false, true}]
      assert Report.responses(nil) == []
      assert Report.responses("no status line here") == []
    end

    test "responses/1 is not fooled by a request echoed in a body" do
      # The `/echo` and POST routes hand smuggled requests back verbatim,
      # so a body can contain `GET / HTTP/1.1` — but never a line that
      # STARTS with `HTTP/`, because the origin never echoes a response.
      raw =
        "HTTP/1.1 200 OK\r\nServer: #{ProbeUpstream.server_header()}\r\n" <>
          "Content-Length: 40\r\n\r\nGET / HTTP/1.1\r\nHost: probe\r\n\r\n"

      assert Report.responses(raw) == [{200, true, true}]
    end

    test "an origin that could not frame the request says so, and the pass is tagged" do
      # `SMUG-CHUNK-INVALID-SIZE-DESYNC`, measured 2026-08-23: the proxy
      # accepted a `+0` chunk size and carried on, the origin could not
      # frame it and closed, and the tool credits the close as a PASS.
      # The tag is what keeps that pass from being read as ours.
      raw =
        "HTTP/1.1 200 OK\r\nServer: #{ProbeUpstream.server_header()}\r\n" <>
          "#{ProbeUpstream.framing_header()}: uncertain\r\nContent-Length: 0\r\n\r\n"

      kase = parse_one(%{"rawResponse" => raw, "statusCode" => 200, "verdict" => "Pass"})

      assert kase.status == :pass
      assert "origin-unframed" in kase.tags
      assert Report.responses(raw) == [{200, true, false}]
      assert Report.observations([kase])["origin_unframed"] == [kase.id]
    end

    test "a 2xx from the origin is the normal case and is not tagged" do
      kase = parse_one(%{"rawResponse" => origin_response(200), "statusCode" => 200})

      refute "origin-refused" in kase.tags
    end
  end

  describe "detail" do
    test "carries the level, the expectation, what happened and both raw sides" do
      kase =
        parse_one(%{
          "rawRequest" => "POST / HTTP/1.1\r\nHost: probe\r\n\r\n-1\r\nhello\r\n",
          "rawResponse" => proxy_response(502),
          "behavioralNote" => "Empty body"
        })

      assert kase.detail =~ "MUST"
      assert kase.detail =~ "RFC 9112 §7.1"
      assert kase.detail =~ "expected: 400 or close"
      assert kase.detail =~ "got: 502 ClosedByServer"
      assert kase.detail =~ "note Empty body"
      # Control bytes are the measurement; a detail that printed real
      # newlines would hide the very bytes under test.
      assert kase.detail =~ ~S(POST / HTTP/1.1\r\nHost: probe\r\n\r\n-1\r\nhello\r\n)
    end

    test "escape/1 renders every control byte visibly and truncates" do
      assert Report.escape("a\r\nb\tc\0d") == ~S(a\r\nb\tc\x00d)
      assert Report.escape("back\\slash") == ~S(back\\slash)
      assert Report.escape(nil) == nil

      long = Report.escape(String.duplicate("x", 600))
      assert String.ends_with?(long, " …")
    end

    test "a NotApplicable level is left out rather than shouted" do
      refute parse_one(%{"rfcLevel" => "NotApplicable"}).detail =~ "NOTAPPLICABLE"
    end
  end

  describe "durations" do
    test "the tool's float milliseconds become integers" do
      assert parse_one(%{"durationMs" => 12.5}).duration_ms == 13
      assert parse_one(%{"durationMs" => 7}).duration_ms == 7
      assert parse_one(%{"durationMs" => nil}).duration_ms == nil
    end
  end

  describe "run validity" do
    test "a clean run has nothing to say" do
      assert Report.validity_problems([parse_one(%{"verdict" => "Pass"})]) == []
    end

    test "a handful of probe errors is tolerated, a collapse is not" do
      errors = fn n ->
        for i <- 1..n, do: parse_one(%{"id" => "E#{i}", "verdict" => "Error"})
      end

      assert Report.validity_problems(errors.(5)) == []

      assert [problem] = Report.validity_problems(errors.(6))
      assert problem =~ "6 case(s) could not be executed"
      assert problem =~ "stopped accepting"
    end

    test "a target that went silent makes the run unbelievable" do
      # The trap this catches: on this corpus "closed without a response"
      # is a correct refusal, so a target that STOPS answering scores
      # higher than a working one. Measured 2026-08-23 — a run taken
      # while the target was recompiling returned 129/30 against a true
      # 121/38, with 95 silent cases instead of 10.
      silent = fn n ->
        for i <- 1..n,
            do: parse_one(%{"id" => "S#{i}", "rawResponse" => nil, "verdict" => "Pass"})
      end

      answered = fn n ->
        for i <- 1..n,
            do:
              parse_one(%{
                "id" => "A#{i}",
                "rawResponse" => origin_response(),
                "verdict" => "Pass"
              })
      end

      # A healthy run is about 5% silent.
      assert Report.validity_problems(silent.(10) ++ answered.(190)) == []

      assert [problem] = Report.validity_problems(silent.(95) ++ answered.(105))
      assert problem =~ "95 of 200 executed case(s) got no response at all"
      assert problem =~ "HIGHER"
    end

    test "a narrow selection of genuinely silent cases is not refused" do
      # `--cases "SMUG-CHUNK-EXT-LF SMUG-CHUNK-LF-TRAILER"` is 100%
      # silent by nature; the gate must not fire on the very runs used to
      # investigate a hang.
      hangs =
        for i <- 1..3,
            do:
              parse_one(%{
                "id" => "H#{i}",
                "rawResponse" => nil,
                "connectionState" => "TimedOut",
                "verdict" => "Fail"
              })

      assert Report.validity_problems(hangs) == []
    end

    test "skipped cases are not counted against the silent share" do
      # An `--cases` run executes a handful and skips 200+; counting those
      # as answered-or-silent would make every subset run look broken.
      skipped =
        for i <- 1..200,
            do: parse_one(%{"id" => "K#{i}", "scored" => false, "rawResponse" => nil})

      executed = [parse_one(%{"rawResponse" => origin_response(), "verdict" => "Pass"})]

      assert Report.validity_problems(skipped ++ executed) == []
    end

    test "an origin that refused makes the run unbelievable" do
      cases = [parse_one(%{"rawResponse" => origin_response(400), "statusCode" => 400})]

      assert [problem] = Report.validity_problems(cases)
      assert problem =~ "the origin answered 1 case(s) with a 4xx/5xx"
      assert problem =~ "grades the fixture, not the proxy"
    end
  end

  describe "against the real spike report" do
    setup do
      {:ok, cases} = Report.parse(File.read!(@sample))
      document = Jason.decode!(File.read!(@sample))
      %{cases: cases, document: document}
    end

    test "every case parses and nothing is dropped", %{cases: cases, document: document} do
      assert length(cases) == document["summary"]["total"]
      assert length(cases) == 213
    end

    test "passed equals the tool's own score, so the grid is comparable", %{
      cases: cases,
      document: document
    } do
      summary = Report.summary(cases)

      # The tool prints `Score: 131/159`, counting Warn as neither. Warn
      # folds into pass HERE, so the two numbers differ by exactly the
      # warnings — and `passed - warn` is what compares to the grid.
      warns = Enum.count(cases, &("warn" in &1.tags))

      assert summary.passed - warns == document["summary"]["passed"]
      assert summary.failed == document["summary"]["failed"]
      assert warns == document["summary"]["warnings"]
      assert summary.skipped == document["summary"]["scored"] |> then(&(213 - &1))
    end

    # This is the spike's central finding, frozen. Eleven scored passes in
    # this file are the ORIGIN's own `400`, forwarded — and because that
    # origin (a Bandit plug) carried no agreed stamp, the report cannot
    # tell them from the proxy refusing: all eleven come back `refused`.
    #
    # That indistinguishability is the whole reason `ProbeUpstream`
    # stamps every response and never answers 4xx. The eleven are
    # identified here by Bandit's own lowercase `connection: close`
    # style, which is a fact about the artifact, not something the report
    # could ever key on.
    @masked_by_a_strict_origin [
      "compliance/COMP-ASTERISK-WITH-GET",
      "compliance/COMP-HOST-WITH-PATH",
      "compliance/RFC9112-2.3-INVALID-VERSION",
      "compliance/RFC9112-5.1-OBS-FOLD",
      "compliance/RFC9112-6.1-CL-PLUS-SIGN",
      "malformed-input/MAL-NUL-IN-HEADER-VALUE",
      "smuggling/SMUG-BARE-CR-HEADER-VALUE",
      "smuggling/SMUG-CHUNK-LEADING-SP",
      "smuggling/SMUG-CHUNK-SIZE-TRAILING-OWS",
      "smuggling/SMUG-CL-NEGATIVE-ZERO",
      "smuggling/SMUG-MULTIPLE-HOST-COMMA"
    ]

    test "an unstamped origin's refusals are credited to the proxy", %{cases: cases} do
      index = Map.new(cases, &{&1.id, &1})

      for id <- @masked_by_a_strict_origin do
        kase = Map.fetch!(index, id)

        assert kase.status == :pass, "#{id} should be a (false) pass in this artifact"
        assert "refused" in kase.tags, "#{id} is the origin's 400, attributed to the proxy"
      end

      assert length(@masked_by_a_strict_origin) == 11
    end

    test "an unstamped origin trips no validity problem, which is the point", %{cases: cases} do
      # Nothing in the data marks these eleven, so the guard cannot fire:
      # only an origin that IDENTIFIES itself makes the run checkable.
      assert Report.validity_problems(cases) == []
    end

    test "observations tally the categories the tool reports", %{
      cases: cases,
      document: document
    } do
      observations = Report.observations(cases, document)

      assert observations["categories"]["smuggling"]["total"] == 87
      assert observations["categories"]["compliance"]["total"] == 69
      assert observations["categories"]["malformed-input"]["total"] == 26
      assert observations["categories"]["web-sockets"]["total"] == 5
      assert observations["probe_summary"] == document["summary"]
      assert observations["grid"] == nil

      answered = observations["answered_by"]

      assert answered["forwarded"] + answered["refused"] + answered["mixed"] +
               answered["silent"] == 213

      assert answered["silent"] > 0
    end

    test "the hangs and the failing sequences are named", %{cases: cases, document: document} do
      observations = Report.observations(cases, document)

      assert "smuggling/SMUG-CHUNK-EXT-LF" in observations["hangs"]
      assert "smuggling/SMUG-CHUNK-LF-TRAILER" in observations["hangs"]

      # The desync the spike found: a `+0` chunk size, then a second
      # request on the same connection, answered.
      assert "smuggling/SMUG-CHUNK-INVALID-SIZE-DESYNC" in observations["sequences"]["failed"]
      assert observations["sequences"]["total"] > 0
    end

    test "cases come back in section order", %{cases: cases} do
      sections = cases |> Enum.map(& &1.section) |> Enum.dedup()

      # Contiguous: a section must not appear twice, or the matrix's
      # grouping is meaningless.
      assert sections == Enum.uniq(sections)
    end
  end

  describe "annotate_with_reverse/3" do
    defp reverse_report(cases), do: %{"cases" => cases, "started_at" => "2026-08-23T00:00:00Z"}

    test "a case with the same status and the same answering end is not tagged" do
      cases = [parse_one(%{"verdict" => "Fail", "rawResponse" => proxy_response()})]

      reverse =
        reverse_report([
          %{"id" => "smuggling/SMUG-CHUNK-NEGATIVE", "status" => "fail", "tags" => ["refused"]}
        ])

      assert {[kase], info} = Report.annotate_with_reverse(cases, reverse, "some/path.json")
      refute "differs-from-reverse" in kase.tags
      assert info["differing"] == []
      assert info["compared"] == 1
      assert info["report"] == "some/path.json"
    end

    test "the same red for a different reason IS a difference" do
      # Both doors fail the case, but one forwarded the bytes and the
      # other refused them. At the two front doors that is the entire
      # measurement, and comparing statuses alone would hide it.
      cases = [parse_one(%{"verdict" => "Fail", "rawResponse" => origin_response(200)})]

      reverse =
        reverse_report([
          %{"id" => "smuggling/SMUG-CHUNK-NEGATIVE", "status" => "fail", "tags" => ["refused"]}
        ])

      assert {[kase], info} = Report.annotate_with_reverse(cases, reverse)
      assert "differs-from-reverse" in kase.tags
      assert hd(kase.tags) == "differs-from-reverse"
      assert kase.detail =~ "reverse listener: fail refused"
      assert info["differing"] == ["smuggling/SMUG-CHUNK-NEGATIVE"]
    end

    test "a differing status is a difference" do
      cases = [parse_one(%{"verdict" => "Pass", "rawResponse" => proxy_response()})]

      reverse =
        reverse_report([
          %{"id" => "smuggling/SMUG-CHUNK-NEGATIVE", "status" => "fail", "tags" => ["refused"]}
        ])

      assert {[kase], _} = Report.annotate_with_reverse(cases, reverse)
      assert "differs-from-reverse" in kase.tags
    end

    test "a case the baseline never ran is left alone" do
      cases = [parse_one(%{})]

      assert {[kase], info} = Report.annotate_with_reverse(cases, reverse_report([]))
      refute "differs-from-reverse" in kase.tags
      assert info["compared"] == 0
    end
  end

  describe "decode/1" do
    # The runner reads one file and hands the same value to `parse/1` and
    # to `observations/3`; passing the raw JSON to the latter raised a
    # BadMapError AFTER a 90-second run had completed. Both now take
    # either.
    test "takes a map or a string, and observations does too" do
      json = File.read!(@sample)

      assert {:ok, %{"summary" => _}} = Report.decode(json)
      assert {:ok, document} = Report.decode(json)
      assert Report.decode(document) == {:ok, document}

      {:ok, cases} = Report.parse(json)
      assert Report.observations(cases, json) == Report.observations(cases, document)
    end

    test "says what is wrong rather than raising" do
      assert {:error, message} = Report.decode("nope")
      assert message =~ "not valid JSON"
      assert {:error, message} = Report.decode("[1,2]")
      assert message =~ "not an object"
    end
  end

  describe "malformed input" do
    test "a non-JSON document is a message, not a crash" do
      assert {:error, message} = Report.parse("not json")
      assert message =~ "not valid JSON"
    end

    test "a document without results says so" do
      assert Report.parse(%{"summary" => %{}}) ==
               {:error, ~s(probe results have no "results" list)}

      assert {:error, message} = Report.parse([1, 2])
      assert message =~ "not an object"
    end
  end
end
