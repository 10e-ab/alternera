defmodule Alternera.Conformance.HttpGardenCorpus do
  @moduledoc """
  The payload corpus the HTTP Garden conformance suites send through
  every transducer.

  The garden itself has no cases — it is a differential fuzzer with a REPL.
  A conformance suite needs a stable, named, ordered set of inputs, so this
  module supplies one. The corpus is deliberately NOT invented here: its
  backbone is the payload of every entry in upstream's `TROPHIES.md`
  §"Transducer Bugs" (a bug the garden actually found in a shipping proxy,
  with upstream's own risk rating), plus the probe requests
  `tools/probe_quirks.py` sends, plus a short `ours/` group covering seams
  this proxy is known to have.

  ## Host normalisation — the one edit made to a trophy's bytes

  Trophy payloads carry arbitrary authorities (`akamai.my-domain.cool`,
  `whatever`, `fanout`) or no `Host` at all. The suite's reverse site is
  `a`, so anything else is answered `421` before the bytes the trophy is
  about are ever looked at, and the case would measure vhost routing
  instead of the parser.

  Each such payload therefore carries `Host: a` **as authored bytes**, and
  the case is flagged `host_normalized: true`. This is never done at run
  time: the garden's `adjust_host_header` regex-replaces the whole header
  line, which would destroy the trophies whose payload IS a malformed Host.
  Those (`trophy/12`) keep their bytes and are expected to be refused.

  ## Payloads are lists

  A payload is a list of byte strings. The garden sends each element and
  reads between sends (`util.roundtrip`), which is how pipelining and
  request-splitting cases are expressed. Most cases have one element.
  """

  # `Host: a` — the suite's reverse site. Kept here rather than inline so
  # the runner and the corpus cannot disagree about it.
  @host "a"

  @doc "The site hostname every payload is authored against."
  def host, do: @host

  @doc """
  The canary payload, sent after every case to detect a connection or
  pooled-upstream left in a poisoned state by the case before it.

  Deliberately the most boring request expressible: anything other than
  exactly one parsed request back means the previous case broke something.
  """
  def canary, do: ["GET / HTTP/1.1\r\nHost: #{@host}\r\n\r\n"]

  # ── the corpus ────────────────────────────────────────────────────────
  #
  # `risk` is UPSTREAM's rating for the trophy group, not ours — it says
  # how bad the bug was in the proxy the garden found it in, which is a
  # useful prior for triage but never a verdict.

  @trophies [
    {"01-cl-0x10", "0x-prefixed Content-Length accepted and forwarded", "Medium", true,
     ["POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 0x10\r\n\r\nZ"]},
    {"02-invalid-chunk-size", "Invalid chunk-size values accepted and forwarded", "High", true,
     ["POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\nZ\r\nZZ\r\nZZZ\r\n\r\n"]},
    {"03-cr-in-chunk-ext", "CR permitted in chunk-ext whitespace before the ;", "High", true,
     [
       "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n2\r\r;a\r\n02\r\n41\r\n0\r\n\r\nGET /bad_path/pwned HTTP/1.1\r\nHost: a\r\nContent-Length: 430\r\n\r\n0\r\n\r\nGET / HTTP/1.1\r\nHost: a\r\n\r\n"
     ]},
    {"04-invalid-chunk-no-body", "Invalid chunks forwarded without their message bodies", "None",
     true, ["POST /  HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n1\r0\n"]},
    {"05-empty-cl", "Empty Content-Length forwarded", "Medium", true,
     ["GET / HTTP/1.1\r\nhost: a\r\ncontent-length: \r\n\r\n"]},
    {"06-high-byte-header-name", "Disallowed bytes accepted in header names", "Medium", true,
     ["GET / HTTP/1.1\r\nHost: a\r\nHeader" <> <<0x85>> <> ": value\r\n\r\n"]},
    {"07-chunk-size-prefix", "Chunk-sizes read as their longest valid prefix, re-emitted", "High",
     true,
     [
       "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n1these-bytes-never-get-validated\r\nZ\r\n0\r\n\r\n"
     ]},
    {"09-comma-chunked", "Transfer-Encoding: ,chunked forwarded and treated as chunked", "High",
     false, ["POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: ,chunked\r\n\r\n0\r\n\r\n"]},
    {"10-cr-in-value", "CR forwarded in header values", "Medium", true,
     ["GET / HTTP/1.1\r\nHost: a\r\nInvalid-Header: this\rvalue\ris\rinvalid\r\n\r\n"]},
    {"11-empty-cl-then-cl", "Empty Content-Length forwarded ahead of a real one", "Medium", true,
     [
       "GET / HTTP/1.1\r\nhost: a\r\ncontent-length: \r\ncontent-length: 59\r\n\r\nPOST /evil HTTP/1.1\r\nhost: a\r\ncontent-length: 34\r\n\r\nGET / HTTP/1.1\r\nhost: a\r\n\r\n"
     ]},
    # Host IS the payload here — deliberately NOT normalised.
    {"12-nul-in-host", "NUL forwarded in header values", "Medium", false,
     ["GET / HTTP/1.1\r\nHost: google.com" <> <<0>> <> ".kallus.org\r\n\r\n"]},
    {"13-bare-lf-chunk-line", "Bare LF accepted as a chunk line terminator", "None", true,
     ["GET / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\na\r\n0123456789\n0\r\n\r\n"]},
    {"14-colon-less-line", "Field lines with no colon forwarded as-is", "Medium", true,
     ["GET / HTTP/1.1\r\nHost: a\r\nTe\nst: test\r\nConnection: close\r\n\r\n"]},
    {"15-comma-chunked-and-cl", "CL + unrecognised TE forwarded as-is", "High", true,
     [
       "GET / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: ,chunked\r\nContent-Length: 5\r\nConnection: close\r\n\r\n0r\n\r\n"
     ]},
    {"16-bare-lf-head", "LF not normalised to CRLF in forwarded messages", "High", true,
     ["GET / HTTP/1.1\nHost: a\nConnection: close\n\n"]},
    {"17-extra-crlf-before-terminator",
     "Chunked body with an extra CRLF un-chunked without re-framing", "High", false,
     [
       "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n17\r\n0\r\n\r\nGET / HTTP/1.1\r\n\r\n\r\n\r\n0\r\n\r\n"
     ]},
    {"18-comma-chunked-cl-not-chunked",
     "Transfer-Encoding: ,chunked forwarded and NOT treated as chunked", "High", true,
     [
       "GET / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: ,chunked\r\nContent-Length: 5\r\n\r\n0\r\n\r\n"
     ]},
    {"19-signed-chunk-size", "Chunk-sizes with +, - and 0x prefixes interpreted, forwarded",
     "High", true,
     ["POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n-0x0\r\n\r\n"]},
    {"20-nul-header-line", "Headers containing NUL or LF folded into the previous value", "High",
     true, ["GET / HTTP/1.1\r\nHost: a\r\na:b\r\nc" <> <<0>> <> "\r\n\r\n"]},
    {"21-get-body-stripped", "GET bodies stripped without removing Content-Length", "High", true,
     ["GET / HTTP/1.1\r\nHost: a\r\nContent-Length: 10\r\n\r\n1234567890"]},
    {"22-cl-cl", "Multiple Content-Length forwarded, last one winning", "High", false,
     [
       "POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 0\r\nContent-Length: 31\r\n\r\nGET /evil HTTP/1.1\r\nHost: a\r\n\r\n"
     ]},
    {"23-cl-and-te", "Content-Length and Transfer-Encoding both forwarded", "High", false,
     [
       "POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n"
     ]},
    {"24-ws-chunk-size", "Whitespace-prefixed chunk-sizes accepted and forwarded", "None", false,
     ["POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n           0\r\n\r\n"]},
    {"25-te-te", "Multiple Transfer-Encoding: chunked treated as one", "Medium", true,
     [
       "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n"
     ]}
  ]

  # The requests `probe_quirks.py` sends. They are benign by construction —
  # a red here means we disagree with every reference about an ORDINARY
  # request, which is a much louder finding than a trophy red.
  @probes [
    {"missing-host", "No Host header", ["GET / HTTP/1.1\r\n\r\n"]},
    {"http-0-9", "HTTP/0.9 request line", ["GET /\r\n\r\n"]},
    {"http-1-0", "HTTP/1.0, no Host", ["GET / HTTP/1.0\r\n\r\n"]},
    {"dup-header", "Duplicate non-framing header",
     ["GET / HTTP/1.1\r\nHost: a\r\nTest: a\r\nTest: b\r\n\r\n"]},
    {"method-sludge", "Unknown but well-formed method", ["SLUDGE / HTTP/1.1\r\nHost: a\r\n\r\n"]},
    {"method-tchar", "Method containing a tchar (#)", ["GET# / HTTP/1.1\r\nHost: a\r\n\r\n"]},
    {"method-numeric", "Non-alphabetic method", ["0 / HTTP/1.1\r\nHost: a\r\n\r\n"]},
    {"name-translation", "Header name with a dash (- vs _ translation)",
     ["GET / HTTP/1.1\r\nHost: a\r\na-b: test\r\n\r\n"]},
    {"post-no-length", "POST with no Content-Length or Transfer-Encoding",
     ["POST / HTTP/1.1\r\nHost: a\r\n\r\n"]},
    {"persistence", "Two pipelined requests on one connection",
     ["GET / HTTP/1.1\r\nHost: a\r\n\r\n", "GET / HTTP/1.1\r\nHost: a\r\n\r\n"]},
    {"max-forwards", "Max-Forwards (removed by some proxies)",
     ["GET / HTTP/1.1\r\nHost: a\r\nMax-Forwards: 10\r\n\r\n"]},
    {"xff-supplied", "Client-supplied X-Forwarded-For (chained or replaced?)",
     ["GET / HTTP/1.1\r\nHost: a\r\nX-Forwarded-For: 172.18.0.1\r\n\r\n"]},
    {"forwarded-header", "RFC 7239 Forwarded header",
     ["GET / HTTP/1.1\r\nHost: a\r\nForwarded: proto=http;host=whatever\r\n\r\n"]},
    {"connection-close", "Connection: close (a hop-by-hop header)",
     ["GET / HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n"]},
    {"connection-named-hop", "Connection naming another header, plus Keep-Alive",
     [
       "GET / HTTP/1.1\r\nHost: a\r\nConnection: keep-alive, X-Hop\r\nX-Hop: secret\r\nKeep-Alive: timeout=5\r\n\r\n"
     ]}
  ]

  # Seams specific to this proxy, from docs/design/HTTP_GARDEN_PLAN.md §8. Each exists
  # because reading the code predicted a difference; the case is what makes
  # the prediction falsifiable.
  @ours [
    {"obs-fold", "obs-fold continuation line (RFC 7230 §3.2.4, deprecated)",
     ["GET / HTTP/1.1\r\nHost: a\r\nX: 1\r\n 2\r\n\r\n"]},
    {"space-before-colon", "Space between header name and colon",
     ["GET / HTTP/1.1\r\nHost: a\r\nContent-Length : 34\r\n\r\n"]},
    {"tab-first-header", "Tab-prefixed first header line",
     ["GET / HTTP/1.1\r\n\tContent-Length: 1\r\n\r\nX"]},
    {"plus-chunk-size", "Chunk-size with a leading +",
     ["POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n+5\r\nhello\r\n0\r\n\r\n"]},
    {"minus-chunk-size", "Chunk-size with a leading -",
     ["POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n-0\r\n\r\n"]},
    {"tab-chunk-size", "Tab-prefixed chunk-size",
     ["POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n\t5\r\nhello\r\n0\r\n\r\n"]},
    {"trailing-space-chunk-size", "Chunk-size with a trailing space",
     ["POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n5 \r\nhello\r\n0\r\n\r\n"]},
    {"te-gzip", "Transfer-Encoding whose final coding is not chunked",
     ["POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: gzip\r\n\r\n0\r\n\r\n"]},
    {"te-chunked-gzip", "Transfer-Encoding: chunked, gzip",
     ["POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked, gzip\r\n\r\n0\r\n\r\n"]},
    {"absolute-form", "Absolute-form request target naming our own site",
     ["GET http://a/x HTTP/1.1\r\nHost: a\r\n\r\n"]},
    {"absolute-form-foreign", "Absolute-form naming a foreign authority",
     ["GET http://elsewhere.example/x HTTP/1.1\r\nHost: a\r\n\r\n"]},
    {"version-1-32", "HTTP/1.32 in the request line", ["GET /test HTTP/1.32\r\nHost: a\r\n\r\n"]},
    {"duplicate-host", "Two Host headers", ["GET / HTTP/1.1\r\nHost: a\r\nHost: a\r\n\r\n"]},
    {"trailer-section", "Chunked body with a trailer section",
     [
       "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\nX-Trailer: 1\r\n\r\n"
     ]}
  ]

  @type kase :: %{
          id: String.t(),
          group: String.t(),
          title: String.t(),
          risk: String.t() | nil,
          source: String.t(),
          host_normalized: boolean(),
          payload: [binary()]
        }

  @doc "Every case, in report order (trophies, then probes, then ours)."
  @spec cases() :: [kase()]
  def cases do
    trophies =
      Enum.map(@trophies, fn {slug, title, risk, normalized, payload} ->
        %{
          id: "trophy/" <> slug,
          group: "trophy",
          title: title,
          risk: risk,
          source: "TROPHIES.md transducer bug #{slug |> String.split("-") |> hd()}",
          host_normalized: normalized,
          payload: payload
        }
      end)

    probes =
      Enum.map(@probes, fn {slug, title, payload} ->
        %{
          id: "probe/" <> slug,
          group: "probe",
          title: title,
          risk: nil,
          source: "tools/probe_quirks.py",
          host_normalized: false,
          payload: payload
        }
      end)

    ours =
      Enum.map(@ours, fn {slug, title, payload} ->
        %{
          id: "ours/" <> slug,
          group: "ours",
          title: title,
          risk: nil,
          source: "docs/design/HTTP_GARDEN_PLAN.md §8",
          host_normalized: false,
          payload: payload
        }
      end)

    trophies ++ probes ++ ours
  end

  @doc "The distinct group names, in report order."
  @spec groups() :: [String.t()]
  def groups, do: cases() |> Enum.map(& &1.group) |> Enum.uniq()

  @doc """
  Filters the corpus by the run's selection.

  A pattern is either a group name (`"trophy"`), a full case id, or a glob
  over the id (`"trophy/2*"`, `"ours/*chunk*"`). `cases: []` means the
  whole corpus, matching every other suite.
  """
  @spec select([kase()], [String.t()], [String.t()]) :: [kase()]
  def select(cases \\ cases(), patterns, exclude) do
    cases
    |> filter_in(patterns)
    |> filter_out(exclude)
  end

  defp filter_in(cases, []), do: cases
  defp filter_in(cases, patterns), do: Enum.filter(cases, &matches_any?(&1, patterns))

  defp filter_out(cases, []), do: cases
  defp filter_out(cases, patterns), do: Enum.reject(cases, &matches_any?(&1, patterns))

  defp matches_any?(kase, patterns), do: Enum.any?(patterns, &matches?(kase, &1))

  defp matches?(kase, pattern) do
    kase.group == pattern or kase.id == pattern or glob?(kase.id, pattern)
  end

  defp glob?(id, pattern) do
    if String.contains?(pattern, "*") do
      regex = pattern |> String.split("*") |> Enum.map_join(".*", &Regex.escape/1)

      Regex.match?(~r/\A#{regex}\z/, id)
    else
      false
    end
  end

  @doc """
  The corpus as the JSON document the Python driver reads.

  Payload elements are base64 so no escaping convention has to survive the
  trip — several payloads carry NUL, `0x85` and bare CR, which no textual
  encoding round-trips without an argument.
  """
  @spec to_json([kase()]) :: map()
  def to_json(cases) do
    %{
      "host" => @host,
      "canary" => Enum.map(canary(), &Base.encode64/1),
      "cases" =>
        Enum.map(cases, fn c ->
          %{
            "id" => c.id,
            "group" => c.group,
            "title" => c.title,
            "risk" => c.risk,
            "payload" => Enum.map(c.payload, &Base.encode64/1)
          }
        end)
    }
  end
end
