defmodule ReactiveProxy.Telemetry.SubscribedEventsTest do
  @moduledoc """
  Feature 033 (T005) — the anti-rot guard for
  `specs/033-metrics-rework/contracts/telemetry_events.md`.

  Before this rework the aggregator subscribed to ~95 telemetry events of
  which only ~6 still had a live emitter: the pools, the old
  `Http2Handler`, and the legacy WebSocket handler had all been deleted
  by features 023/024, but their subscriptions (and the ~70 snapshot
  columns behind them) stayed. FR-001 makes that state a test failure:
  the aggregator MUST subscribe to exactly the contract's list — no
  event without a live emitter, no live emitter the contract forgot.

  The list below is the contract, transcribed by hand. Changing the
  aggregator's subscriptions without updating the contract (and this
  list) is exactly what this test is here to stop.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Telemetry.PerformanceMetrics

  # ── Group A: kept — existing events, existing subscriptions ──────────
  @group_a [
    [:reactive_proxy, :hot_path, :total_request],
    [:reactive_proxy, :pool, :checkout],
    [:reactive_proxy, :ssl, :client_handshake],
    [:reactive_proxy, :hot_path, :authentication],
    [:reactive_proxy, :hot_path, :test_matching],
    [:reactive_proxy, :pipelines, :apply, :stop],
    [:reactive_proxy, :repo, :query],
    [:reactive_proxy, :traffic_repo, :query],
    [:reactive_proxy, :connection_admission, :rejected],
    [:reactive_proxy, :accept_worker, :rejected],
    [:reactive_proxy, :recording_buffer, :depth],
    [:reactive_proxy, :exchange_buffer, :error],
    [:reactive_proxy, :websocket_message_buffer, :error],
    [:reactive_proxy, :websocket_session_buffer, :error]
  ]

  # ── Group B: newly subscribed — existing `:streaming` emitters ───────
  # `h2_holder.acquire` joined the group after the contract was written
  # (it landed on main with the HTTP/2 Connection Acquire tile) — the
  # contract file records that amendment.
  @group_b [
    [:reactive_proxy, :streaming, :h1_pool, :checkout_full],
    [:reactive_proxy, :streaming, :h1_pool, :drain_failed],
    [:reactive_proxy, :streaming, :h2_holder, :acquire],
    [:reactive_proxy, :streaming, :h2_holder, :init],
    [:reactive_proxy, :streaming, :h2_holder, :init_failed],
    [:reactive_proxy, :streaming, :h2_holder, :terminate],
    [:reactive_proxy, :streaming, :h2_holder, :stream, :open],
    [:reactive_proxy, :streaming, :h2, :push_promise, :refused],
    [:reactive_proxy, :streaming, :bridge, :decided],
    [:reactive_proxy, :streaming, :bridge, :refused],
    [:reactive_proxy, :streaming, :send_queue, :overflow],
    [:reactive_proxy, :secure_ingress, :handshake],
    [:reactive_proxy, :secure_ingress, :refused],
    [:reactive_proxy, :secure_ingress, :preamble],
    [:reactive_proxy, :secure_ingress, :client_cert_refused],
    [:reactive_proxy, :secure_ingress, :plaintext_refused]
  ]

  # ── Group C: emit sites this feature adds ────────────────────────────
  @group_c [
    [:reactive_proxy, :streaming, :websocket, :upgrade, :stop],
    [:reactive_proxy, :streaming, :websocket, :upgrade, :failed],
    [:reactive_proxy, :streaming, :websocket, :session, :start],
    [:reactive_proxy, :streaming, :websocket, :session, :stop],
    [:reactive_proxy, :streaming, :websocket, :message],
    [:reactive_proxy, :reverse_proxy, :accept],
    [:reactive_proxy, :reverse_proxy, :handshake],
    [:reactive_proxy, :reverse_proxy, :handshake_refused],
    [:reactive_proxy, :reverse_proxy, :refused],
    # AMENDMENT 4: emitted since before this feature, newly consumed as a
    # tenant counter — a tenant hitting max_concurrent_connections was invisible.
    [:reactive_proxy, :connection_admission, :tenant_quota_exceeded],
    # AMENDMENT 5: outbound TLS negotiation with upstreams. The duration was
    # already measured at both dial sites and written to the connection row,
    # but never emitted — so there was no aggregate for it anywhere.
    [:reactive_proxy, :ssl, :upstream_handshake]
  ]

  # ── Pipeline cost: what the pipelines cost an exchange they applied to
  # (`Streaming.Recording`) and each execution row written
  # (`Pipelines.Engine.execution_written/1`).
  @pipeline_cost [
    [:reactive_proxy, :pipelines, :exchange],
    [:reactive_proxy, :pipelines, :execution, :written]
  ]

  @contract_events @group_a ++ @group_b ++ @group_c ++ @pipeline_cost

  # ── Group D: explicitly dead — a representative sample. Any of these
  # reappearing means a deleted subsystem's subscription came back.
  @dead_events [
    # The codec twin of h2_holder.stream.open — subscribing to both would
    # double-count inbound HTTP/2 streams (contract AMENDMENT 3).
    [:reactive_proxy, :streaming, :h2_holder_codec, :stream, :open],
    [:reactive_proxy, :pool, :connect],
    [:reactive_proxy, :pool, :request],
    [:reactive_proxy, :pool, :idle_timeout],
    [:reactive_proxy, :pool, :connection_closed],
    [:reactive_proxy, :pool, :goaway],
    [:reactive_proxy, :pool, :connection_decision],
    [:reactive_proxy, :pool, :checkin_event],
    [:reactive_proxy, :hot_path, :proxy_overhead],
    [:reactive_proxy, :hot_path, :request_complete],
    [:reactive_proxy, :hot_path, :response_send],
    [:reactive_proxy, :websocket, :connection],
    [:reactive_proxy, :inbound, :http2, :stream_refused],
    [:reactive_proxy, :outbound, :http2, :ttfb],
    [:reactive_proxy, :flow_control, :window_update],
    [:reactive_proxy, :stream_budget, :exhausted],
    [:reactive_proxy, :exchange_buffer, :mode_change],
    [:reactive_proxy, :exchange_buffer, :insert],
    [:reactive_proxy, :passthrough, :http]
  ]

  test "subscribed_events/0 is exported" do
    assert function_exported?(PerformanceMetrics, :subscribed_events, 0),
           "the contract guard needs a public subscribed_events/0 on PerformanceMetrics"
  end

  test "the subscription list matches the contract exactly" do
    subscribed = PerformanceMetrics.subscribed_events()

    missing = @contract_events -- subscribed
    extra = subscribed -- @contract_events

    assert missing == [],
           "contract events the aggregator does not subscribe to: #{inspect(missing, pretty: true)}"

    assert extra == [],
           "aggregator subscribes to events absent from the contract: #{inspect(extra, pretty: true)}"
  end

  test "the subscription list has no duplicates" do
    subscribed = PerformanceMetrics.subscribed_events()
    assert subscribed == Enum.uniq(subscribed)
  end

  test "no subscription survives for a deleted subsystem (group D)" do
    subscribed = MapSet.new(PerformanceMetrics.subscribed_events())

    resurrected = Enum.filter(@dead_events, &MapSet.member?(subscribed, &1))

    assert resurrected == [],
           "these events have no live emitter and must not be subscribed: " <>
             inspect(resurrected, pretty: true)
  end
end
