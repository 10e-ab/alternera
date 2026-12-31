defmodule Alternera.Proxy.Streaming.Termination do
  @moduledoc """
  THE vocabulary for how an exchange ended (feature 038): who ended it
  (`termination`), where (`termination_phase`) and why (`termination_reason`).

  Every recording path hands `Streaming.Recording` a *termination*,
  `{termination, reason}`, built here from the term the codec already holds —
  a socket error, an H2 RST_STREAM code, a bridge translator's summary reason,
  a refusal kind. There is NO value for the normal case: an exchange that
  completed has no termination at all, and the column is NULL — the way
  HAProxy spells a normal session `--`. The resource's
  `one_of` constraints, the monitor filter, the MCP argument and the operator
  doc all read these lists, and `termination_test.exs` pins them: a new reason
  is added HERE first, deliberately, never at an emit site.

  The status code is deliberately NOT part of this vocabulary. It stays
  whatever status line the client actually received (the upstream's, or one
  the proxy synthesized) and is nil when nothing was ever sent — no nginx-
  style 499 that would destroy the real upstream status.

  `classify/1` never raises: a term it does not know becomes
  `{:proxy_error, :unclassified}` and is logged, so a new emit site that
  forgets to add its term shows up in the row AND the log instead of being
  silently mislabelled.
  """

  require Logger

  @type termination :: :client_aborted | :upstream_aborted | :proxy_refused | :proxy_error
  @type phase :: :request_body | :awaiting_response_head | :response_body
  @type reason :: atom()

  @typedoc "What a codec hands `Recording`; `nil` when the exchange completed."
  @type t :: {termination(), reason() | nil}

  @terminations [:client_aborted, :upstream_aborted, :proxy_refused, :proxy_error]
  @phases [:request_body, :awaiting_response_head, :response_body]

  # RFC 9113 §7 error codes, in code order. Index = code.
  @rst_code_names ~w(
    no_error protocol_error internal_error flow_control_error settings_timeout
    stream_closed frame_size_error refused_stream cancel compression_error
    connect_error enhance_your_calm inadequate_security http_1_1_required
  )a

  @rst_reasons Enum.map(@rst_code_names, &:"rst_stream_#{&1}") ++ [:rst_stream_unknown]

  @client_reasons [
                    :inbound_closed,
                    :inbound_send_failed,
                    :inbound_recv_failed,
                    :inbound_body_timeout,
                    :inbound_body_too_slow
                  ] ++ @rst_reasons

  @upstream_reasons [
    :upstream_closed,
    :upstream_reset,
    :upstream_timeout,
    :upstream_unreachable,
    :upstream_tls_error,
    :upstream_goaway,
    :upstream_protocol_error,
    :upstream_send_failed
  ]

  # The proxy said no, and said it properly: a complete 400/403/404/413/503
  # the client received in full, or a reset the protocol mandates.
  # `no_upstream` is the 404 of an answer-only reverse site (no upstream)
  # for a request no pipeline answered. `unauthenticated` is the 401 of a
  # reverse site that signs clients in, for a request without a key that
  # signs in (`Proxy.ReverseSignIn`), and `sign_in_blocked` its 429 to an
  # address `AuthRateLimiter` blocked after too many that did not.
  # `source_not_allowed` is its 403 to a client that signed in from an
  # address outside its client's allowed networks
  # (`Proxy.ClientNetworks`).
  # `rate_limited` and `quota_exceeded` are the 429 of a client over its
  # usage plan's rate or quota (`Proxy.ClientLimits`). `loop_detected` is
  # the 508 of a reverse request that has been round the proxy too often
  # (`Proxy.Hops`). `draft_not_accepted` is a call whose `Alternera-Draft`
  # header was refused (`Proxy.DraftCall`). `refused_address` is the SSRF guard
  # refusing the address a dial would reach (loopback, private, link-local,
  # metadata, reserved); it is its own reason, not `refused_policy`, because
  # the monitor tells the operator how to allow it. The `simulation_` ones
  # are the 502 of a simulation run's call (`Proxy.Simulated`): nothing in the
  # run answers it, its host is not allowed, it would change something and the
  # rule does not let writes through, its host's rate stayed reached, or the
  # run is over. `simulation_login` is a request on a run's login that is none
  # of the run's (`Simulated.outside_run?/2`), answered 403. Correct
  # behaviour, deliberately NOT filed with the malfunctions below — a rate
  # limit doing its job must not read as a proxy bug in the monitor.
  @proxy_refused_reasons [
    :request_framing,
    :request_too_large,
    :refused_policy,
    :refused_address,
    :refused_capacity,
    :protocol_error,
    :no_upstream,
    :unauthenticated,
    :sign_in_blocked,
    :source_not_allowed,
    :rate_limited,
    :quota_exceeded,
    :loop_detected,
    :draft_not_accepted,
    :simulation_no_answer,
    :simulation_no_recording,
    :simulation_host,
    :simulation_write,
    :simulation_rate,
    :simulation_over,
    :simulation_login
  ]

  # The proxy failed or gave up. Nothing was decided: `idle_timeout` is us
  # abandoning a stalled connection, `pipeline_failed` a streamed body step
  # failing after part of the body went out, and `unclassified` is a term
  # this module does not know yet.
  @proxy_error_reasons [
    :idle_timeout,
    :internal_error,
    :pipeline_failed,
    :unclassified
  ]

  @reasons @client_reasons ++
             @upstream_reasons ++ @proxy_refused_reasons ++ @proxy_error_reasons

  @spec terminations() :: [termination()]
  def terminations, do: @terminations

  @spec phases() :: [phase()]
  def phases, do: @phases

  @doc "The full bounded reason vocabulary, client reasons first, then upstream, then proxy."
  @spec reasons() :: [reason()]
  def reasons, do: @reasons

  @doc """
  Whether a stored termination says the exchange completed. There is no
  `:completed` value — completion is the absence of a termination, which is
  also what every row recorded before this feature carries. No backfill was
  ever needed (retention drops whole partitions).
  """
  @spec completed?(termination() | nil) :: boolean()
  def completed?(nil), do: true
  def completed?(_), do: false

  @doc "The termination a reason belongs to."
  @spec termination_for(reason()) :: termination()
  def termination_for(reason) when reason in @client_reasons, do: :client_aborted
  def termination_for(reason) when reason in @upstream_reasons, do: :upstream_aborted
  def termination_for(reason) when reason in @proxy_refused_reasons, do: :proxy_refused
  def termination_for(reason) when reason in @proxy_error_reasons, do: :proxy_error

  @doc """
  Which phase a terminated exchange was in, from whether a response head
  had been captured from upstream. Codecs that know better (an H1 request pump
  that was still reading the upload) pass `termination_phase: :request_body` in the
  recording ctx instead, which wins over this derivation.
  """
  @spec phase(head_captured? :: boolean()) :: phase()
  def phase(false), do: :awaiting_response_head
  def phase(true), do: :response_body

  @doc "The reason for an H2 RST_STREAM the CLIENT sent, from its error code."
  @spec rst_reason(non_neg_integer()) :: reason()
  def rst_reason(code) when is_integer(code) and code >= 0 and code < length(@rst_code_names) do
    :"rst_stream_#{Enum.at(@rst_code_names, code)}"
  end

  def rst_reason(_code), do: :rst_stream_unknown

  @doc """
  Classify the term a codec holds at an emit site into a termination.

  Accepts an already-built termination (passes through), a bare vocabulary
  reason, or any of the error terms the codecs produce (see the table in
  `termination_test.exs`). Anything else is `{:proxy_error, :unclassified}`
  plus a warning naming the term.
  """
  @spec classify(term() | nil) :: t() | nil
  # No term at all: the exchange completed. Must precede the fallback, or a
  # completed exchange would be logged and stored as `:unclassified`.
  def classify(nil), do: nil

  # Already a termination.
  def classify({kind, reason} = termination)
      when kind in @terminations and (is_nil(reason) or reason in @reasons),
      do: termination

  # A bare vocabulary reason.
  def classify(reason) when reason in @reasons and reason != :unclassified,
    do: {termination_for(reason), reason}

  # ── client side ────────────────────────────────────────────────────────
  def classify({:inbound_closed, _}), do: {:client_aborted, :inbound_closed}
  def classify({:inbound_send_failed, _}), do: {:client_aborted, :inbound_send_failed}
  def classify({:inbound_recv_failed, _}), do: {:client_aborted, :inbound_recv_failed}
  def classify(:inbound_goaway), do: {:client_aborted, :inbound_closed}
  def classify({:rst_stream, code}) when is_integer(code), do: {:client_aborted, rst_reason(code)}

  # ── upstream side ──────────────────────────────────────────────────────
  # Bare socket reasons at the emit sites are always the UPSTREAM socket: the
  # codecs wrap inbound-side failures (`{:inbound_*, _}`) before they get here.
  def classify(:closed), do: {:upstream_aborted, :upstream_closed}
  def classify(:tls_closed), do: {:upstream_aborted, :upstream_closed}
  def classify(:enotconn), do: {:upstream_aborted, :upstream_closed}
  def classify({:upstream_closed, _}), do: {:upstream_aborted, :upstream_closed}
  def classify({:holder_down, _}), do: {:upstream_aborted, :upstream_closed}
  def classify(:econnreset), do: {:upstream_aborted, :upstream_reset}
  def classify(:epipe), do: {:upstream_aborted, :upstream_reset}
  def classify({:aborted, _}), do: {:upstream_aborted, :upstream_reset}
  def classify(:timeout), do: {:upstream_aborted, :upstream_timeout}
  # The H2->H1 translator's wait for the response head ran out.
  def classify(:recv_timeout), do: {:upstream_aborted, :upstream_timeout}
  def classify(:etimedout), do: {:upstream_aborted, :upstream_timeout}
  def classify(:connect_timeout), do: {:upstream_aborted, :upstream_timeout}
  def classify(:settings_timeout), do: {:upstream_aborted, :upstream_timeout}
  def classify(:backpressure_timeout), do: {:upstream_aborted, :upstream_timeout}
  def classify(:econnrefused), do: {:upstream_aborted, :upstream_unreachable}
  def classify(:nxdomain), do: {:upstream_aborted, :upstream_unreachable}
  # The SSRF guard resolves the name before the dial, so a name that does
  # not resolve arrives as its refusal; the upstream is unreachable, not
  # refused by policy (`UpstreamFailure.describe/1` reads it the same way).
  def classify({:ssrf_blocked, :dns_resolution_failed}),
    do: {:upstream_aborted, :upstream_unreachable}

  def classify(:ehostunreach), do: {:upstream_aborted, :upstream_unreachable}
  def classify(:enetunreach), do: {:upstream_aborted, :upstream_unreachable}
  # F14: the cleartext origin answered the h2c preface with HTTP/1.x. It is
  # reachable; it speaks another protocol than the one dialled. Recorded
  # only where the codec could not bridge (H2 → H1 bridge `:disabled`, or no
  # HTTP/1.1 outbound on the H1 door's H1 → H2 path).
  def classify(:h2c_answered_http1), do: {:upstream_aborted, :upstream_protocol_error}

  def classify({:alpn_no_h2_cached, :h2c_answered_http1}),
    do: {:upstream_aborted, :upstream_protocol_error}

  def classify({:alpn_no_h2_cached, _}), do: {:upstream_aborted, :upstream_unreachable}
  def classify({:tls_alert, _}), do: {:upstream_aborted, :upstream_tls_error}
  def classify({:tls_verification_failed, _}), do: {:upstream_aborted, :upstream_tls_error}
  def classify({:tls_opts_unavailable, _}), do: {:upstream_aborted, :upstream_tls_error}
  def classify({:client_cert_rejected, _, _}), do: {:upstream_aborted, :upstream_tls_error}
  def classify({:client_cert_required, _}), do: {:upstream_aborted, :upstream_tls_error}
  def classify({:client_identity_changed, _, _, _}), do: {:upstream_aborted, :upstream_tls_error}
  def classify(:goaway), do: {:upstream_aborted, :upstream_goaway}
  def classify({:goaway_refused, _}), do: {:upstream_aborted, :upstream_goaway}
  def classify({:upstream_framing, _}), do: {:upstream_aborted, :upstream_protocol_error}
  def classify(:invalid_chunk_size), do: {:upstream_aborted, :upstream_protocol_error}

  # The H1->H2 translator's response-framing refusals, every one the
  # upstream's: an END_STREAM short of or past the declared content-length
  # (past it is caught before the extra bytes are sent), DATA before HEADERS
  # or on a bodyless response, a 1xx HEADERS with END_STREAM. One reason for
  # all of them, as for a bad H1 chunk; the translator logs which it was and
  # the row keeps the advertised and delivered byte counts.
  def classify({:response_content_length_mismatch, _expected, _actual}),
    do: {:upstream_aborted, :upstream_protocol_error}

  def classify({:protocol_violation, {:response_content_length_overflow, _expected, _total}}),
    do: {:upstream_aborted, :upstream_protocol_error}

  def classify({:protocol_violation, violation})
      when violation in [
             :data_before_headers,
             :data_on_no_body_stream,
             :interim_response_with_end_stream
           ],
      do: {:upstream_aborted, :upstream_protocol_error}

  # An H2 RST_STREAM the UPSTREAM sent. Deliberately a different term from
  # `{:rst_stream, _}` above, which always means the client cancelled: on the
  # H1->H2 bridge the client speaks HTTP/1.1 and cannot reset a stream at all,
  # so routing an upstream reset through the client clause would blame the
  # wrong side. The RFC 9113 §7 code names are NOT reused here — they are
  # client reasons — but the framing-shaped codes earn the more specific
  # `:upstream_protocol_error`. The raw code is logged at the emit site.
  def classify({:upstream_rst_stream, code}) when is_integer(code),
    do: {:upstream_aborted, upstream_rst_reason(code)}

  def classify({:send_error, _}), do: {:upstream_aborted, :upstream_send_failed}
  def classify({:upstream_send_failed, _}), do: {:upstream_aborted, :upstream_send_failed}

  # Wrappers `UpstreamFailure.describe/1` also unwraps. A TLS-connect wrapper
  # is already as specific as the vocabulary gets, whatever it wraps
  # (`{:tls_alert, _}`, `{:options, _}`, `:ssl_not_started`, ...), so the inner
  # term is not consulted at all — running it through `classify/1` would emit a
  # bogus "unclassified termination" warning for every non-alert inner reason.
  def classify({:tls_connect_failed, _inner}), do: {:upstream_aborted, :upstream_tls_error}

  def classify({:connect_failed, inner}), do: unwrap_dial(inner)
  def classify({:pool_acquire, inner}), do: unwrap_dial(inner)
  # The H1->H2 bridge's holder could not be opened; the inner term is the
  # holder's own dial failure (an SSRF refusal, a TLS alert, a refused
  # connection) and says everything.
  def classify({:holder_acquire_failed, inner}), do: classify(inner)

  # ── proxy refused ──────────────────────────────────────────────────────
  def classify({:client_framing, _}), do: {:proxy_refused, :request_framing}
  # A streaming pipeline step could not read the client's body (JSON that
  # breaks off partway, `Pipelines.Runner.stream_body_failure?/1`).
  def classify({:stream_filter_failed, _}), do: {:proxy_refused, :request_framing}
  # ... or the upstream's: the response is cut off.
  def classify({:upstream_body_unreadable, _}), do: {:upstream_aborted, :upstream_protocol_error}
  def classify({:malformed_request, _}), do: {:proxy_refused, :request_framing}
  def classify({:content_length_overflow, _, _}), do: {:proxy_refused, :request_framing}
  def classify({:content_length_underflow, _, _}), do: {:proxy_refused, :request_framing}
  # A port out of range is refused before the allowlist is consulted, so
  # allowing the host would not help: a policy refusal, not an address one.
  def classify({:draft_header, _}), do: {:proxy_refused, :draft_not_accepted}
  def classify({:ssrf_blocked, :invalid_port}), do: {:proxy_refused, :refused_policy}
  def classify({:ssrf_blocked, _}), do: {:proxy_refused, :refused_address}
  # The reverse door's self-loop guard (`SelfLoopGuard`): an
  # upstream that is this proxy's own listener. Not an address the
  # allowlist can open, so not `refused_address`.
  def classify({:self_loop, _host, _port}), do: {:proxy_refused, :refused_policy}
  def classify(:no_capacity), do: {:proxy_refused, :refused_capacity}
  def classify(:pool_full), do: {:proxy_refused, :refused_capacity}
  def classify(:body_too_large), do: {:proxy_refused, :request_too_large}

  # ── proxy failed ───────────────────────────────────────────────────────
  def classify(:stale_timeout), do: {:proxy_error, :idle_timeout}
  def classify(:graceful_shutdown), do: {:proxy_error, :internal_error}
  def classify({:crash, _}), do: {:proxy_error, :internal_error}
  def classify({:translator_down, _}), do: {:proxy_error, :internal_error}
  # A streaming pipeline step failed on its own account (a Script's `each`
  # that raised) after part of the body went out (`Pipelines.Runner.stream_failed/2`).
  def classify({:pipeline_failed, _}), do: {:proxy_error, :pipeline_failed}
  # A secret reference in the request head that cannot be sent
  # (`Pipelines.WireSecrets`): refused before the upstream write.
  def classify({:secret_reference, _}), do: {:proxy_error, :internal_error}

  def classify(term) do
    Logger.warning("[Termination] unclassified termination: #{inspect(term)}")
    {:proxy_error, :unclassified}
  end

  # A dial-phase wrapper: whatever the inner reason, the upstream was never
  # reached — unless the inner term says TLS, which is more specific.
  defp unwrap_dial(inner) do
    case classify_quietly(inner) do
      {:upstream_aborted, :upstream_tls_error} = t -> t
      _ -> {:upstream_aborted, :upstream_unreachable}
    end
  end

  # PROTOCOL_ERROR / FLOW_CONTROL_ERROR / FRAME_SIZE_ERROR / COMPRESSION_ERROR
  # say the upstream's framing was wrong; every other code is a plain reset.
  defp upstream_rst_reason(code) when code in [0x1, 0x3, 0x6, 0x9],
    do: :upstream_protocol_error

  defp upstream_rst_reason(_code), do: :upstream_reset

  # `classify/1` without the fallback warning, for wrappers whose inner term
  # is allowed to be anything (the wrapper itself decides the termination).
  defp classify_quietly({:tls_alert, _}), do: {:upstream_aborted, :upstream_tls_error}

  defp classify_quietly({:tls_verification_failed, _}),
    do: {:upstream_aborted, :upstream_tls_error}

  defp classify_quietly({:tls_connect_failed, _}), do: {:upstream_aborted, :upstream_tls_error}
  defp classify_quietly(_), do: :other
end
