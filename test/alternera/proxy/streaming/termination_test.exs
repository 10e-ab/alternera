defmodule Alternera.Proxy.Streaming.TerminationTest do
  @moduledoc """
  Pins the exchange-termination vocabulary (feature 038,
  `specs/038-exchange-termination/contracts/termination_classification.md`).

  The lists here ARE the contract: the resource's `one_of` constraints, the
  monitor filter, the MCP argument and the operator doc all read from
  `Termination`, so a new reason must be added here first and deliberately.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Alternera.Proxy.Streaming.Termination

  @terminations [:client_aborted, :upstream_aborted, :proxy_refused, :proxy_error]
  @phases [:request_body, :awaiting_response_head, :response_body]

  @rst_reasons [
    :rst_stream_no_error,
    :rst_stream_protocol_error,
    :rst_stream_internal_error,
    :rst_stream_flow_control_error,
    :rst_stream_settings_timeout,
    :rst_stream_stream_closed,
    :rst_stream_frame_size_error,
    :rst_stream_refused_stream,
    :rst_stream_cancel,
    :rst_stream_compression_error,
    :rst_stream_connect_error,
    :rst_stream_enhance_your_calm,
    :rst_stream_inadequate_security,
    :rst_stream_http_1_1_required,
    :rst_stream_unknown
  ]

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

  @proxy_error_reasons [
    :idle_timeout,
    :internal_error,
    :pipeline_failed,
    :unclassified
  ]

  describe "vocabulary" do
    test "terminations and phases are exactly the contract lists" do
      assert Termination.terminations() == @terminations
      assert Termination.phases() == @phases
    end

    test "reasons are exactly the contract vocabulary, grouped by termination" do
      assert Termination.reasons() ==
               @client_reasons ++
                 @upstream_reasons ++
                 @proxy_refused_reasons ++
                 @proxy_error_reasons

      assert Enum.uniq(Termination.reasons()) == Termination.reasons()
    end

    test "every reason classifies to exactly one termination" do
      for reason <- @client_reasons,
          do: assert(Termination.termination_for(reason) == :client_aborted)

      for reason <- @upstream_reasons,
          do: assert(Termination.termination_for(reason) == :upstream_aborted)

      for reason <- @proxy_refused_reasons,
          do: assert(Termination.termination_for(reason) == :proxy_refused)

      for reason <- @proxy_error_reasons,
          do: assert(Termination.termination_for(reason) == :proxy_error)
    end

    test "completed?/1 — completion is the ABSENCE of a termination" do
      # There is no `:completed` value: a completed exchange stores nothing,
      # the way HAProxy spells a normal session `--`. Pre-038 rows are NULL
      # too, which is the same statement.
      assert Termination.completed?(nil)
      refute :completed in Termination.terminations()
      refute Termination.completed?(:client_aborted)
      refute Termination.completed?(:upstream_aborted)
      refute Termination.completed?(:proxy_refused)
      refute Termination.completed?(:proxy_error)
    end
  end

  describe "phase/1" do
    test "no response head captured ⇒ awaiting the head" do
      assert Termination.phase(false) == :awaiting_response_head
    end

    test "head captured ⇒ in the response body" do
      assert Termination.phase(true) == :response_body
    end
  end

  describe "rst_reason/1 (RFC 9113 §7)" do
    test "maps every defined error code to its own reason" do
      assert Termination.rst_reason(0x0) == :rst_stream_no_error
      assert Termination.rst_reason(0x1) == :rst_stream_protocol_error
      assert Termination.rst_reason(0x2) == :rst_stream_internal_error
      assert Termination.rst_reason(0x3) == :rst_stream_flow_control_error
      assert Termination.rst_reason(0x4) == :rst_stream_settings_timeout
      assert Termination.rst_reason(0x5) == :rst_stream_stream_closed
      assert Termination.rst_reason(0x6) == :rst_stream_frame_size_error
      assert Termination.rst_reason(0x7) == :rst_stream_refused_stream
      assert Termination.rst_reason(0x8) == :rst_stream_cancel
      assert Termination.rst_reason(0x9) == :rst_stream_compression_error
      assert Termination.rst_reason(0xA) == :rst_stream_connect_error
      assert Termination.rst_reason(0xB) == :rst_stream_enhance_your_calm
      assert Termination.rst_reason(0xC) == :rst_stream_inadequate_security
      assert Termination.rst_reason(0xD) == :rst_stream_http_1_1_required
    end

    test "unknown codes fold into one bounded reason" do
      assert Termination.rst_reason(0xE) == :rst_stream_unknown
      assert Termination.rst_reason(0xFF) == :rst_stream_unknown
      assert Termination.rst_reason(0xDEADBEEF) == :rst_stream_unknown
    end
  end

  describe "classify/1 — every term a codec can hand over lands in the vocabulary" do
    # {term, expected termination}. Sourced from contract §3; a new emit site
    # that hands over a term not listed here must add it (and its row) first.
    @table [
      # ── client side ────────────────────────────────────────────────
      {:inbound_closed, {:client_aborted, :inbound_closed}},
      {{:inbound_closed, :closed}, {:client_aborted, :inbound_closed}},
      {:inbound_goaway, {:client_aborted, :inbound_closed}},
      {{:inbound_send_failed, :closed}, {:client_aborted, :inbound_send_failed}},
      {{:inbound_send_failed, :epipe}, {:client_aborted, :inbound_send_failed}},
      {{:inbound_recv_failed, :closed}, {:client_aborted, :inbound_recv_failed}},
      {{:inbound_recv_failed, :econnreset}, {:client_aborted, :inbound_recv_failed}},
      {:inbound_body_timeout, {:client_aborted, :inbound_body_timeout}},
      {:inbound_body_too_slow, {:client_aborted, :inbound_body_too_slow}},
      {{:rst_stream, 0x8}, {:client_aborted, :rst_stream_cancel}},
      {{:rst_stream, 0x0}, {:client_aborted, :rst_stream_no_error}},
      {{:rst_stream, 0x77}, {:client_aborted, :rst_stream_unknown}},
      # ── upstream side ──────────────────────────────────────────────
      {:closed, {:upstream_aborted, :upstream_closed}},
      {:tls_closed, {:upstream_aborted, :upstream_closed}},
      {:enotconn, {:upstream_aborted, :upstream_closed}},
      {{:upstream_closed, :closed}, {:upstream_aborted, :upstream_closed}},
      {{:holder_down, :normal}, {:upstream_aborted, :upstream_closed}},
      {:econnreset, {:upstream_aborted, :upstream_reset}},
      {:epipe, {:upstream_aborted, :upstream_reset}},
      {:upstream_reset, {:upstream_aborted, :upstream_reset}},
      {{:aborted, :whatever}, {:upstream_aborted, :upstream_reset}},
      {:timeout, {:upstream_aborted, :upstream_timeout}},
      {:etimedout, {:upstream_aborted, :upstream_timeout}},
      {:connect_timeout, {:upstream_aborted, :upstream_timeout}},
      {:settings_timeout, {:upstream_aborted, :upstream_timeout}},
      {:backpressure_timeout, {:upstream_aborted, :upstream_timeout}},
      {:econnrefused, {:upstream_aborted, :upstream_unreachable}},
      {:nxdomain, {:upstream_aborted, :upstream_unreachable}},
      # The SSRF guard's failed lookup is an unresolvable name, not a policy refusal.
      {{:ssrf_blocked, :dns_resolution_failed}, {:upstream_aborted, :upstream_unreachable}},
      {:ehostunreach, {:upstream_aborted, :upstream_unreachable}},
      {:enetunreach, {:upstream_aborted, :upstream_unreachable}},
      {{:connect_failed, :econnrefused}, {:upstream_aborted, :upstream_unreachable}},
      {{:pool_acquire, :timeout}, {:upstream_aborted, :upstream_unreachable}},
      {{:alpn_no_h2_cached, :no_alpn}, {:upstream_aborted, :upstream_unreachable}},
      # F14: an HTTP/1.1-only cleartext origin is reachable, not unreachable.
      {:h2c_answered_http1, {:upstream_aborted, :upstream_protocol_error}},
      {{:alpn_no_h2_cached, :h2c_answered_http1}, {:upstream_aborted, :upstream_protocol_error}},
      {{:tls_alert, {:handshake_failure, "x"}}, {:upstream_aborted, :upstream_tls_error}},
      {{:tls_connect_failed, {:tls_alert, {:x, "y"}}}, {:upstream_aborted, :upstream_tls_error}},
      {{:tls_connect_failed, {:options, :bad_cacertfile}},
       {:upstream_aborted, :upstream_tls_error}},
      {{:tls_connect_failed, :ssl_not_started}, {:upstream_aborted, :upstream_tls_error}},
      {{:tls_verification_failed, :expired}, {:upstream_aborted, :upstream_tls_error}},
      {{:tls_opts_unavailable, :x}, {:upstream_aborted, :upstream_tls_error}},
      {{:client_cert_rejected, "h", "fp"}, {:upstream_aborted, :upstream_tls_error}},
      {{:client_cert_required, "h"}, {:upstream_aborted, :upstream_tls_error}},
      {{:client_identity_changed, "h", "a", "b"}, {:upstream_aborted, :upstream_tls_error}},
      {:goaway, {:upstream_aborted, :upstream_goaway}},
      {{:goaway_refused, 0x7}, {:upstream_aborted, :upstream_goaway}},
      {{:upstream_framing, :bad_chunk}, {:upstream_aborted, :upstream_protocol_error}},
      {:invalid_chunk_size, {:upstream_aborted, :upstream_protocol_error}},
      # The H1->H2 translator's response-framing refusals.
      {{:response_content_length_mismatch, 10, 9}, {:upstream_aborted, :upstream_protocol_error}},
      {{:protocol_violation, {:response_content_length_overflow, 10, 11}},
       {:upstream_aborted, :upstream_protocol_error}},
      {{:protocol_violation, :data_before_headers},
       {:upstream_aborted, :upstream_protocol_error}},
      {{:protocol_violation, :data_on_no_body_stream},
       {:upstream_aborted, :upstream_protocol_error}},
      {{:protocol_violation, :interim_response_with_end_stream},
       {:upstream_aborted, :upstream_protocol_error}},
      # An H2 RST_STREAM the UPSTREAM sent. Distinct term from `{:rst_stream,
      # _}` (which is always the client): on the H1->H2 bridge the client
      # speaks HTTP/1.1 and cannot reset a stream at all.
      {{:upstream_rst_stream, 0x8}, {:upstream_aborted, :upstream_reset}},
      {{:upstream_rst_stream, 0x0}, {:upstream_aborted, :upstream_reset}},
      {{:upstream_rst_stream, 0x2}, {:upstream_aborted, :upstream_reset}},
      {{:upstream_rst_stream, 0x7}, {:upstream_aborted, :upstream_reset}},
      {{:upstream_rst_stream, 0xB}, {:upstream_aborted, :upstream_reset}},
      {{:upstream_rst_stream, 0x77}, {:upstream_aborted, :upstream_reset}},
      # Framing-shaped codes carry the more specific reason.
      {{:upstream_rst_stream, 0x1}, {:upstream_aborted, :upstream_protocol_error}},
      {{:upstream_rst_stream, 0x3}, {:upstream_aborted, :upstream_protocol_error}},
      {{:upstream_rst_stream, 0x6}, {:upstream_aborted, :upstream_protocol_error}},
      {{:upstream_rst_stream, 0x9}, {:upstream_aborted, :upstream_protocol_error}},
      {{:send_error, :send_queue_overflow}, {:upstream_aborted, :upstream_send_failed}},
      {{:upstream_send_failed, :closed}, {:upstream_aborted, :upstream_send_failed}},
      # ── proxy side ─────────────────────────────────────────────────
      {{:client_framing, :bad_chunk_size}, {:proxy_refused, :request_framing}},
      {{:malformed_request, :missing_path}, {:proxy_refused, :request_framing}},
      {{:content_length_overflow, 10, 11}, {:proxy_refused, :request_framing}},
      {{:content_length_underflow, 10, 9}, {:proxy_refused, :request_framing}},
      {:request_too_large, {:proxy_refused, :request_too_large}},
      {{:ssrf_blocked, :private_ip}, {:proxy_refused, :refused_address}},
      {{:ssrf_blocked, :loopback_address}, {:proxy_refused, :refused_address}},
      {{:ssrf_blocked, :metadata_service}, {:proxy_refused, :refused_address}},
      {{:ssrf_blocked, :invalid_port}, {:proxy_refused, :refused_policy}},
      {{:self_loop, "127.0.0.1", 4443}, {:proxy_refused, :refused_policy}},
      {{:holder_acquire_failed, {:ssrf_blocked, :private_ip}},
       {:proxy_refused, :refused_address}},
      {{:holder_acquire_failed, :econnrefused}, {:upstream_aborted, :upstream_unreachable}},
      {:refused_address, {:proxy_refused, :refused_address}},
      {:refused_policy, {:proxy_refused, :refused_policy}},
      {:no_capacity, {:proxy_refused, :refused_capacity}},
      {:pool_full, {:proxy_refused, :refused_capacity}},
      {:refused_capacity, {:proxy_refused, :refused_capacity}},
      {:protocol_error, {:proxy_refused, :protocol_error}},
      {:idle_timeout, {:proxy_error, :idle_timeout}},
      {:stale_timeout, {:proxy_error, :idle_timeout}},
      {:graceful_shutdown, {:proxy_error, :internal_error}},
      {{:crash, :boom}, {:proxy_error, :internal_error}},
      {{:translator_down, :killed}, {:proxy_error, :internal_error}},
      {{:pipeline_failed, :error}, {:proxy_error, :pipeline_failed}},
      {{:secret_reference, "the value of {{secret.X}} holds a CR"},
       {:proxy_error, :internal_error}},
      {:body_too_large, {:proxy_refused, :request_too_large}},
      {:internal_error, {:proxy_error, :internal_error}}
    ]

    for {term, expected} <- @table do
      test "#{inspect(term)} ⇒ #{inspect(expected)}" do
        assert Termination.classify(unquote(Macro.escape(term))) == unquote(expected)
      end
    end

    test "a termination that is already classified passes through unchanged" do
      assert Termination.classify({:client_aborted, :inbound_closed}) ==
               {:client_aborted, :inbound_closed}

      assert Termination.classify({:proxy_refused, :refused_policy}) ==
               {:proxy_refused, :refused_policy}
    end

    test "a bare reason atom from the vocabulary classifies to its termination" do
      for reason <- Termination.reasons() -- [:unclassified] do
        assert {termination, ^reason} = Termination.classify(reason)
        assert termination == Termination.termination_for(reason)
      end
    end

    test "an unknown term falls back to :unclassified AND logs the term" do
      # The test env runs `config :logger, level: :none`; raise it for this
      # module only so the warning reaches the capture handler.
      Logger.put_module_level(Termination, :warning)
      on_exit(fn -> Logger.delete_module_level(Termination) end)

      log =
        capture_log(fn ->
          assert Termination.classify({:something_new, 42}) == {:proxy_error, :unclassified}
        end)

      assert log =~ "unclassified termination"
      assert log =~ "{:something_new, 42}"
    end

    test "a TLS-connect wrapper never warns, whatever it wraps" do
      # The wrapper is already as specific as the vocabulary gets, so the
      # inner term must not be run through the warning-emitting fallback.
      Logger.put_module_level(Termination, :warning)
      on_exit(fn -> Logger.delete_module_level(Termination) end)

      log =
        capture_log(fn ->
          for inner <- [{:options, :bad_cacertfile}, :ssl_not_started, {:totally_new, 1}] do
            assert Termination.classify({:tls_connect_failed, inner}) ==
                     {:upstream_aborted, :upstream_tls_error}
          end
        end)

      refute log =~ "unclassified termination"
    end

    test "an upstream RST_STREAM is never blamed on the client" do
      for code <- 0..0xF do
        assert {:upstream_aborted, _} = Termination.classify({:upstream_rst_stream, code})
      end
    end

    test "every expected termination in the table is inside the vocabulary" do
      for {_term, {termination, reason}} <- @table do
        assert termination in @terminations
        assert reason in Termination.reasons()
        refute reason == :unclassified
      end
    end
  end
end
