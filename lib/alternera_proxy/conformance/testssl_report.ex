defmodule AlterneraProxy.Conformance.TestsslReport do
  @moduledoc """
  Parser for the `--jsonfile-pretty` document testssl.sh
  (https://github.com/testssl/testssl.sh) writes while scanning a TLS
  endpoint.

  The document is a banner plus one object per scanned target:

      {
        "clientProblem1": [ {"id": "engine_problem", "severity": "WARN", …} ],
        "Invocation": "testssl.sh …", "at": "…", "version": "3.2.4",
        "openssl": "…", "startTime": "1787414609",
        "scanResult": [
          {"targetHost": "localhost", "ip": "…", "port": "8888",
           "service": "HTTP",
           "protocols":  [{"id": "TLS1_2", "severity": "OK",   "finding": "offered"}],
           "vulnerabilities": [{"id": "heartbleed", "severity": "OK",
                                "finding": "not vulnerable", "cve": "CVE-2014-0160"}]}
        ],
        "scanTime": 214
      }

  ## testssl is a scanner, not a case suite

  Each finding becomes one case. The id is `"<section>/<finding id>"` —
  slash-separated so `Conformance.case_section/1` yields the testssl
  section and the Observatory groups the matrix by it for free.

  Severity maps to status as follows, and **`LOW` is a failure**:

      OK, INFO                        → pass
      LOW, MEDIUM, HIGH, CRITICAL     → fail
      WARN                            → skip   ("check couldn't be performed")
      DEBUG                           → dropped

  The line sits at `LOW` because the TLS-configuration findings this suite
  exists to catch — CBC suites, missing server cipher order, obsolete
  cipher lists, ticket-key rotation, LUCKY13 — are nearly all `LOW`.
  Drawing it at `MEDIUM` would hide exactly the signal. The cost is a
  constant red set, which is the point of the run-to-run diff: the suite
  reports movement, not a score.

  `INFO` carries most of the interesting *content* (cipher order, curves,
  signature algorithms, the ALPN list, client authentication) but passes,
  so a changed INFO **value** never moves the diff on its own.
  `observations/2` therefore lifts the values worth watching into the
  report where they can be compared by eye.

  ## `clientProblem*` is the scanner talking about itself

  Top-level `clientProblemN` arrays carry findings about the machine
  running testssl (`engine_problem`: "No engine or GOST support via engine
  with your /usr/bin/openssl"), not about the target. They are recorded in
  `observations` and deliberately kept OUT of the case matrix — a
  permanent skip row that says nothing about the proxy is noise.

  ## Truncation

  testssl appends every finding to the JSON file as it is produced
  (`>> $JSONFILE`); only the closing brackets are written from its EXIT
  trap. A killed or timed-out scan therefore leaves a file with real
  findings in it and no valid ending. `repair/1` closes the open
  structures — so a timed-out run still yields the cases it completed —
  and flags the document, because a truncated scan has not run the checks
  it never reached and must not be diffed as though it had.
  """

  @type case_result :: %{
          id: String.t(),
          section: String.t(),
          title: String.t(),
          status: :pass | :fail | :skip,
          detail: String.t() | nil,
          duration_ms: nil,
          severity: String.t(),
          attribution: attribution() | nil
        }

  @typedoc """
  Why a finding is red, when it is red for a reason that is not the
  proxy's configuration.

    * `:fixture` — the run's own throwaway certificate is what it is
      (a locally minted certificate has no CRL or OCSP URI, and never
      will).
    * `:scanner` — testssl reports it wrongly. Kept visible rather than
      hidden, because the day the scanner is fixed this label becomes a
      lie and someone should notice.
  """
  @type attribution :: :fixture | :scanner

  # testssl emits the server's entire certificate as a finding whose
  # "finding" is the PEM body. It is data, not a check: it can only ever
  # be INFO, and as a matrix row it is 500 characters of base64. Nothing
  # is lost by dropping it — `cert_fingerprintSHA256` identifies the
  # certificate in one stable line, and changes when it changes.
  @noise_ids ~w(cert)

  @pass_severities ~w(OK INFO)
  @fail_severities ~w(LOW MEDIUM HIGH CRITICAL)
  @skip_severities ~w(WARN)
  @dropped_severities ~w(DEBUG)

  # testssl's own section keys, in the order it emits them
  # (`fileout_json_section`). Anything else inside a scanResult entry is
  # target metadata (targetHost, ip, port, rDNS, service, hostname).
  @sections ~w(
    pretest singleCipher protocols grease ciphers serverPreferences fs
    serverDefaults headerResponse vulnerabilities cipherTests
    browserSimulations rating
  )

  @doc """
  Parses a `--jsonfile-pretty` document (raw string or decoded map) into a
  flat, section-ordered list of results.

  ## Options

    * `:attributions` — `%{bare_id => :fixture | :scanner}` for findings
      whose red is not the proxy's configuration. Their `detail` gains a
      `[fixture]` / `[scanner]` prefix. They still FAIL: silently
      reclassifying them would hide the day one of them changes, which is
      the only interesting thing they can do.
    * `:target` — `{host, port}` to select from a multi-target document.
      Defaults to the sole scan result.
  """
  @spec parse(String.t() | map(), keyword()) :: {:ok, [case_result()]} | {:error, String.t()}
  def parse(json, opts \\ [])

  def parse(json, opts) when is_binary(json) do
    case decode(json) do
      {:ok, decoded, _repaired?} -> parse(decoded, opts)
      {:error, _} = error -> error
    end
  end

  def parse(%{} = document, opts) do
    with {:ok, target} <- scan_result(document, Keyword.get(opts, :target)) do
      attributions = Keyword.get(opts, :attributions, %{})

      {:ok,
       @sections
       |> Enum.flat_map(fn section ->
         target
         |> Map.get(section, [])
         |> List.wrap()
         |> Enum.map(&to_case(section, &1, attributions))
       end)
       |> Enum.reject(&is_nil/1)}
    end
  end

  def parse(other, _opts),
    do: {:error, "the testssl report is not an object (got #{inspect(other)})"}

  @doc """
  Decodes a testssl JSON document, repairing a truncated one.

  Returns `{:ok, decoded, repaired?}`. `repaired?` is true when the
  document had to be closed artificially, which means the scan did not
  finish and the report covers less than it was asked to.
  """
  @spec decode(String.t()) :: {:ok, map(), boolean()} | {:error, String.t()}
  def decode(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, decoded} ->
        {:ok, decoded, false}

      {:error, _} ->
        case Jason.decode(repair(json)) do
          {:ok, decoded} ->
            {:ok, decoded, true}

          {:error, error} ->
            {:error,
             "the testssl report is not valid JSON and could not be repaired: " <>
               Exception.message(error)}
        end
    end
  end

  @doc """
  Truncates a partially-written testssl document back to its last complete
  finding and closes every structure left open.

  testssl writes findings incrementally, so a scan killed mid-check leaves
  a trailing fragment (`{"id": "cipher-tls1_2_x`) and no closing brackets.
  This walks the text tracking nesting depth — string literals and escapes
  included, since findings quote server output — remembers the last offset
  at which a complete value had just closed, cuts there, and emits the
  closers for whatever is still on the stack.
  """
  @spec repair(String.t()) :: String.t()
  def repair(json) when is_binary(json) do
    # Safe to call on anything: a document that already parses is already
    # complete, and cutting it back to its last closed container would
    # throw away whatever trailing keys testssl wrote after `scanResult`
    # (it writes `scanTime` there).
    case Jason.decode(json) do
      {:ok, _} -> json
      {:error, _} -> do_repair(json)
    end
  end

  defp do_repair(json) do
    case walk(json, 0, [], :outside, nil) do
      nil ->
        json

      {cut, stack} ->
        # `stack` is innermost-first, so closing in order yields the
        # closers the document still owes.
        closers =
          Enum.map_join(stack, "", fn
            :object -> "}"
            :array -> "]"
          end)

        binary_part(json, 0, cut) <> closers
    end
  end

  # Returns the last SAFE cut as `{offset, stack_at_that_offset}` — the
  # offset just past a closed container, paired with what was still open
  # AT THAT POINT. Carrying the stack with the offset is the whole trick:
  # the stack at end-of-input has since gained the half-written object the
  # scan died inside, and closing that too would produce a document with a
  # trailing empty finding.
  defp walk(json, index, _stack, _state, cut) when index >= byte_size(json), do: cut

  defp walk(json, index, stack, :in_string, cut) do
    case binary_part(json, index, 1) do
      "\\" -> walk(json, index + 2, stack, :in_string, cut)
      "\"" -> walk(json, index + 1, stack, :outside, cut)
      _ -> walk(json, index + 1, stack, :in_string, cut)
    end
  end

  defp walk(json, index, stack, :outside, cut) do
    case binary_part(json, index, 1) do
      "\"" ->
        walk(json, index + 1, stack, :in_string, cut)

      "{" ->
        walk(json, index + 1, [:object | stack], :outside, cut)

      "[" ->
        walk(json, index + 1, [:array | stack], :outside, cut)

      close when close in ["}", "]"] ->
        # A container just closed: everything up to here is complete, so
        # this is a safe place to cut — as long as something still encloses
        # it (cutting at the document's own closer would leave nothing to
        # close and no reason to cut).
        popped = tl_or_empty(stack)
        cut = if popped == [], do: cut, else: {index + 1, popped}
        walk(json, index + 1, popped, :outside, cut)

      _ ->
        walk(json, index + 1, stack, :outside, cut)
    end
  end

  defp tl_or_empty([]), do: []
  defp tl_or_empty([_ | rest]), do: rest

  @doc "Counts by status. Same shape as the h2spec and Autobahn summaries."
  @spec summary([case_result()]) :: %{
          total: non_neg_integer(),
          passed: non_neg_integer(),
          failed: non_neg_integer(),
          skipped: non_neg_integer()
        }
  def summary(cases) do
    %{
      total: length(cases),
      passed: Enum.count(cases, &(&1.status == :pass)),
      failed: Enum.count(cases, &(&1.status == :fail)),
      skipped: Enum.count(cases, &(&1.status == :skip))
    }
  end

  @doc """
  The control findings a run must contain to be believed.

  A dropped probe does not look like an error to testssl — it looks like
  "TLS 1.2: not offered", which is a finding, and one the run-to-run diff
  would faithfully report as a regression. Docker Desktop drops
  connections to the host often enough that this is a real failure mode
  (see the Autobahn notes in `docs/CONFORMANCE_TESTING.md`), so a run
  whose control findings disagree with reality is reported as an ERROR
  rather than recorded as a matrix.

  Both listeners offer TLS 1.3 and TLS 1.2 and nothing below
  (`versions: [:"tlsv1.3", :"tlsv1.2"]`, verified in
  `Proxy.SecureIngress` and `ReverseProxy.Listener`), so those two are the
  controls.

  The controls live in the `protocols` section, so a run that did not
  SELECT that section has nothing to check and is not second-guessed —
  otherwise every narrowed run (`--cases serverDefaults`) would be
  reported as unbelievable for the sole reason that it was narrowed.
  Pass the sections the run executed as `sections`; the default of `nil`
  means "a full run, check the controls".
  """
  @spec validity_problems([case_result()], [String.t()] | nil) :: [String.t()]
  def validity_problems(cases, sections \\ nil)

  def validity_problems(cases, sections) when is_list(sections) do
    if "protocols" in sections, do: do_validity_problems(cases), else: []
  end

  def validity_problems(cases, nil), do: do_validity_problems(cases)

  defp do_validity_problems(cases) do
    by_id = Map.new(cases, &{&1.id, &1})

    Enum.flat_map(
      [{"protocols/TLS1_3", "TLS 1.3"}, {"protocols/TLS1_2", "TLS 1.2"}],
      fn {id, label} ->
        case Map.get(by_id, id) do
          nil ->
            ["#{label} was never probed (#{id} missing from the report)"]

          %{detail: detail} = result ->
            if offered?(result) do
              []
            else
              [
                "#{label} reported as not offered (#{detail}) — both listeners offer it, " <>
                  "so the probe was almost certainly dropped in transit"
              ]
            end
        end
      end
    )
  end

  # "not offered" CONTAINS "offered", so a naive match here defeats the
  # entire point of the gate — it would report every dropped probe as a
  # healthy run. Both halves are required.
  defp offered?(%{detail: detail}) when is_binary(detail) do
    detail =~ ~r/\boffered\b/i and not (detail =~ ~r/\bnot\s+offered\b/i)
  end

  defp offered?(_), do: false

  @doc """
  Suite-specific triage facts folded into the report's `observations`.

  Everything testssl reports at `INFO` passes, so a changed INFO value
  moves nothing in the case matrix. These are the values worth reading
  side by side between runs — what was negotiated, what the certificate
  is, and what the endpoint says about client authentication (which is the
  029 wire contract stated from the outside).
  """
  @spec observations([case_result()], map()) :: map()
  def observations(cases, document \\ %{}) do
    %{
      "severities" => cases |> Enum.map(& &1.severity) |> Enum.frequencies(),
      "sections" =>
        cases
        |> Enum.group_by(& &1.section)
        |> Map.new(fn {section, list} ->
          {section,
           %{
             "total" => length(list),
             "failed" => Enum.count(list, &(&1.status == :fail))
           }}
        end),
      "highlights" => highlights(cases),
      "attributed" =>
        cases
        |> Enum.filter(& &1.attribution)
        |> Enum.group_by(&to_string(&1.attribution), & &1.id)
        |> Map.new(fn {attribution, ids} -> {attribution, Enum.sort(ids)} end),
      "client_problems" => client_problems(document),
      "testssl_version" => Map.get(document, "version"),
      "openssl" => Map.get(document, "openssl"),
      "scan_time_s" => Map.get(document, "scanTime"),
      "service_detected" => document |> sole_scan_result() |> Map.get("service")
    }
  end

  # The INFO findings whose VALUE is the interesting part. Recorded so two
  # runs can be compared on them even though they never fail.
  @highlight_ids ~w(
    ALPN ALPN_HTTP2 NPN clientAuth clientAuth_CA_list cipher_order
    cipherorder_TLSv1_2 cipherorder_TLSv1_3 FS_ECDHE_curves FS_KEMs
    DH_groups FS_TLS12_sig_algs FS_TLS13_sig_algs cert_keySize
    cert_signatureAlgorithm cert_notAfter TLS_extensions
    TLS_session_ticket sessionresumption_ticket sessionresumption_ID
    SSL_sessionID_support overall_grade
  )

  defp highlights(cases) do
    cases
    |> Enum.filter(&(bare_id(&1.id) in @highlight_ids))
    |> Map.new(&{&1.id, &1.detail})
  end

  defp bare_id(id) do
    id |> String.split("/") |> List.last()
  end

  # `clientProblemN` is testssl describing its OWN environment. Kept here
  # rather than in the matrix: it is not a fact about the proxy.
  defp client_problems(document) do
    document
    |> Enum.filter(fn {key, _value} -> String.starts_with?(key, "clientProblem") end)
    |> Enum.flat_map(fn {_key, findings} -> List.wrap(findings) end)
    |> Enum.map(fn finding ->
      "#{Map.get(finding, "id")}: #{Map.get(finding, "finding")}"
    end)
    |> Enum.sort()
  end

  defp sole_scan_result(document) do
    case scan_result(document, nil) do
      {:ok, target} -> target
      {:error, _} -> %{}
    end
  end

  defp scan_result(document, nil) do
    case document |> Map.get("scanResult") |> List.wrap() do
      [only] ->
        {:ok, only}

      [] ->
        {:error,
         "the testssl report contains no scanResult — the scan never reached the target " <>
           "(check the .log artifact for what testssl said)"}

      many ->
        {:error,
         "the testssl report contains #{length(many)} scan results; pass :target to choose one"}
    end
  end

  defp scan_result(document, {host, port}) do
    port = to_string(port)

    document
    |> Map.get("scanResult")
    |> List.wrap()
    |> Enum.find(&(Map.get(&1, "targetHost") == host and Map.get(&1, "port") == port))
    |> case do
      nil -> {:error, "the testssl report has no scan result for #{host}:#{port}"}
      target -> {:ok, target}
    end
  end

  defp to_case(section, %{} = finding, attributions) do
    severity = finding |> Map.get("severity") |> normalize_severity()

    if severity in @dropped_severities do
      nil
    else
      raw_id = Map.get(finding, "id") || "unknown"
      bare = normalize_id(raw_id)
      attribution = Map.get(attributions, bare)

      if bare in @noise_ids do
        nil
      else
        build_case(section, raw_id, bare, severity, finding, attribution)
      end
    end
  end

  defp to_case(section, other, _attributions) do
    %{
      id: "#{section}/malformed",
      section: section,
      title: "malformed finding",
      status: :fail,
      detail: "malformed report entry: #{inspect(other)}",
      duration_ms: nil,
      severity: "WARN",
      attribution: nil
    }
  end

  defp build_case(section, raw_id, bare, severity, finding, attribution) do
    %{
      id: "#{section}/#{bare}",
      section: section,
      title: raw_id,
      status: status(severity),
      detail: detail(severity, finding, attribution),
      duration_ms: nil,
      severity: severity,
      attribution: attribution
    }
  end

  defp normalize_severity(nil), do: "WARN"

  defp normalize_severity(severity) when is_binary(severity),
    do: severity |> String.trim() |> String.upcase()

  defp normalize_severity(other), do: other |> inspect() |> String.upcase()

  # testssl ids are otherwise safe identifiers, but a handful carry a
  # counter appended with a space and a hash (`clientAuth_CA_list #2`) and
  # a `/` would break `Conformance.case_section/1`, which splits the id to
  # find its section.
  @doc false
  def normalize_id(id) when is_binary(id) do
    id
    |> String.replace("#", "")
    |> String.replace("/", "_")
    |> String.replace(~r/\s+/, "_")
    |> String.replace(~r/_+/, "_")
    |> String.trim("_")
  end

  defp status(severity) when severity in @pass_severities, do: :pass
  defp status(severity) when severity in @fail_severities, do: :fail
  defp status(severity) when severity in @skip_severities, do: :skip
  # An unknown severity is not silently a pass: testssl gaining a level
  # this parser has not seen must show up, not disappear.
  defp status(_severity), do: :fail

  defp detail(severity, finding, attribution) do
    [
      if(attribution, do: "[#{attribution}] "),
      severity,
      ": ",
      Map.get(finding, "finding") || "(no finding text)",
      case Map.get(finding, "cve") do
        cve when is_binary(cve) and cve != "" -> " (#{cve})"
        _ -> nil
      end
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join()
    |> String.slice(0, 500)
  end
end
