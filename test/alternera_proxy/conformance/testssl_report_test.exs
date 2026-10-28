defmodule AlterneraProxy.Conformance.TestsslReportTest do
  @moduledoc """
  The testssl report parser, pinned against a REAL scan of the secure
  ingress (`test/fixtures/conformance/testssl_pretty_sample.json`, 135
  findings) plus synthetic documents for the shapes a healthy scan does
  not produce.

  Worth testing because every rule here is a judgement call about someone
  else's output format: where the pass/fail line sits, which findings are
  about the target at all, and whether a scan that died halfway is worth
  anything.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Conformance.TestsslReport

  @sample "test/fixtures/conformance/testssl_pretty_sample.json"
  @truncated "test/fixtures/conformance/testssl_pretty_truncated.json"

  defp doc(sections, extra \\ %{}) do
    Map.merge(
      %{
        "version" => "3.2.4",
        "scanResult" => [Map.merge(%{"targetHost" => "localhost", "port" => "8888"}, sections)]
      },
      extra
    )
  end

  defp finding(id, severity, text \\ "some finding", extra \\ %{}) do
    Map.merge(%{"id" => id, "severity" => severity, "finding" => text}, extra)
  end

  describe "severity mapping" do
    test "OK and INFO pass" do
      {:ok, cases} =
        TestsslReport.parse(
          doc(%{"protocols" => [finding("TLS1_3", "OK"), finding("NPN", "INFO")]})
        )

      assert Enum.map(cases, & &1.status) == [:pass, :pass]
    end

    test "LOW is a FAILURE — the line sits there on purpose" do
      {:ok, [result]} = TestsslReport.parse(doc(%{"fs" => [finding("FS_KEMs", "LOW")]}))

      assert result.status == :fail
    end

    test "MEDIUM, HIGH and CRITICAL fail" do
      {:ok, cases} =
        TestsslReport.parse(
          doc(%{
            "serverDefaults" => [
              finding("a", "MEDIUM"),
              finding("b", "HIGH"),
              finding("c", "CRITICAL")
            ]
          })
        )

      assert Enum.map(cases, & &1.status) == [:fail, :fail, :fail]
    end

    test "WARN is a skip — the check could not be performed" do
      {:ok, [result]} =
        TestsslReport.parse(
          doc(%{"serverDefaults" => [finding("sessionresumption_ticket", "WARN")]})
        )

      assert result.status == :skip
    end

    test "DEBUG findings are dropped entirely rather than shown as cases" do
      {:ok, cases} =
        TestsslReport.parse(
          doc(%{"pretest" => [finding("service", "DEBUG"), finding("other", "INFO")]})
        )

      assert Enum.map(cases, & &1.title) == ["other"]
    end

    test "a severity this parser has never seen fails rather than silently passing" do
      {:ok, [result]} = TestsslReport.parse(doc(%{"protocols" => [finding("x", "APOCALYPTIC")]}))

      assert result.status == :fail
    end

    test "severity is normalised before mapping" do
      {:ok, [result]} = TestsslReport.parse(doc(%{"protocols" => [finding("x", " ok ")]}))

      assert result.status == :pass
      assert result.severity == "OK"
    end
  end

  describe "case ids" do
    test "the section prefixes the id, so the Observatory groups by section" do
      {:ok, [result]} = TestsslReport.parse(doc(%{"vulnerabilities" => [finding("ROBOT", "OK")]}))

      assert result.id == "vulnerabilities/ROBOT"
      assert result.section == "vulnerabilities"
      assert AlterneraProxy.Conformance.case_section(result.id) == "vulnerabilities"
    end

    test "counter suffixes are folded into the id rather than left with a space" do
      assert TestsslReport.normalize_id("clientAuth_CA_list #2") == "clientAuth_CA_list_2"
    end

    test "a slash in an id would break section splitting, so it is replaced" do
      assert TestsslReport.normalize_id("odd/id") == "odd_id"
    end

    test "ordinary ids are left alone" do
      assert TestsslReport.normalize_id("cipher-tls1_2_xc030") == "cipher-tls1_2_xc030"
      assert TestsslReport.normalize_id("LOGJAM-common_primes") == "LOGJAM-common_primes"
    end

    test "the title keeps testssl's own spelling" do
      {:ok, [result]} =
        TestsslReport.parse(
          doc(%{"serverDefaults" => [finding("clientAuth_CA_list #2", "INFO")]})
        )

      assert result.title == "clientAuth_CA_list #2"
      assert result.id == "serverDefaults/clientAuth_CA_list_2"
    end
  end

  describe "detail" do
    test "carries the severity and the finding text" do
      {:ok, [result]} =
        TestsslReport.parse(doc(%{"protocols" => [finding("TLS1_2", "OK", "offered")]}))

      assert result.detail == "OK: offered"
    end

    test "appends the CVE when testssl supplies one" do
      {:ok, [result]} =
        TestsslReport.parse(
          doc(%{
            "vulnerabilities" => [
              finding("heartbleed", "OK", "not vulnerable", %{"cve" => "CVE-2014-0160"})
            ]
          })
        )

      assert result.detail == "OK: not vulnerable (CVE-2014-0160)"
    end

    test "is truncated rather than filling the table with server output" do
      {:ok, [result]} =
        TestsslReport.parse(
          doc(%{"ciphers" => [finding("x", "INFO", String.duplicate("y", 900))]})
        )

      assert String.length(result.detail) == 500
    end
  end

  describe "attribution" do
    test "a fixture finding is labelled but STILL FAILS" do
      {:ok, [result]} =
        TestsslReport.parse(
          doc(%{"serverDefaults" => [finding("cert_revocation", "HIGH", "no CRL")]}),
          attributions: %{"cert_revocation" => :fixture}
        )

      assert result.status == :fail
      assert result.attribution == :fixture
      assert result.detail == "[fixture] HIGH: no CRL"
    end

    test "a scanner artifact is labelled distinctly from a fixture one" do
      {:ok, [result]} =
        TestsslReport.parse(doc(%{"fs" => [finding("FS_KEMs", "LOW", "No KEMs offered")]}),
          attributions: %{"FS_KEMs" => :scanner}
        )

      assert result.attribution == :scanner
      assert result.detail == "[scanner] LOW: No KEMs offered"
    end

    test "unattributed findings carry no prefix" do
      {:ok, [result]} =
        TestsslReport.parse(doc(%{"fs" => [finding("FS", "OK")]}),
          attributions: %{"other" => :fixture}
        )

      assert result.attribution == nil
      refute result.detail =~ "["
    end
  end

  describe "clientProblem — the scanner talking about itself" do
    test "is not a case, because it says nothing about the proxy" do
      document =
        doc(%{"protocols" => [finding("TLS1_3", "OK")]}, %{
          "clientProblem1" => [finding("engine_problem", "WARN", "No engine or GOST support")]
        })

      {:ok, cases} = TestsslReport.parse(document)

      assert Enum.map(cases, & &1.id) == ["protocols/TLS1_3"]
    end

    test "is recorded in observations so it is not simply lost" do
      document =
        doc(%{"protocols" => [finding("TLS1_3", "OK")]}, %{
          "clientProblem1" => [finding("engine_problem", "WARN", "No engine or GOST support")]
        })

      {:ok, cases} = TestsslReport.parse(document)

      assert TestsslReport.observations(cases, document)["client_problems"] == [
               "engine_problem: No engine or GOST support"
             ]
    end
  end

  describe "run validity" do
    test "a healthy run has no validity problems" do
      {:ok, cases} =
        TestsslReport.parse(
          doc(%{
            "protocols" => [
              finding("TLS1_3", "OK", "offered with final"),
              finding("TLS1_2", "OK", "offered")
            ]
          })
        )

      assert TestsslReport.validity_problems(cases) == []
    end

    test "a dropped TLS 1.2 probe is caught rather than diffed as a regression" do
      {:ok, cases} =
        TestsslReport.parse(
          doc(%{
            "protocols" => [
              finding("TLS1_3", "OK", "offered with final"),
              finding("TLS1_2", "OK", "not offered")
            ]
          })
        )

      assert [problem] = TestsslReport.validity_problems(cases)
      assert problem =~ "TLS 1.2"
      assert problem =~ "dropped"
    end

    test "a run that did not select the protocols section is not second-guessed" do
      # Narrowing a run to one section must not make it 'unbelievable':
      # the controls live in `protocols`, so there is nothing to check.
      {:ok, cases} =
        TestsslReport.parse(doc(%{"serverDefaults" => [finding("cert_keySize", "INFO")]}))

      assert TestsslReport.validity_problems(cases, ["serverDefaults"]) == []
      # ...but a full run with the section selected still is.
      assert TestsslReport.validity_problems(cases, ["protocols", "serverDefaults"]) != []
    end

    test "a missing control finding is a validity problem too" do
      {:ok, cases} =
        TestsslReport.parse(doc(%{"protocols" => [finding("TLS1_3", "OK", "offered")]}))

      assert [problem] = TestsslReport.validity_problems(cases)
      assert problem =~ "TLS 1.2"
      assert problem =~ "never probed"
    end
  end

  describe "truncation repair" do
    test "valid JSON is returned untouched and not flagged" do
      json = Jason.encode!(doc(%{"protocols" => [finding("TLS1_3", "OK")]}))

      assert TestsslReport.repair(json) == json
      assert {:ok, _decoded, false} = TestsslReport.decode(json)
    end

    test "a document cut mid-finding keeps the findings before the cut" do
      json =
        Jason.encode!(doc(%{"protocols" => [finding("TLS1_3", "OK"), finding("TLS1_2", "OK")]}))

      cut = binary_part(json, 0, byte_size(json) - 40)

      assert {:ok, decoded, true} = TestsslReport.decode(cut)
      assert {:ok, cases} = TestsslReport.parse(decoded)
      assert "protocols/TLS1_3" in Enum.map(cases, & &1.id)
    end

    test "braces and brackets inside finding text do not confuse the repair" do
      json =
        Jason.encode!(
          doc(%{
            "ciphers" => [
              finding("a", "INFO", ~s|weird {"nested": [1,2]} "quoted" \\ text|),
              finding("b", "INFO", "second")
            ]
          })
        )

      cut = binary_part(json, 0, byte_size(json) - 30)

      assert {:ok, decoded, true} = TestsslReport.decode(cut)
      assert {:ok, cases} = TestsslReport.parse(decoded)
      assert Enum.any?(cases, &(&1.id == "ciphers/a"))
    end

    test "the REAL truncated scan parses into the findings it reached" do
      assert {:ok, decoded, true} = TestsslReport.decode(File.read!(@truncated))
      assert {:ok, cases} = TestsslReport.parse(decoded)

      summary = TestsslReport.summary(cases)
      assert summary.total > 20
      assert "protocols/TLS1_3" in Enum.map(cases, & &1.id)
    end

    test "something that is not JSON at all is an error, not a silent empty run" do
      assert {:error, message} = TestsslReport.decode("this is not json")
      assert message =~ "not valid JSON"
    end
  end

  describe "document shape" do
    test "a report with no scanResult explains that the scan never reached the target" do
      assert {:error, message} = TestsslReport.parse(%{"scanResult" => []})
      assert message =~ "never reached the target"
    end

    test "several scan results need to be told which one to read" do
      document = %{
        "scanResult" => [
          %{"targetHost" => "a", "port" => "443"},
          %{"targetHost" => "b", "port" => "443"}
        ]
      }

      assert {:error, message} = TestsslReport.parse(document)
      assert message =~ "2 scan results"

      assert {:ok, _} = TestsslReport.parse(document, target: {"b", 443})
    end

    test "the raw certificate PEM is not a case — it is data, not a check" do
      {:ok, cases} =
        TestsslReport.parse(
          doc(%{
            "serverDefaults" => [
              finding("cert", "INFO", "-----BEGIN CERTIFICATE-----\nMIIDbj..."),
              finding("cert_fingerprintSHA256", "INFO", "2045DC19")
            ]
          })
        )

      assert Enum.map(cases, & &1.title) == ["cert_fingerprintSHA256"]
    end

    test "a malformed finding becomes a failing case rather than crashing the run" do
      {:ok, [result]} = TestsslReport.parse(doc(%{"protocols" => ["just a string"]}))

      assert result.status == :fail
      assert result.detail =~ "malformed"
    end
  end

  describe "the real ingress scan" do
    setup do
      document = Jason.decode!(File.read!(@sample))
      {:ok, cases} = TestsslReport.parse(document, attributions: %{"cert_revocation" => :fixture})
      %{document: document, cases: cases}
    end

    test "parses every finding testssl wrote", %{cases: cases} do
      assert TestsslReport.summary(cases) == %{
               total: 134,
               passed: 130,
               failed: 4,
               skipped: 0
             }
    end

    test "the failing set is the one triaged in the baseline", %{cases: cases} do
      failing = cases |> Enum.filter(&(&1.status == :fail)) |> Enum.map(& &1.id) |> Enum.sort()

      assert failing == [
               "fs/FS_KEMs",
               "serverDefaults/cert_chain_of_trust",
               "serverDefaults/cert_extlifeSpan",
               "serverDefaults/cert_revocation"
             ]
    end

    test "the 029 client-auth contract is visible from outside", %{cases: cases} do
      by_id = Map.new(cases, &{&1.id, &1})

      assert by_id["serverDefaults/clientAuth"].detail == "INFO: optional"
      assert by_id["serverDefaults/clientAuth_CA_list"].detail == "INFO: empty"
    end

    test "sections come out in testssl's own order", %{cases: cases} do
      assert cases |> Enum.map(& &1.section) |> Enum.uniq() == [
               "pretest",
               "protocols",
               "ciphers",
               "serverPreferences",
               "fs",
               "serverDefaults",
               "vulnerabilities",
               "browserSimulations"
             ]
    end

    test "observations lift the values that never move the matrix", %{
      cases: cases,
      document: document
    } do
      observations = TestsslReport.observations(cases, document)

      assert observations["highlights"]["protocols/ALPN"] == "INFO: http/1.1"
      assert observations["severities"]["INFO"] == 84
      assert observations["testssl_version"] == "3.2.4 "
      assert observations["service_detected"] == "HTTP"
      assert observations["attributed"]["fixture"] == ["serverDefaults/cert_revocation"]
      assert observations["sections"]["serverDefaults"]["failed"] == 3
    end
  end
end
