defmodule AlterneraProxy.Conformance.HttpGardenReportTest do
  @moduledoc """
  The verdict rule, which is the only place this suite can be wrong in a
  way nobody notices.

  The regression that matters most is `both sides parse to []` — measured
  on 2026-08-22, it made "we forwarded a `+5` chunk-size verbatim" and
  "haproxy answered 400" score as agreement. `refused vs unparseable is
  not agreement` is that case, frozen.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Conformance.HttpGardenReport, as: Report

  @us "alternera_proxy"
  @refs ~w(haproxy nginx_proxy pound)

  defp entry(kind, opts \\ []) do
    %{
      "kind" => kind,
      "error" => Keyword.get(opts, :error),
      "raw" => Base.encode64(Keyword.get(opts, :raw, "GET / HTTP/1.1\r\nHost: a\r\n\r\n")),
      "parsed_count" => Keyword.get(opts, :parsed_count, 1),
      "valid" => Keyword.get(opts, :valid, true)
    }
  end

  defp doc(servers, opts \\ []) do
    %{
      "us" => @us,
      "refs" => @refs,
      "garden_sha" => "b417e806",
      "quirks" => Keyword.get(opts, :quirks, %{}),
      "cases" => [
        %{
          "id" => Keyword.get(opts, :id, "trophy/09-comma-chunked"),
          "title" => "a title",
          "servers" => servers,
          "pairwise" => Keyword.get(opts, :pairwise, %{}),
          "canary" => Keyword.get(opts, :canary, %{})
        }
      ]
    }
  end

  defp one(document) do
    {:ok, [kase]} = Report.parse(document)
    kase
  end

  describe "the hole the spike found" do
    test "refused vs unparseable is NOT agreement" do
      # Both sides parse to zero requests, so the garden's own
      # categorize_discrepancy returns OK for this pair. It is not OK: we
      # put bytes on the upstream leg that nothing can parse, while every
      # reference refused the request outright.
      kase =
        one(
          doc(
            %{
              @us =>
                entry("unparseable",
                  raw: "POST / HTTP/1.1\r\n\r\n+5\r\nhello\r\n",
                  parsed_count: 0
                ),
              "haproxy" =>
                entry("refused", raw: "HTTP/1.1 400 Bad request\r\n\r\n", parsed_count: 0),
              "nginx_proxy" =>
                entry("refused", raw: "HTTP/1.1 400 Bad Request\r\n\r\n", parsed_count: 0),
              "pound" =>
                entry("refused", raw: "HTTP/1.1 400 Bad Request\r\n\r\n", parsed_count: 0)
            },
            pairwise: %{
              "#{@us}|haproxy" => "OK",
              "#{@us}|nginx_proxy" => "OK",
              "#{@us}|pound" => "OK"
            }
          )
        )

      assert kase.status == :fail
      assert "unparseable" in kase.tags
      assert kase.detail =~ "cannot read as an HTTP request stream"
    end

    test "unparseable is not a finding when a reference did the same" do
      kase =
        one(
          doc(%{
            @us => entry("unparseable", raw: "X", parsed_count: 0),
            "haproxy" => entry("unparseable", raw: "X", parsed_count: 0),
            "nginx_proxy" => entry("unparseable", raw: "X", parsed_count: 0),
            "pound" => entry("unparseable", raw: "X", parsed_count: 0)
          })
        )

      assert kase.status == :pass
    end

    test "two unparseable results that emitted DIFFERENT bytes do not cluster" do
      kase =
        one(
          doc(%{
            @us => entry("unparseable", raw: "OURS", parsed_count: 0),
            "haproxy" => entry("unparseable", raw: "THEIRS", parsed_count: 0),
            "nginx_proxy" => entry("unparseable", raw: "THEIRS", parsed_count: 0),
            "pound" => entry("unparseable", raw: "THEIRS", parsed_count: 0)
          })
        )

      assert kase.status == :fail
      assert "alone" in kase.tags
    end
  end

  describe "the largest-cluster rule" do
    test "everyone refusing is a pass" do
      kase =
        one(
          doc(%{
            @us => entry("refused", parsed_count: 0),
            "haproxy" => entry("refused", parsed_count: 0),
            "nginx_proxy" => entry("refused", parsed_count: 0),
            "pound" => entry("refused", parsed_count: 0)
          })
        )

      assert kase.status == :pass
      assert kase.tags == []
    end

    test "refusing WITH the strict references while lenient ones forward is a pass" do
      # This is the case that a naive "any reference disagrees" rule gets
      # wrong. Siding with haproxy must never be a finding.
      kase =
        one(
          doc(
            %{
              @us => entry("refused", parsed_count: 0),
              "haproxy" => entry("refused", parsed_count: 0),
              "nginx_proxy" => entry("forwarded"),
              "pound" => entry("forwarded")
            },
            pairwise: %{"nginx_proxy|pound" => "REQUEST_DISCREPANCY"}
          )
        )

      assert kase.status == :pass
    end

    test "the direction we are alone in is distinguished, because triage differs" do
      lenient =
        one(
          doc(%{
            @us => entry("forwarded"),
            "haproxy" => entry("refused", parsed_count: 0),
            "nginx_proxy" => entry("refused", parsed_count: 0),
            "pound" => entry("refused", parsed_count: 0)
          })
        )

      # We forwarded what everyone refused: the smuggling shape.
      assert lenient.status == :fail
      assert "alone-lenient" in lenient.tags

      strict =
        one(
          doc(
            %{
              @us => entry("refused", parsed_count: 0),
              "haproxy" => entry("forwarded"),
              "nginx_proxy" => entry("forwarded"),
              "pound" => entry("forwarded")
            },
            pairwise: %{
              "haproxy|nginx_proxy" => "OK",
              "haproxy|pound" => "OK",
              "nginx_proxy|pound" => "OK"
            }
          )
        )

      # We refused what everyone forwarded: an interop difference.
      assert strict.status == :fail
      assert "alone-strict" in strict.tags
    end

    test "being alone among forwarders is plain [alone], neither direction" do
      kase =
        one(
          doc(
            %{
              @us => entry("forwarded", raw: "GET /ours HTTP/1.1\r\n\r\n"),
              "haproxy" => entry("forwarded"),
              "nginx_proxy" => entry("forwarded"),
              "pound" => entry("refused", parsed_count: 0)
            },
            pairwise: %{
              "#{@us}|haproxy" => "REQUEST_DISCREPANCY",
              "#{@us}|nginx_proxy" => "REQUEST_DISCREPANCY",
              "haproxy|nginx_proxy" => "OK"
            }
          )
        )

      assert kase.status == :fail
      assert "alone" in kase.tags
      refute "alone-lenient" in kase.tags
      refute "alone-strict" in kase.tags
    end

    test "forwarding alone while every reference refuses is a fail" do
      kase =
        one(
          doc(%{
            @us => entry("forwarded"),
            "haproxy" => entry("refused", parsed_count: 0),
            "nginx_proxy" => entry("refused", parsed_count: 0),
            "pound" => entry("refused", parsed_count: 0)
          })
        )

      assert kase.status == :fail
      assert "alone-lenient" in kase.tags
      assert kase.detail =~ "every other proxy did something else"
    end

    test "a minority cluster of two is [minority], not [alone]" do
      kase =
        one(
          doc(
            %{
              @us => entry("forwarded"),
              "haproxy" => entry("forwarded"),
              "nginx_proxy" => entry("refused", parsed_count: 0),
              "pound" => entry("refused", parsed_count: 0)
            },
            # us+haproxy agree (2), nginx+pound refuse (2) -> tie, so make
            # it a real minority by adding a third refuser via pairwise
            # disagreement instead.
            pairwise: %{"#{@us}|haproxy" => "REQUEST_DISCREPANCY"}
          )
        )

      # us alone (1), haproxy alone (1), refused (2) -> we are below the max
      assert kase.status == :fail
      assert "alone" in kase.tags
    end

    test "a tie for largest counts as a pass, annotated" do
      kase =
        one(
          doc(
            %{
              @us => entry("forwarded"),
              "haproxy" => entry("forwarded"),
              "nginx_proxy" => entry("refused", parsed_count: 0),
              "pound" => entry("refused", parsed_count: 0)
            },
            pairwise: %{"#{@us}|haproxy" => "OK"}
          )
        )

      assert kase.status == :pass
      assert "tied" in kase.tags
      assert "lenient" in kase.tags
    end

    test "RESPONSE_DISCREPANCY counts as agreement, as it does upstream" do
      kase =
        one(
          doc(
            %{
              @us => entry("forwarded"),
              "haproxy" => entry("forwarded"),
              "nginx_proxy" => entry("forwarded"),
              "pound" => entry("forwarded")
            },
            pairwise: %{
              "#{@us}|haproxy" => "RESPONSE_DISCREPANCY",
              "#{@us}|nginx_proxy" => "OK",
              "#{@us}|pound" => "OK"
            }
          )
        )

      assert kase.status == :pass
    end

    test "[lenient] annotates a pass where we forwarded and someone refused" do
      kase =
        one(
          doc(
            %{
              @us => entry("forwarded"),
              "haproxy" => entry("forwarded"),
              "nginx_proxy" => entry("forwarded"),
              "pound" => entry("refused", parsed_count: 0)
            },
            pairwise: %{"#{@us}|haproxy" => "OK", "#{@us}|nginx_proxy" => "OK"}
          )
        )

      assert kase.status == :pass
      assert "lenient" in kase.tags
      refute "tied" in kase.tags
    end
  end

  describe "overrides" do
    test "an invalid emitted request fails regardless of the cluster" do
      kase =
        one(
          doc(
            %{
              @us => entry("forwarded", valid: false),
              "haproxy" => entry("forwarded"),
              "nginx_proxy" => entry("forwarded"),
              "pound" => entry("forwarded")
            },
            pairwise: %{
              "#{@us}|haproxy" => "OK",
              "#{@us}|nginx_proxy" => "OK",
              "#{@us}|pound" => "OK"
            }
          )
        )

      assert kase.status == :fail
      assert "invalid" in kase.tags
    end

    test "a failed canary poisons the case even when everyone agreed" do
      kase =
        one(
          doc(
            %{
              @us => entry("refused", parsed_count: 0),
              "haproxy" => entry("refused", parsed_count: 0),
              "nginx_proxy" => entry("refused", parsed_count: 0),
              "pound" => entry("refused", parsed_count: 0)
            },
            canary: %{@us => false, "haproxy" => true}
          )
        )

      assert kase.status == :fail
      assert "poisoned" in kase.tags
      assert kase.detail =~ "broken state"
    end

    test "poisoning outranks invalidity, because state outlives the case" do
      kase =
        one(
          doc(
            %{
              @us => entry("forwarded", valid: false),
              "haproxy" => entry("refused", parsed_count: 0),
              "nginx_proxy" => entry("refused", parsed_count: 0),
              "pound" => entry("refused", parsed_count: 0)
            },
            canary: %{@us => false}
          )
        )

      assert kase.status == :fail
      assert "poisoned" in kase.tags
    end

    test "an unreachable reference skips the case rather than blaming us" do
      kase =
        one(
          doc(%{
            @us => entry("forwarded"),
            "haproxy" => entry("error", error: "ConnectionRefusedError", parsed_count: 0),
            "nginx_proxy" => entry("refused", parsed_count: 0),
            "pound" => entry("refused", parsed_count: 0)
          })
        )

      assert kase.status == :skip
      assert kase.detail =~ "haproxy"
      assert kase.detail =~ "not compared"
    end

    test "a poisoned canary outranks an unreachable reference" do
      # The reference being down invalidates the COMPARISON. It does not
      # make our connection un-poisoned.
      kase =
        one(
          doc(
            %{
              @us => entry("forwarded"),
              "haproxy" => entry("error", error: "ConnectionRefusedError", parsed_count: 0),
              "nginx_proxy" => entry("refused", parsed_count: 0),
              "pound" => entry("refused", parsed_count: 0)
            },
            canary: %{@us => false}
          )
        )

      assert kase.status == :fail
      assert "poisoned" in kase.tags
    end

    test "OUR being unreachable is a failure, not a skip" do
      kase =
        one(
          doc(%{
            @us => entry("error", error: "ConnectionRefusedError", parsed_count: 0),
            "haproxy" => entry("refused", parsed_count: 0),
            "nginx_proxy" => entry("refused", parsed_count: 0),
            "pound" => entry("refused", parsed_count: 0)
          })
        )

      assert kase.status == :fail
      assert "transport" in kase.tags
    end
  end

  describe "detail" do
    test "carries the raw bytes every proxy emitted, decoded" do
      kase =
        one(
          doc(%{
            @us => entry("forwarded", raw: "GET /ours HTTP/1.1\r\n\r\n"),
            "haproxy" =>
              entry("refused", raw: "HTTP/1.1 400 Bad request\r\n\r\n", parsed_count: 0),
            "nginx_proxy" => entry("refused", raw: "HTTP/1.1 400 nginx\r\n\r\n", parsed_count: 0),
            "pound" => entry("refused", raw: "HTTP/1.1 400 pound\r\n\r\n", parsed_count: 0)
          })
        )

      assert kase.detail =~ "GET /ours HTTP/1.1"
      assert kase.detail =~ "400 Bad request"
      assert kase.detail =~ "*#{@us}"
    end

    test "a case with no bytes at all says so rather than crashing" do
      kase =
        one(
          doc(%{
            @us => %{"kind" => "silent", "parsed_count" => 0, "valid" => true},
            "haproxy" => %{"kind" => "silent", "parsed_count" => 0, "valid" => true},
            "nginx_proxy" => %{"kind" => "silent", "parsed_count" => 0, "valid" => true},
            "pound" => %{"kind" => "silent", "parsed_count" => 0, "valid" => true}
          })
        )

      assert kase.status == :pass
      assert kase.detail =~ "no bytes"
    end
  end

  describe "parse/2" do
    test "orders cases the way the spec numbers them" do
      document = %{
        "us" => @us,
        "refs" => [],
        "cases" =>
          Enum.map(["trophy/22-cl-cl", "trophy/03-cr-in-chunk-ext", "ours/obs-fold"], fn id ->
            %{"id" => id, "servers" => %{@us => entry("refused", parsed_count: 0)}}
          end)
      }

      {:ok, cases} = Report.parse(document)

      assert Enum.map(cases, & &1.id) ==
               ["ours/obs-fold", "trophy/03-cr-in-chunk-ext", "trophy/22-cl-cl"]
    end

    test "titles fall back to the corpus when the driver did not carry one" do
      document = %{
        "us" => @us,
        "refs" => [],
        "cases" => [%{"id" => "ours/obs-fold", "servers" => %{@us => entry("refused")}}]
      }

      {:ok, [kase]} = Report.parse(document)
      assert kase.title =~ "obs-fold"
    end

    test "refuses malformed documents with a message rather than raising" do
      assert {:error, message} = Report.parse("{not json")
      assert message =~ "not valid JSON"
      assert {:error, _} = Report.parse(%{"nope" => true})
      assert {:error, _} = Report.parse(["a list"])
    end

    test "accepts a JSON string" do
      json = Jason.encode!(doc(%{@us => entry("refused", parsed_count: 0)}))
      assert {:ok, [kase]} = Report.parse(json)
      assert kase.id == "trophy/09-comma-chunked"
    end
  end

  describe "a real driver document" do
    # Captured from the first live run, 2026-08-22. This is the contract
    # between driver.py and this module; if the driver's shape drifts, the
    # verdicts here move and this test says so.
    setup do
      {:ok, document} =
        Jason.decode(File.read!("test/fixtures/conformance/http_garden_results_sample.json"))

      {:ok, document: document}
    end

    test "parses and verdicts every case", %{document: document} do
      {:ok, cases} = Report.parse(document)
      by_id = Map.new(cases, &{&1.id, &1})

      assert map_size(by_id) == 6

      # We forward a chunk-ext CR smuggling payload all three refuse.
      assert by_id["trophy/03-cr-in-chunk-ext"].status == :fail
      assert "alone-lenient" in by_id["trophy/03-cr-in-chunk-ext"].tags

      # We forward bare CR in a header value.
      assert by_id["trophy/10-cr-in-value"].status == :fail
      assert "invalid" in by_id["trophy/10-cr-in-value"].tags

      # We refuse a bare-LF head all three accept: the other direction.
      assert by_id["trophy/16-bare-lf-head"].status == :fail
      assert "alone-strict" in by_id["trophy/16-bare-lf-head"].tags

      # We forward a `+5` chunk size; every reference 400s. The case the
      # garden's own judge scored OK.
      assert by_id["ours/plus-chunk-size"].status == :fail
      assert "unparseable" in by_id["ours/plus-chunk-size"].tags

      # Everyone refuses duplicate Content-Length.
      assert by_id["trophy/22-cl-cl"].status == :pass

      # Ordinary request: we agree with everyone. The Connection-header
      # difference is real but lives in observations.quirks, not here.
      assert by_id["probe/connection-named-hop"].status == :pass
    end

    test "the quirks observation carries the Connection difference", %{document: document} do
      {:ok, cases} = Report.parse(document)
      obs = Report.observations(document, cases)

      assert obs["quirks"]["haproxy"]["removed-headers"] == ["connection"]
      assert obs["quirks"]["nginx_proxy"]["removed-headers"] == ["connection"]
      # We do NOT remove it. This is the finding the matrix cannot show.
      refute "connection" in obs["our_quirks"]["removed-headers"]
    end

    test "no case in the sample poisoned the connection", %{document: document} do
      {:ok, cases} = Report.parse(document)
      assert Report.observations(document, cases)["canary_failures"] == []
    end
  end

  describe "summary/1 and observations/2" do
    test "summary counts by status" do
      cases = [
        %{status: :pass, tags: [], section: "trophy"},
        %{status: :fail, tags: ["alone"], section: "trophy"},
        %{status: :skip, tags: ["unreachable"], section: "ours"}
      ]

      assert Report.summary(cases) == %{total: 3, passed: 1, failed: 1, skipped: 1}
    end

    test "observations carry the probed quirks, which is where the matrix cannot look" do
      quirks = %{
        @us => %{"removed-headers" => []},
        "haproxy" => %{"removed-headers" => ["connection"]}
      }

      {:ok, cases} =
        Report.parse(doc(%{@us => entry("refused", parsed_count: 0)}, quirks: quirks))

      obs = Report.observations(doc(%{@us => entry("refused")}, quirks: quirks), cases)

      assert obs["quirks"] == quirks
      assert obs["our_quirks"] == %{"removed-headers" => []}
      assert obs["garden_sha"] == "b417e806"
      assert obs["references"] == @refs
    end

    test "observations count how often the references disagreed with each other" do
      document =
        doc(
          %{
            @us => entry("forwarded"),
            "haproxy" => entry("forwarded"),
            "nginx_proxy" => entry("forwarded"),
            "pound" => entry("forwarded")
          },
          pairwise: %{"haproxy|nginx_proxy" => "REQUEST_DISCREPANCY"}
        )

      {:ok, cases} = Report.parse(document)
      assert Report.observations(document, cases)["reference_disagreements"] == 1
    end

    test "observations list the cases whose canary failed" do
      document =
        doc(
          %{@us => entry("refused", parsed_count: 0)},
          id: "trophy/03-cr-in-chunk-ext",
          canary: %{@us => false}
        )

      {:ok, cases} = Report.parse(document)
      obs = Report.observations(document, cases)

      assert obs["canary_failures"] == ["trophy/03-cr-in-chunk-ext"]
      assert obs["tags"]["poisoned"] == 1
    end

    test "observations tally failures per group" do
      document = %{
        "us" => @us,
        "refs" => [],
        "cases" => [
          %{"id" => "trophy/a", "servers" => %{@us => entry("refused", parsed_count: 0)}},
          %{"id" => "trophy/b", "servers" => %{@us => entry("forwarded", valid: false)}}
        ]
      }

      {:ok, cases} = Report.parse(document)

      assert Report.observations(document, cases)["cases_by_group"]["trophy"] ==
               %{"total" => 2, "failed" => 1}
    end
  end

  describe "validity_problems/2" do
    # F29, measured 2026-08-25: the scheduled run recorded 38 / 15 while all
    # three references were proxying to a dead backend — every case
    # canary-failed and the "failures" were just the cases where we answered
    # and they 502'd. A comparison against nothing must be an error.
    defp cases_with_canaries(canaries) do
      %{
        "cases" =>
          Enum.with_index(canaries, fn canary, i ->
            %{"id" => "trophy/#{i}", "canary" => canary}
          end)
      }
    end

    test "a reference whose canary failed on every case invalidates the run" do
      doc = cases_with_canaries(List.duplicate(%{@us => true, "haproxy" => false}, 3))

      assert [problem] = Report.validity_problems(doc, @refs)
      assert problem =~ "haproxy's canary failed on all 3 case(s)"
    end

    test "every broken reference is named" do
      canary = %{@us => true, "haproxy" => false, "nginx_proxy" => false, "pound" => false}
      doc = cases_with_canaries(List.duplicate(canary, 3))

      assert length(Report.validity_problems(doc, @refs)) == 3
    end

    # `execute/4` keeps partial results when the driver times out. Two cases
    # that both poisoned haproxy say nothing about whether its backend was
    # up, so the run stays diffable rather than being discarded.
    test "a run too short to tell a dead fixture from a poisoned payload stays valid" do
      doc = cases_with_canaries(List.duplicate(%{@us => true, "haproxy" => false}, 2))

      assert Report.validity_problems(doc, @refs) == []
    end

    test "one poisoned case is a finding, not an invalid run" do
      doc =
        cases_with_canaries([
          %{@us => true, "haproxy" => false},
          %{@us => true, "haproxy" => true}
        ])

      assert Report.validity_problems(doc, @refs) == []
    end

    # Our own canary failing on ONE case is the `fail [poisoned]` verdict — a
    # result about that payload, which the matrix is entitled to carry. Failing
    # on EVERY case is not about any payload: it is our own fixture never
    # having been up, and it is worse than a broken reference because every
    # case then reads as our regression. Measured 2026-08-29: 0 / 53 passed,
    # 51 `[poisoned]`, while the answers underneath agreed with all three
    # references.
    test "a run that poisons US on every case invalidates the run too" do
      doc = cases_with_canaries(List.duplicate(%{@us => false, "haproxy" => true}, 3))

      assert [problem] = Report.validity_problems(doc, @refs)
      assert problem =~ "OUR canary failed on all 3 case(s)"
    end

    test "one case that poisons US is still a finding, not an invalid run" do
      doc =
        cases_with_canaries([
          %{@us => false, "haproxy" => true},
          %{@us => true, "haproxy" => true},
          %{@us => true, "haproxy" => true}
        ])

      assert Report.validity_problems(doc, @refs) == []
    end

    # The document names the transducer under test; the gate must follow it
    # rather than assume the default name.
    test "our identity is read from the document, not assumed" do
      doc =
        %{"us" => "alternera_under_test"}
        |> Map.merge(cases_with_canaries(List.duplicate(%{"alternera_under_test" => false}, 3)))

      assert [problem] = Report.validity_problems(doc, @refs)
      assert problem =~ "OUR canary failed on all 3 case(s)"
    end

    test "a short run that poisons US stays diffable" do
      doc = cases_with_canaries(List.duplicate(%{@us => false, "haproxy" => true}, 2))

      assert Report.validity_problems(doc, @refs) == []
    end

    test "a reference nobody asked about is not broken" do
      doc = cases_with_canaries(List.duplicate(%{@us => true}, 3))

      assert Report.validity_problems(doc, @refs) == []
    end

    test "an empty document has nothing to disbelieve" do
      assert Report.validity_problems(%{"cases" => []}, @refs) == []
      assert Report.validity_problems(%{}, @refs) == []
    end
  end

  describe "annotate_with_reverse/3" do
    defp kase(id, status, tags) do
      %{
        id: id,
        section: "trophy",
        title: id,
        status: status,
        detail: Enum.map_join(tags, "", &"[#{&1}] ") <> "detail",
        duration_ms: nil,
        tags: tags
      }
    end

    defp reverse(cases, extra \\ %{}) do
      Map.merge(
        %{
          "suite" => "http-garden-reverse",
          "status" => "completed",
          "started_at" => "2026-08-22T19:19:35Z",
          "selection" => %{"cases" => [], "exclude" => []},
          "cases" => cases
        },
        extra
      )
    end

    test "a case red here and green there is tagged, and the detail names the other door" do
      {[kase], info} =
        Report.annotate_with_reverse(
          [kase("trophy/14-colon-less-line", :fail, ["alone-lenient"])],
          reverse([
            %{"id" => "trophy/14-colon-less-line", "status" => "fail", "tags" => ["alone-strict"]}
          ]),
          "/reports/r.json"
        )

      assert kase.tags == ["differs-from-reverse", "alone-lenient"]
      assert kase.status == :fail

      assert kase.detail =~
               "[differs-from-reverse] [alone-lenient] detail | reverse listener: fail [alone-strict]"

      assert info["differing"] == ["trophy/14-colon-less-line"]
      assert info["compared"] == 1
      assert info["report"] == "/reports/r.json"
      assert info["started_at"] == "2026-08-22T19:19:35Z"
    end

    test "a pass that was a fail on the other door is tagged too" do
      {[kase], info} =
        Report.annotate_with_reverse(
          [kase("trophy/16-bare-lf-head", :pass, [])],
          reverse([
            %{"id" => "trophy/16-bare-lf-head", "status" => "fail", "tags" => ["alone-strict"]}
          ])
        )

      assert "differs-from-reverse" in kase.tags
      assert kase.status == :pass
      assert info["differing"] == ["trophy/16-bare-lf-head"]
    end

    test "the same verdict with the same leading tag is left alone" do
      {[kase], info} =
        Report.annotate_with_reverse(
          [kase("trophy/03-cr-in-chunk-ext", :fail, ["alone-lenient"])],
          reverse([
            %{
              "id" => "trophy/03-cr-in-chunk-ext",
              "status" => "fail",
              "tags" => ["alone-lenient"]
            }
          ])
        )

      assert kase.tags == ["alone-lenient"]
      refute kase.detail =~ "differs"
      assert info["differing"] == []
    end

    test "tags on passes are not compared: [tied] vs plain pass is the same verdict" do
      {[kase], _info} =
        Report.annotate_with_reverse(
          [kase("probe/persistence", :pass, [])],
          reverse([%{"id" => "probe/persistence", "status" => "pass", "tags" => ["tied"]}])
        )

      refute "differs-from-reverse" in kase.tags
    end

    test "older reports without per-case tags are read from the detail prefix" do
      {[kase], _info} =
        Report.annotate_with_reverse(
          [kase("ours/obs-fold", :fail, ["unparseable"])],
          reverse([
            %{"id" => "ours/obs-fold", "status" => "fail", "detail" => "[alone] everyone else…"}
          ])
        )

      assert "differs-from-reverse" in kase.tags
      assert kase.detail =~ "reverse listener: fail [alone]"
    end

    test "cases the reverse run did not execute are not compared" do
      {[kase], info} =
        Report.annotate_with_reverse(
          [kase("ours/new-case", :fail, ["alone"])],
          reverse([%{"id" => "trophy/01", "status" => "pass"}])
        )

      refute "differs-from-reverse" in kase.tags
      assert info["compared"] == 0
      assert info["cases"] == 1
    end

    test "counts are untouched by the annotation" do
      cases = [
        kase("a/1", :fail, ["alone-lenient"]),
        kase("a/2", :pass, [])
      ]

      {annotated, _} =
        Report.annotate_with_reverse(
          cases,
          reverse([%{"id" => "a/1", "status" => "pass"}, %{"id" => "a/2", "status" => "fail"}])
        )

      assert Report.summary(annotated) == Report.summary(cases)
      assert Report.observations(%{"cases" => []}, annotated)["tags"]["differs-from-reverse"] == 2
    end
  end
end
