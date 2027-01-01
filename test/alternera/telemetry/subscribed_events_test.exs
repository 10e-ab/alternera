defmodule Alternera.Telemetry.SubscribedEventsTest do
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

  alias Alternera.Telemetry.PerformanceMetrics

  # ── Group A: kept — existing events, existing subscriptions ──────────
  @group_a [
    [:alternera, :hot_path, :total_request],
    [:alternera, :pool, :checkout],
    [:alternera, :ssl, :client_handshake],
    [:alternera, :hot_path, :authentication],
    [:alternera, :hot_path, :test_matching],
    [:alternera, :pipelines, :apply, :stop],
    [:alternera, :repo, :query],
    [:alternera, :traffic_repo, :query],
    [:alternera, :connection_admission, :rejected],
    [:alternera, :accept_worker, :rejected],
    [:alternera, :recording_buffer, :depth],
    [:alternera, :exchange_buffer, :error],
    [:alternera, :connection_buffer, :error],
    [:alternera, :websocket_message_buffer, :error],
    [:alternera, :websocket_session_buffer, :error],
    [:alternera, :pipeline_execution_buffer, :error]
  ]

  # ── Group B: newly subscribed — existing `:streaming` emitters ───────
  # `h2_holder.acquire` joined the group after the contract was written
  # (it landed on main with the HTTP/2 Connection Acquire tile) — the
  # contract file records that amendment.
  @group_b [
    [:alternera, :streaming, :h1_pool, :checkout_full],
    [:alternera, :streaming, :h1_pool, :drain_failed],
    [:alternera, :streaming, :h2_holder, :acquire],
    [:alternera, :streaming, :h2_holder, :init],
    [:alternera, :streaming, :h2_holder, :init_failed],
    [:alternera, :streaming, :h2_holder, :terminate],
    [:alternera, :streaming, :h2_holder, :stream, :open],
    [:alternera, :streaming, :h2, :push_promise, :refused],
    [:alternera, :streaming, :bridge, :decided],
    [:alternera, :streaming, :bridge, :refused],
    [:alternera, :streaming, :send_queue, :overflow],
    [:alternera, :secure_ingress, :handshake],
    [:alternera, :secure_ingress, :refused],
    [:alternera, :secure_ingress, :preamble],
    [:alternera, :secure_ingress, :client_cert_refused],
    [:alternera, :secure_ingress, :plaintext_refused]
  ]

  # ── Group C: emit sites this feature adds ────────────────────────────
  @group_c [
    [:alternera, :streaming, :websocket, :upgrade, :stop],
    [:alternera, :streaming, :websocket, :upgrade, :failed],
    [:alternera, :streaming, :websocket, :session, :start],
    [:alternera, :streaming, :websocket, :session, :stop],
    [:alternera, :streaming, :websocket, :message],
    [:alternera, :reverse_proxy, :accept],
    [:alternera, :reverse_proxy, :handshake],
    [:alternera, :reverse_proxy, :handshake_refused],
    [:alternera, :reverse_proxy, :refused],
    # AMENDMENT 4: emitted since before this feature, newly consumed as a
    # tenant counter — a tenant hitting max_concurrent_connections was invisible.
    [:alternera, :connection_admission, :tenant_quota_exceeded],
    # AMENDMENT 5: outbound TLS negotiation with upstreams. The duration was
    # already measured at both dial sites and written to the connection row,
    # but never emitted — so there was no aggregate for it anywhere.
    [:alternera, :ssl, :upstream_handshake]
  ]

  # ── Pipeline cost: what the pipelines cost an exchange they applied to
  # (`Streaming.Recording`), each execution row written
  # (`Pipelines.Engine.execution_written/1`) and each step of a served
  # exchange the watchdog killed (`Pipelines.ProxyHook`), and each Async
  # step that started a run or found no slot (`Pipelines.Runner`).
  @pipeline_cost [
    [:alternera, :pipelines, :exchange],
    [:alternera, :pipelines, :execution, :written],
    [:alternera, :pipelines, :step, :killed],
    [:alternera, :pipelines, :async]
  ]

  @contract_events @group_a ++ @group_b ++ @group_c ++ @pipeline_cost

  # ── Group D: explicitly dead — a representative sample. Any of these
  # reappearing means a deleted subsystem's subscription came back.
  @dead_events [
    # The codec twin of h2_holder.stream.open — subscribing to both would
    # double-count inbound HTTP/2 streams (contract AMENDMENT 3).
    [:alternera, :streaming, :h2_holder_codec, :stream, :open],
    [:alternera, :pool, :connect],
    [:alternera, :pool, :request],
    [:alternera, :pool, :idle_timeout],
    [:alternera, :pool, :connection_closed],
    [:alternera, :pool, :goaway],
    [:alternera, :pool, :connection_decision],
    [:alternera, :pool, :checkin_event],
    [:alternera, :hot_path, :proxy_overhead],
    [:alternera, :hot_path, :request_complete],
    [:alternera, :hot_path, :response_send],
    [:alternera, :websocket, :connection],
    [:alternera, :inbound, :http2, :stream_refused],
    [:alternera, :outbound, :http2, :ttfb],
    [:alternera, :flow_control, :window_update],
    [:alternera, :stream_budget, :exhausted],
    [:alternera, :exchange_buffer, :mode_change],
    [:alternera, :exchange_buffer, :insert],
    [:alternera, :passthrough, :http]
  ]

  test "subscribed_events/0 is exported" do
    # `function_exported?/3` is false for a module not loaded yet.
    Code.ensure_loaded!(PerformanceMetrics)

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
