defmodule AlterneraProxy.Conformance.Waivers do
  @moduledoc """
  The register of **waived conformance cases** — cases a suite runs, reports,
  and deliberately does not count as failures.

  This module is the single source of truth. The runners read it; nothing else
  carries a waiver, and no waiver is applied from an env var or a run
  parameter, so a waived case cannot appear or disappear between two runs of
  the same commit.

  ## What a waiver is, and is not

  A waiver turns a case into a **skip carrying its reason**. It does not drop
  the case from the run: the suite keeps its full case count, so its totals
  stay directly comparable with the other door's and with every baseline
  recorded in `docs/CONFORMANCE_TESTING.md`, and the reason travels inside the
  report where a reader will actually meet it.

  A waiver is **not** the normal answer to a red case. Most deliberate reds in
  `docs/CONFORMANCE_FINDINGS.md` are left failing on purpose, because each is a
  behaviour we might yet change and a red line in a report is the cheapest
  reminder of that. See "Deliberate reds that are NOT waived" below — that list
  is part of this file's job.

  The bar for a waiver is one of:

    1. **The case cannot be green without making the proxy worse.** Two correct
       behaviours meet and the tool can only see one of them. `http2/3.5/2` is
       this: satisfying it means suppressing the `400` we answer to every
       unparseable request head.

    2. **The behaviour is a recorded decision with a named owner and a named
       trigger for revisiting it.** Not "we did not get to it" — a decision,
       with what stays open written down. `http2/5.1.2/1` is this.

  Anything else — a case that is merely inconvenient, flaky, or not yet
  understood — stays red. A flaky case is a bug in the harness or the proxy,
  and hiding it removes the only evidence.

  ## Rules for adding one

    * Say what the tool actually sends, and prefer captured bytes over the case
      title. Two of the explanations in this register were wrong the first time
      because they were reasoned from the title.
    * Name the finding in `docs/CONFORMANCE_FINDINGS.md` (`N5`, `N7`, …) and
      keep the long-form evidence there; the text here is what a reader sees in
      a report, so it must stand alone but stay readable.
    * Waive the narrowest thing that works. `http2/3.5/2` is waived on the
      FORWARD suite only, because the reverse listener genuinely passes it and
      blinding the one door that can see a case is the real loss.
    * If the waiver is a decision rather than a permanent fact, say so in the
      text, and say what would reopen it.

  ## Deliberate reds that are NOT waived, on purpose

  Listed so this file is the whole picture rather than half of it. Each is a
  behaviour we might still change, so each stays visible as a failing case:

    * The testssl `cert_extlifeSpan` finding — a decision, left visible.
      `cert_revocation` was on this list until 2026-08-25 and is now waived on
      the reverse suite only (N11): the certificate it grades is the suite's
      own, minted per run, and no listener change can give it revocation URIs.
      It stays scored on `testssl-ingress`, where the certificate is the
      operator's and the case still measures something.
  If any of those is ever settled as permanent, it belongs here — with the same
  evidence standard. `COMP-METHOD-CONNECT` was on that list until 2026-08-24
  and moved into the register under bar 1; see `@connect_is_the_point`.
  """

  @max_concurrent_streams """
  Waived (N5), and this one is a DECISION WE MAY HAVE TO REVISIT — not a case \
  that can never be green. We advertise SETTINGS_MAX_CONCURRENT_STREAMS (10 \
  initially) and do not enforce it per connection; h2spec opens one more stream \
  than we advertised and expects REFUSED_STREAM. Concurrency IS limited, by the \
  per-tenant AIMD StreamBudget, which answers REFUSED_STREAM on exhaustion — \
  the advertised value is the cooperative warning that budget broadcasts to \
  every H2 connection when it tightens, and clients pace new streams on it. \
  Per-connection enforcement WAS implemented and reverted the same day \
  (2026-07-10): counting claimed entries diverges from the client's own view of \
  open streams under bridge timing, and it refused tens of thousands of streams \
  from the COMPLIANT load-test client at Overload. Rejected on the way: \
  "stop advertising the setting so h2spec skips the case" — h2spec does skip it \
  when the value is absent, but removing it would delete a working throttle to \
  win a green tick (not advertising it once produced a 20k-instant-stream \
  REFUSED_STREAM storm; see load_test/support/http2_client.exs). WHAT STAYS \
  OPEN: a client spreading one connection's worth of promised streams across \
  many sockets stays inside the per-tenant budget while exceeding the \
  per-connection number we advertised — the promise-sum bypass. REVISIT if that \
  bypass is exploited, or when the accounting can track the client's view \
  exactly (+1 on a HEADERS that opens a stream, -1 when it ends: our END_STREAM \
  or either side's RST_STREAM). Hot-path code — it cannot ship without an \
  Overload http2 load run on BOTH payload sizes, and if that run shows refusals \
  the proxy gets fixed, never the load-test client.\
  """

  @invalid_connection_preface """
  Waived (N7). h2spec sends the literal bytes `INVALID CONNECTION PREFACE\\r\\n\\r\\n` \
  (captured 2026-08-24 against a logging listener — not inferred from the case \
  title) and accepts GOAWAY(PROTOCOL_ERROR) *or* a closed connection. Over plain \
  h2c the preface IS the protocol detection: `identify_protocol/1` selects \
  HTTP/2 only for an already-valid preface, so bytes that are not it carry \
  nothing saying the client meant HTTP/2. The forward door therefore reads them \
  as a malformed HTTP/1.1 request and answers 400 before closing — which is \
  exactly what F10 asked it to do — and h2spec parses those 71 response bytes as \
  a frame header and reports `unexpected EOF`. The reverse listener passes only \
  because ALPN already said `h2`, so it closes having sent nothing. Making this \
  green would mean suppressing the 400 for every unparseable request head, at \
  every door, to satisfy one case. Waived on the FORWARD suite only: the reverse \
  listener genuinely passes it.\
  """

  @connect_is_the_point """
  Waived (N4). Http11Probe sends `CONNECT example.com:443 HTTP/1.1` with a \
  matching `Host`, and scores anything but 400/405/501 or a close as a failure \
  — RFC 9110 §9.3.6, which is addressed to a SERVER that does not implement \
  tunnelling. We answer `200 Connection established`, because on the forward \
  proxy port CONNECT is not an unimplemented method, it is the port's entire \
  purpose: it is how every HTTPS request reaches us, and the same 200 is what \
  the MITM and passthrough paths are built on. The only way to make this case \
  green is to stop tunnelling. Waived on the FORWARD suite only — the reverse \
  listener does not tunnel, answers 405 for the same bytes, and genuinely \
  passes the case; waiving it there would blind the one door that can see it. \
  This is the same shape as the `http2/3.5/2` waiver: two correct behaviours \
  meet and a server-tester can only see one of them. It stays a permanent \
  fact rather than a decision to revisit — if it ever flips, something real \
  happened to CONNECT handling and the report should say so loudly.\
  """

  @endpoint_anchor_is_not_a_ca """
  Waived (N8). The trust anchor `testssl-ingress` hands to `--add-ca` is the \
  endpoint certificate itself — a self-signed leaf with `CA:FALSE`, minted at \
  boot by `SSL.EndpointCertificateProvisioner` and byte-identical (same SHA-256) \
  to what :8888 serves. testssl verifies with its BUNDLED OpenSSL 1.0.2, which \
  refuses a non-CA certificate as a trust anchor: `openssl verify -purpose \
  sslserver -CAfile anchor.pem served.pem` inside the scanner's container gives \
  `error 20 at 0 depth lookup: unable to get local issuer certificate`, while \
  OpenSSL 3 on the same two files says OK (reproduced 2026-08-24). Nothing the \
  listener does can change that: the anchor IS the served certificate. The only \
  ways to green are a different scanner binary (`--openssl /usr/bin/openssl` \
  would also change every legacy-protocol probe in the matrix) or minting the \
  endpoint leaf as a CA, which would be wrong. Waived on the INGRESS suite only: \
  `testssl-reverse` trusts a real `CA:TRUE` root and its chain check is the \
  meaningful one — it proves the listener served the intermediate it was given. \
  PRECONDITION: the runner applies this only when the served certificate IS \
  self-signed; an ingress serving a CA-issued certificate \
  (SECURE_INGRESS_CERTFILE) gets no anchor and no waiver — the chain is then \
  judged against testssl's bundles like any public server's.\
  """

  @zero_byte_continuation """
  Waived (N9). Autobahn 6.1.2 sends a TEXT frame with fin=0 and an empty \
  payload, then two empty CONTINUATION frames (the run's per-case report shows \
  txFrameStats opcode 1 x1, opcode 0 x2) and expects an empty message echoed \
  back. The peer behind the relay is our in-process echo fixture, served by \
  Bandit, and Bandit refuses the middle frame by design: \
  `bandit/lib/bandit/websocket/connection.ex` answers a zero-byte non-final \
  continuation with close 1008 "Received zero byte non-fin continuation frame" \
  (a fragment-flood guard; RFC 6455 does not forbid the frame). The relay \
  forwarded all three frames verbatim and forwarded the 1008 back, which is \
  exactly what the wire shows (rxFrameStats: one close frame, remote code 1008) \
  and exactly what a proxy should do — the score "failed by the wrong endpoint" \
  is aimed at the fixture. Every neighbouring fragmentation case (6.1.1, 6.1.3, \
  all of 5.*) is green. Waived on autobahn-server only: autobahn-client tests \
  our CLIENT role against Autobahn's own server, and no Bandit sits in that \
  path. REVISIT if the fixture moves off Bandit or Bandit drops the guard — \
  then this case measures the relay again and the waiver must go.\
  """

  @no_mlkem_key_share """
  Waived (N10). testssl reports "No KEMs offered" while BOTH TLS listeners \
  offer — and by default select — the hybrid post-quantum group \
  `X25519MLKEM768` (F28 moved the images to trixie/OpenSSL 3.5 to get it). \
  The tool is not too old: it ships a real X25519MLKEM768 key share \
  (`etc/tls_data.txt`, `TLS13_PUBLIC_KEY_SHARES[4588]`) and does its TLS 1.3 \
  work over its own sockets, not the bundled OpenSSL 1.0.2. What it does is \
  send a key share for a group numbered > 256 ONLY when that group is FIRST \
  in supported_groups (`[[ $i -gt 12 ]] && [[ $group -gt 256 ]] && continue`, \
  to keep the hello small), and its curve loop offers every not-yet-detected \
  curve at once in a fixed order beginning with legacy sect*/secp* curves we \
  do not support — which are therefore never removed, so an ML-KEM group is \
  never first and its key share never goes out. Offered only a classical key \
  share, we answer with a group we HAVE a share for. Measured 2026-08-24 with \
  `openssl s_client -msg`: `-groups X25519:X25519MLKEM768` gives ONE \
  ClientHello (no HelloRetryRequest) and a 122-byte ServerHello (32-byte \
  X25519 share); `-groups X25519MLKEM768:X25519` gives a 1210-byte ServerHello \
  (1088-byte ML-KEM ciphertext). The ONLY way to turn this case green is to \
  answer a classical key share with a HelloRetryRequest demanding ML-KEM — an \
  extra round trip on every handshake from every client that did not offer \
  one, to satisfy one probe's blind spot. That is bar 1: not green without \
  making the proxy worse. Waived on BOTH testssl suites, because both \
  listeners share the runtime's group list and neither can be seen by this \
  probe. REVISIT if testssl learns to put the ML-KEM share in a hello where \
  the group is not first: this case would then go green on its own, and the \
  waiver becomes a lie.\
  """

  @minted_cert_has_no_revocation """
  Waived (N11). testssl reports "Neither CRL nor OCSP URI provided" for the \
  reverse listener's certificate, and it is right — but the certificate is the \
  RUN'S OWN, minted seconds earlier by `Fixtures.generate_ca_signed_cert/1` \
  from a two-level CA that exists only for the duration of the scan. A locally \
  minted leaf carries no `crlDistributionPoints` and no `authorityInfoAccess` \
  because there is no CRL to point at and no responder to ask: publishing \
  either would mean standing up revocation infrastructure for a CA that is \
  discarded when the suite tears its fixtures down. Nothing the listener does \
  can change it — the listener serves whatever certificate the site was given, \
  and this one is the suite's. It is a permanent fact of the fixture, not a \
  decision: any real deployment serves a CA-issued certificate whose revocation \
  URIs come from that CA. Waived on the REVERSE suite only, because it is the \
  only endpoint that serves a fixture certificate — `testssl-ingress` scans the \
  operator's own endpoint certificate, where the same case carries real \
  information and stays scored. WHAT WOULD REOPEN IT: the reverse suite \
  learning to scan an operator-supplied certificate, at which point the case \
  measures that certificate and must count again.\
  """

  @chunk_size_trailing_ows """
  Waived (N6). The garden sends a chunk-size line with a trailing space \
  (`5 \\r\\n`) and we answer `400 Bad request - invalid chunked message \
  framing`; haproxy normalises the space away, nginx re-frames chunked to \
  Content-Length, and pound forwards the bytes verbatim. We are `[alone-strict]` \
  — alone, but in the strictest of the SAFE options: three of those four \
  behaviours are safe and pound's verbatim forward is the one that hands the \
  disagreement to the backend. Green here is only reachable by accepting what \
  RFC 9112 §7.1 excludes (`chunk-size = 1*HEXDIG`, no room for OWS), which is \
  the same byte the NORMATIVE suite scores as our pass \
  (`SMUG-CHUNK-SIZE-TRAILING-OWS`, in `http11probe-reverse`'s fixed set). So \
  satisfying the differential suite means failing the normative one — bar 1, and \
  a permanent fact rather than a decision to revisit. If this case ever flips to \
  a pass, the chunked decoder got looser and the report should say so loudly.\
  """

  @bare_lf_request_head """
  Waived (N1), and this one is a DECISION, not a permanent fact. \
  `GET / HTTP/1.1\\nHost: a\\nConnection: close\\n\\n` gets a `400` from us; \
  haproxy, nginx and pound all accept it and normalise the head to CRLF. RFC 9112 \
  §2.2 only PERMITS a recipient to accept bare LF, and the normative suite scores \
  it `Warn` — either answer is allowed — so conformance does not decide this one, \
  interop does. We refuse for a structural reason rather than a stylistic one: \
  the whole stack splits heads on CRLFCRLF \
  (`Http1Head.malformed_first_line?/1`), so an LF-only head would never complete \
  and the client would wait out the full head deadline for the same `400` it can \
  have immediately. Refusing fast beats refusing slowly. WHAT STAYS OPEN: clients \
  that three other proxies serve get a `400` from us. REVISIT if a real client is \
  reported working through nginx and breaking against us — that turns this from a \
  difference into a compatibility bug. The fix then is NOT leniency alone: \
  normalise LF to CRLF before the head-splitting boundary and re-emit \
  canonically (haproxy/nginx behaviour), never forward the odd bytes on. Shared \
  H1 grammar, so it lands at BOTH front doors at once.\
  """

  @waivers %{
    "autobahn-server" => %{
      "6.1.2" => @zero_byte_continuation
    },
    "testssl-ingress" => %{
      "serverDefaults/cert_chain_of_trust" => @endpoint_anchor_is_not_a_ca,
      "fs/FS_KEMs" => @no_mlkem_key_share
    },
    "testssl-reverse" => %{
      "fs/FS_KEMs" => @no_mlkem_key_share,
      "serverDefaults/cert_revocation" => @minted_cert_has_no_revocation
    },
    "h2spec-reverse" => %{
      "http2/5.1.2/1" => @max_concurrent_streams
    },
    "h2spec-forward" => %{
      "http2/5.1.2/1" => @max_concurrent_streams,
      "http2/3.5/2" => @invalid_connection_preface
    },
    "http11probe-forward" => %{
      "compliance/COMP-METHOD-CONNECT" => @connect_is_the_point
    },
    # Both doors, because both refuse the same bytes for the same reason and
    # the suites' totals are meant to be compared with each other.
    "http-garden-reverse" => %{
      "ours/trailing-space-chunk-size" => @chunk_size_trailing_ows,
      "trophy/16-bare-lf-head" => @bare_lf_request_head
    },
    "http-garden-forward" => %{
      "ours/trailing-space-chunk-size" => @chunk_size_trailing_ows,
      "trophy/16-bare-lf-head" => @bare_lf_request_head
    }
  }

  @doc """
  The waived cases for `suite`, as `%{case_id => reason}`. Empty for a suite
  that waives nothing — which is most of them.
  """
  @spec for_suite(String.t()) :: %{String.t() => String.t()}
  def for_suite(suite), do: Map.get(@waivers, suite, %{})

  @doc """
  Every waiver, keyed by suite id. For rendering the register somewhere a
  reader will find it (an operator doc, the Conformance tab) without copying
  the reasons and letting them drift.
  """
  @spec all() :: %{String.t() => %{String.t() => String.t()}}
  def all, do: @waivers

  @doc """
  The reason `case_id` is waived in `suite`, or `nil` when it is not waived.
  """
  @spec reason(String.t(), String.t()) :: String.t() | nil
  def reason(suite, case_id), do: suite |> for_suite() |> Map.get(case_id)
end
