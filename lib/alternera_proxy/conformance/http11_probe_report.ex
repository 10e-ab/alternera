defmodule AlterneraProxy.Conformance.Http11ProbeReport do
  @moduledoc """
  Turns Http11Probe's `--output` JSON into conformance cases.

  Unlike `AlterneraProxy.Conformance.HttpGardenReport`, this module is a
  **parser, not a judge**. Http11Probe scores every test itself against
  the MUST/SHOULD/MAY wording of RFC 9110/9112, and its judge is sound:
  `ExpectedBehavior.Evaluate` treats "close" as *closed without a
  response*, so a `502` or a `421` followed by a close is a Fail on the
  status code — which is the right verdict for a proxy that blames the
  upstream for a framing error the client committed.

  ## The five-verdict tool, the four-status matrix

  `TestResult.status` is `pass | fail | skip | error`, so the tool's
  `Warn` needs a home:

  | tool | here | why |
  |---|---|---|
  | `Pass`, scored | `:pass` | |
  | `Fail`, scored | `:fail` | |
  | `Warn`, scored | `:pass` + `warn` tag | the RFC allows both behaviours; neither is wrong |
  | anything, `scored: false` | `:skip` + `unscored` tag | the tool excludes these from its own score |
  | `Skip` | `:skip` | only reachable with `CONFORMANCE_CASES` |
  | `Error` | `:error` | the probe could not execute the case at all |

  Folding `Warn` into pass keeps `passed` equal to the numerator of the
  tool's own `Score: X/159`, which is what makes a run comparable with
  the published grid at https://www.http-probe.com/.

  ## The one thing the tool cannot see: who answered

  A conformance run puts a proxy in front of an origin, and the tool only
  sees the far end of the chain. `AlterneraProxy.Conformance.ProbeUpstream`
  stamps every response `Server: http11probe-upstream`, so each case is
  tagged with which end produced the bytes:

    * `forwarded` — the ORIGIN answered, i.e. the proxy passed these
      bytes through. A red `forwarded` case means "we forwarded what the
      RFC says to reject".
    * `refused` — the PROXY answered. A red `refused` case means "we
      answered, with the wrong status".
    * `mixed` — a multi-step case where one step reached the origin and
      another did not. `SMUG-GET-CL-PREFIX-DESYNC` is the shape: the
      origin answered the first request, the proxy refused the smuggled
      follow-up, and that IS the pass.
    * `silent` — nothing came back.

  A fifth tag, `origin-unframed`, marks a case where the origin could not
  frame the request and closed rather than guess. The tool accepts a close
  as a correct outcome, so those PASSES were earned by the fixture rather
  than by the proxy refusing anything — the mirror image of
  `origin-refused`, and worth reading before celebrating a green cell.

  That distinction is the whole triage. It is also the guard on the
  fixture: a 4xx/5xx **in a stamped response** means the origin refused
  something, which `AlterneraProxy.Conformance.ProbeUpstream` promises
  never to do, and the run is measuring the origin's strictness rather
  than ours. The status has to be matched to its OWN response for that:
  the probe reports one `statusCode` per case, which for a sequence is
  the last one, and pairing it with "some response was stamped" reported
  a proxy refusal as the origin's.

  ## Run validity

  A wedged listener does not look like a failure to the probe, it looks
  like `Error` on every case from that point on — and `:error` cases
  count as neither pass nor fail, so a run that collapsed halfway would
  be recorded as PASSED. All three spike runs (2026-08-23) had zero
  errors, so `validity_problems/1` treats any error as worth a note and
  more than `#{5}` as a run that cannot be believed.
  """

  alias AlterneraProxy.Conformance
  alias AlterneraProxy.Conformance.ProbeUpstream

  # Zero in every spike run. More than a handful means the listener
  # stopped accepting, not that the proxy is non-conformant.
  @max_tolerated_errors 5

  # A target that stops answering scores BETTER on this corpus, because
  # the tool credits "closed without a response" as a correct refusal.
  # Measured 2026-08-23: five healthy runs (reverse AND forward) each had
  # exactly 10 silent cases out of 213 (~5%) — the genuinely-silent
  # malformed ones. A run taken while the target was being recompiled had
  # **95** (45%), and scored 129/30 against a true 121/38. The gate sits
  # far from both.
  @max_silent_share 0.25

  # Below this the share says nothing: a legitimate
  # `--cases "SMUG-CHUNK-EXT-LF SMUG-CHUNK-LF-TRAILER"` run is 100%
  # silent because those cases ARE silent, and refusing it would make the
  # gate fire on exactly the runs used to investigate a hang.
  @min_cases_for_silent_share 20

  # Enough of the exchange to act on a red case without opening the
  # artifact, short enough that 213 of them stay readable.
  @raw_detail_bytes 512

  # `HTTP/1.1 400 …` — version, one or more spaces, a three-digit code,
  # then end-of-line or a reason phrase.
  @status_line ~r/(?=HTTP\/\d\.\d[ \t]+\d{3}(?:[ \t\r\n]|$))/
  @status_line_at_start ~r/\AHTTP\/\d\.\d[ \t]+\d{3}(?:[ \t\r\n]|$)/

  @type case_result :: %{
          id: String.t(),
          section: String.t(),
          title: String.t(),
          status: :pass | :fail | :skip | :error,
          detail: String.t() | nil,
          duration_ms: non_neg_integer() | nil,
          tags: [String.t()]
        }

  @doc """
  Parses an Http11Probe report. Accepts the raw JSON string or an
  already-decoded map. Cases come back sorted with
  `Conformance.case_sort_key/1`, like every other suite.
  """
  @spec parse(String.t() | map()) :: {:ok, [case_result()]} | {:error, String.t()}
  def parse(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, decoded} -> parse(decoded)
      {:error, error} -> {:error, "probe results are not valid JSON: #{Exception.message(error)}"}
    end
  end

  def parse(%{"results" => results}) when is_list(results) do
    {:ok,
     results
     |> Enum.map(&to_case/1)
     |> Enum.sort_by(&Conformance.case_sort_key(&1.id))}
  end

  def parse(%{}), do: {:error, "probe results have no \"results\" list"}
  def parse(other), do: {:error, "probe results are not an object (got #{inspect(other)})"}

  @doc "Counts by status. Same shape as every other suite's summary."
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
  Reasons this run cannot be believed, as operator-readable strings.

  Two shapes, both of which would otherwise be recorded as a clean
  matrix:

    * more than #{@max_tolerated_errors} cases the probe could not
      execute — the listener stopped accepting mid-run;
    * a case the ORIGIN answered with a 4xx/5xx — the fixture refused
      something, so the run grades the origin's strictness (this is
      exactly the failure mode `ProbeUpstream` exists to remove);
    * more than #{trunc(@max_silent_share * 100)}% of executed cases
      answered with nothing at all — the TARGET stopped answering, which
      on this corpus raises the score rather than lowering it. Only
      applied to runs of at least #{@min_cases_for_silent_share} cases,
      since a narrow selection of hang-cases is legitimately all silent.
  """
  @spec validity_problems([case_result()]) :: [String.t()]
  def validity_problems(cases) do
    errored = Enum.filter(cases, &(&1.status == :error))
    refusals = Enum.filter(cases, &("origin-refused" in &1.tags))
    # Errored cases are silent by definition (nothing connected) and are
    # already covered by the error gate; counting them twice would report
    # one problem as two.
    executed = Enum.reject(cases, &(&1.status in [:skip, :error]))
    silent = Enum.filter(executed, &("silent" in &1.tags))

    []
    |> add_problem(
      length(executed) >= @min_cases_for_silent_share and
        length(silent) / length(executed) > @max_silent_share,
      "#{length(silent)} of #{length(executed)} executed case(s) got no response at all " <>
        "(a healthy run has about 5%) — the target stopped answering part-way through. " <>
        "This corpus credits a silent close as a correct refusal, so such a run scores " <>
        "HIGHER than a working one and must not be recorded as a matrix"
    )
    |> add_problem(
      length(errored) > @max_tolerated_errors,
      "#{length(errored)} case(s) could not be executed (#{ids(errored)}) — the listener " <>
        "stopped accepting connections part-way through, so the cases after it say nothing"
    )
    |> add_problem(
      refusals != [],
      "the origin answered #{length(refusals)} case(s) with a 4xx/5xx (#{ids(refusals)}) — " <>
        "ProbeUpstream must never refuse, so this run grades the fixture, not the proxy"
    )
  end

  defp add_problem(problems, false, _message), do: problems
  defp add_problem(problems, true, message), do: problems ++ [message]

  defp ids(cases), do: cases |> Enum.map(& &1.id) |> Enum.take(8) |> Enum.join(" ")

  @doc """
  Decodes a probe report, so a caller can hand the same value to both
  `parse/1` and `observations/3` without deciding which of them wants a
  map.
  """
  @spec decode(String.t() | map()) :: {:ok, map()} | {:error, String.t()}
  def decode(%{} = document), do: {:ok, document}

  def decode(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, %{} = decoded} -> {:ok, decoded}
      {:ok, other} -> {:error, "probe results are not an object (got #{inspect(other)})"}
      {:error, error} -> {:error, "probe results are not valid JSON: #{Exception.message(error)}"}
    end
  end

  @doc """
  Suite-specific facts folded into the report's `observations`.

  `document` is the probe report (decoded or raw, for its own summary,
  which should agree with ours) and `grid` the distilled snapshot of the
  published comparison matrix, or `nil`.
  """
  @spec observations([case_result()], map() | String.t(), map() | nil) :: map()
  def observations(cases, document \\ %{}, grid \\ nil)

  def observations(cases, json, grid) when is_binary(json) do
    case decode(json) do
      {:ok, document} -> observations(cases, document, grid)
      {:error, _} -> observations(cases, %{}, grid)
    end
  end

  def observations(cases, document, grid) when is_map(document) do
    %{
      "categories" => categories(cases),
      "answered_by" => answered_by_tally(cases),
      "tags" => cases |> Enum.flat_map(& &1.tags) |> Enum.frequencies(),
      "hangs" => tagged_ids(cases, "hang"),
      "origin_unframed" => tagged_ids(cases, "origin-unframed"),
      "sequences" => sequence_summary(cases),
      "probe_errors" => cases |> Enum.filter(&(&1.status == :error)) |> Enum.map(& &1.id),
      "probe_summary" => Map.get(document, "summary"),
      "grid" => grid
    }
  end

  defp categories(cases) do
    cases
    |> Enum.group_by(& &1.section)
    |> Map.new(fn {section, group} ->
      {section,
       %{
         "total" => length(group),
         "passed" => Enum.count(group, &(&1.status == :pass)),
         "failed" => Enum.count(group, &(&1.status == :fail)),
         "warn" => Enum.count(group, &("warn" in &1.tags)),
         "unscored" => Enum.count(group, &("unscored" in &1.tags))
       }}
    end)
  end

  defp answered_by_tally(cases) do
    for tag <- ~w(forwarded refused mixed silent), into: %{} do
      {tag, Enum.count(cases, &(tag in &1.tags))}
    end
  end

  defp tagged_ids(cases, tag) do
    cases |> Enum.filter(&(tag in &1.tags)) |> Enum.map(& &1.id)
  end

  # The multi-step cases: a poison request followed by a second request on
  # the same connection. A red one is a desync the proxy allowed, which is
  # the most serious thing this suite can find, so they are listed by name
  # rather than left to be counted out of the matrix.
  defp sequence_summary(cases) do
    sequences = Enum.filter(cases, &("sequence" in &1.tags))

    %{
      "total" => length(sequences),
      "failed" => sequences |> Enum.filter(&(&1.status == :fail)) |> Enum.map(& &1.id)
    }
  end

  @doc """
  Tags every case that behaved differently at the reverse listener,
  reusing the shape `HttpGardenReport.annotate_with_reverse/3` produces.

  Two cases differ when their status differs, or when the same status was
  produced by a different END of the chain — "we forwarded it" and "we
  refused it" are the same red for very different reasons, and at the two
  doors that difference is the measurement.
  """
  @spec annotate_with_reverse([case_result()], map(), Path.t() | nil) :: {[case_result()], map()}
  def annotate_with_reverse(cases, reverse, report_path \\ nil)

  def annotate_with_reverse(cases, %{"cases" => reverse_cases} = reverse, report_path)
      when is_list(reverse_cases) do
    index = Map.new(reverse_cases, &{Map.get(&1, "id"), &1})

    {annotated, differing} =
      Enum.map_reduce(cases, [], fn kase, acc ->
        case Map.fetch(index, kase.id) do
          {:ok, other} ->
            if differs?(kase, other) do
              {mark_differs(kase, other), [kase.id | acc]}
            else
              {kase, acc}
            end

          :error ->
            {kase, acc}
        end
      end)

    info = %{
      "report" => report_path,
      "started_at" => Map.get(reverse, "started_at"),
      "selection" => Map.get(reverse, "selection"),
      "cases" => length(reverse_cases),
      "compared" => Enum.count(cases, &Map.has_key?(index, &1.id)),
      "differing" => Enum.reverse(differing)
    }

    {annotated, info}
  end

  defp differs?(kase, other) do
    Atom.to_string(kase.status) != Map.get(other, "status") or
      answered_by(kase.tags) != answered_by(Map.get(other, "tags", []))
  end

  defp answered_by(tags) do
    Enum.find(tags, &(&1 in ~w(forwarded refused mixed silent)))
  end

  defp mark_differs(kase, other) do
    summary =
      [Map.get(other, "status"), answered_by(Map.get(other, "tags", []))]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(" ")

    %{
      kase
      | tags: ["differs-from-reverse" | kase.tags],
        detail: "[differs-from-reverse] reverse listener: #{summary}\n#{kase.detail || ""}"
    }
  end

  # ── per-case ──────────────────────────────────────────────────────────

  defp to_case(result) do
    section = section(Map.get(result, "category"))
    bare_id = Map.get(result, "id", "?")
    {status, verdict_tags} = status_and_tags(result)
    responses = responses(Map.get(result, "rawResponse"))
    tags = verdict_tags ++ [answered_by_responses(responses)] ++ shape_tags(result, responses)

    %{
      id: "#{section}/#{bare_id}",
      section: section,
      title: Map.get(result, "description") || bare_id,
      status: status,
      detail: detail(result, tags),
      duration_ms: duration_ms(result),
      tags: tags
    }
  end

  # `MalformedInput` → `malformed-input`, so a section reads the way the
  # other suites' sections do and survives `Conformance.case_section/1`.
  @doc false
  def section(nil), do: "other"

  def section(category) when is_binary(category) do
    category
    |> String.replace(~r/([a-z0-9])([A-Z])/, "\\1-\\2")
    |> String.downcase()
  end

  defp status_and_tags(%{"scored" => false} = result) do
    {:skip, ["unscored", "verdict-" <> String.downcase(verdict(result))]}
  end

  defp status_and_tags(result) do
    case verdict(result) do
      "Pass" -> {:pass, []}
      "Fail" -> {:fail, []}
      "Warn" -> {:pass, ["warn"]}
      "Skip" -> {:skip, []}
      "Error" -> {:error, ["probe-error"]}
      other -> {:error, ["verdict-" <> String.downcase(other)]}
    end
  end

  defp verdict(result), do: Map.get(result, "verdict") || "Error"

  @doc false
  # Every response in a raw exchange, as `{status, stamped?}`. A sequence
  # case concatenates several; splitting them is what lets a status be
  # attributed to the end that actually sent it.
  #
  # The split anchors on the STATUS-LINE SHAPE rather than on a line
  # start: the signature of a desync is two responses to one request,
  # written back-to-back with nothing between them, and that is the case
  # most worth attributing correctly.
  #
  # A body can carry `GET / HTTP/1.1` — the echo and POST routes hand
  # smuggled requests back verbatim — but there the version is followed by
  # CRLF, not by a three-digit code, and this origin never echoes a
  # response.
  def responses(nil), do: []

  def responses(raw) when is_binary(raw) do
    @status_line
    |> Regex.split(raw, trim: true)
    |> Enum.filter(&Regex.match?(@status_line_at_start, &1))
    |> Enum.map(fn part ->
      head = part |> String.split(~r/\r?\n\r?\n/, parts: 2) |> hd()

      status =
        case Regex.run(~r/\AHTTP\/\d\.\d[ \t]+(\d{3})/, part) do
          [_, code] -> String.to_integer(code)
          nil -> nil
        end

      down = String.downcase(head)

      {status, String.contains?(down, origin_stamp()),
       not String.contains?(down, unframed_stamp())}
    end)
  end

  # `ProbeUpstream` stamps every response, so an unstamped one can only
  # have come from the proxy.
  defp answered_by_responses([]), do: "silent"

  defp answered_by_responses(responses) do
    case Enum.count(responses, fn {_status, stamped?, _framed?} -> stamped? end) do
      0 -> "refused"
      n when n == length(responses) -> "forwarded"
      _some -> "mixed"
    end
  end

  defp origin_stamp, do: "server: " <> ProbeUpstream.server_header()

  defp unframed_stamp, do: String.downcase(ProbeUpstream.framing_header()) <> ": uncertain"

  defp shape_tags(result, responses) do
    [
      if(Map.get(result, "connectionState") == "TimedOut", do: "hang"),
      if(sequence?(result), do: "sequence"),
      if(
        Enum.any?(responses, fn {status, stamped?, _framed?} ->
          stamped? and is_integer(status) and status >= 400
        end),
        do: "origin-refused"
      ),
      if(Enum.any?(responses, fn {_status, _stamped?, framed?} -> framed? == false end),
        do: "origin-unframed"
      )
    ]
    |> Enum.reject(&is_nil/1)
  end

  # The tool renders a multi-step case as `── step ──` sections inside the
  # raw request; there is no flag for it in the JSON.
  defp sequence?(result) do
    case Map.get(result, "rawRequest") do
      raw when is_binary(raw) -> String.contains?(raw, "──")
      _ -> false
    end
  end

  defp duration_ms(result) do
    case Map.get(result, "durationMs") do
      ms when is_integer(ms) -> ms
      ms when is_float(ms) -> round(ms)
      _ -> nil
    end
  end

  defp detail(result, tags) do
    [
      headline(result, tags),
      optional("note", Map.get(result, "behavioralNote")),
      optional("error", Map.get(result, "error")),
      optional("→", escape(Map.get(result, "rawRequest"))),
      optional("←", escape(Map.get(result, "rawResponse")))
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  defp headline(result, tags) do
    level =
      case Map.get(result, "rfcLevel") do
        nil -> nil
        "NotApplicable" -> nil
        other -> String.upcase(other)
      end

    got =
      [Map.get(result, "statusCode"), Map.get(result, "connectionState")]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(" ")

    [
      Enum.map_join(tags, "", &"[#{&1}]"),
      level,
      Map.get(result, "rfcReference"),
      "expected: #{Map.get(result, "expected") || "?"}",
      "got: #{if got == "", do: "nothing", else: got}"
    ]
    |> Enum.reject(&(is_nil(&1) or &1 == ""))
    |> Enum.join(" ")
  end

  defp optional(_label, nil), do: nil
  defp optional(_label, ""), do: nil
  defp optional(label, value), do: "#{label} #{value}"

  @doc false
  # CR, LF, tab and every other control byte rendered visibly: the raw
  # exchange is the whole point of a red case here, and a detail that
  # printed real newlines would hide exactly the bytes under test.
  def escape(nil), do: nil

  def escape(raw) when is_binary(raw) do
    raw
    |> binary_slice(0, @raw_detail_bytes)
    |> String.replace("\\", "\\\\")
    |> String.replace("\r", "\\r")
    |> String.replace("\n", "\\n")
    |> String.replace("\t", "\\t")
    |> String.replace(~r/[\x00-\x1f\x7f]/, fn <<byte>> ->
      "\\x" <> (byte |> Integer.to_string(16) |> String.pad_leading(2, "0"))
    end)
    |> then(&if(byte_size(raw) > @raw_detail_bytes, do: &1 <> " …", else: &1))
  end
end
