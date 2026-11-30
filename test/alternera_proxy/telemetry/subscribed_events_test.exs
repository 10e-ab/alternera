defmodule AlterneraProxy.Telemetry.SubscribedEventsTest do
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

  alias AlterneraProxy.Telemetry.PerformanceMetrics

  # ── Group A: kept — existing events, existing subscriptions ──────────
  @group_a [
    [:alternera_proxy, :hot_path, :total_request],
    [:alternera_proxy, :pool, :checkout],
    [:alternera_proxy, :ssl, :client_handshake],
    [:alternera_proxy, :hot_path, :authentication],
    [:alternera_proxy, :hot_path, :test_matching],
    [:alternera_proxy, :pipelines, :apply, :stop],
    [:alternera_proxy, :repo, :query],
    [:alternera_proxy, :traffic_repo, :query],
    [:alternera_proxy, :connection_admission, :rejected],
    [:alternera_proxy, :accept_worker, :rejected],
    [:alternera_proxy, :recording_buffer, :depth],
    [:alternera_proxy, :exchange_buffer, :error],
    [:alternera_proxy, :websocket_message_buffer, :error],
    [:alternera_proxy, :websocket_session_buffer, :error],
    [:alternera_proxy, :pipeline_execution_buffer, :error]
  ]

  # ── Group B: newly subscribed — existing `:streaming` emitters ───────
  # `h2_holder.acquire` joined the group after the contract was written
  # (it landed on main with the HTTP/2 Connection Acquire tile) — the
  # contract file records that amendment.
  @group_b [
    [:alternera_proxy, :streaming, :h1_pool, :checkout_full],
    [:alternera_proxy, :streaming, :h1_pool, :drain_failed],
    [:alternera_proxy, :streaming, :h2_holder, :acquire],
    [:alternera_proxy, :streaming, :h2_holder, :init],
    [:alternera_proxy, :streaming, :h2_holder, :init_failed],
    [:alternera_proxy, :streaming, :h2_holder, :terminate],
    [:alternera_proxy, :streaming, :h2_holder, :stream, :open],
    [:alternera_proxy, :streaming, :h2, :push_promise, :refused],
    [:alternera_proxy, :streaming, :bridge, :decided],
    [:alternera_proxy, :streaming, :bridge, :refused],
    [:alternera_proxy, :streaming, :send_queue, :overflow],
    [:alternera_proxy, :secure_ingress, :handshake],
    [:alternera_proxy, :secure_ingress, :refused],
    [:alternera_proxy, :secure_ingress, :preamble],
    [:alternera_proxy, :secure_ingress, :client_cert_refused],
    [:alternera_proxy, :secure_ingress, :plaintext_refused]
  ]

  # ── Group C: emit sites this feature adds ────────────────────────────
  @group_c [
    [:alternera_proxy, :streaming, :websocket, :upgrade, :stop],
    [:alternera_proxy, :streaming, :websocket, :upgrade, :failed],
    [:alternera_proxy, :streaming, :websocket, :session, :start],
    [:alternera_proxy, :streaming, :websocket, :session, :stop],
    [:alternera_proxy, :streaming, :websocket, :message],
    [:alternera_proxy, :reverse_proxy, :accept],
    [:alternera_proxy, :reverse_proxy, :handshake],
    [:alternera_proxy, :reverse_proxy, :handshake_refused],
    [:alternera_proxy, :reverse_proxy, :refused],
    # AMENDMENT 4: emitted since before this feature, newly consumed as a
    # tenant counter — a tenant hitting max_concurrent_connections was invisible.
    [:alternera_proxy, :connection_admission, :tenant_quota_exceeded],
    # AMENDMENT 5: outbound TLS negotiation with upstreams. The duration was
    # already measured at both dial sites and written to the connection row,
    # but never emitted — so there was no aggregate for it anywhere.
    [:alternera_proxy, :ssl, :upstream_handshake]
  ]

  # ── Pipeline cost: what the pipelines cost an exchange they applied to
  # (`Streaming.Recording`), each execution row written
  # (`Pipelines.Engine.execution_written/1`) and each step of a served
  # exchange the watchdog killed (`Pipelines.ProxyHook`), and each Async
  # step that started a run or found no slot (`Pipelines.Runner`).
  @pipeline_cost [
    [:alternera_proxy, :pipelines, :exchange],
    [:alternera_proxy, :pipelines, :execution, :written],
    [:alternera_proxy, :pipelines, :step, :killed],
    [:alternera_proxy, :pipelines, :async]
  ]

  @contract_events @group_a ++ @group_b ++ @group_c ++ @pipeline_cost

  # ── Group D: explicitly dead — a representative sample. Any of these
  # reappearing means a deleted subsystem's subscription came back.
  @dead_events [
    # The codec twin of h2_holder.stream.open — subscribing to both would
    # double-count inbound HTTP/2 streams (contract AMENDMENT 3).
    [:alternera_proxy, :streaming, :h2_holder_codec, :stream, :open],
    [:alternera_proxy, :pool, :connect],
    [:alternera_proxy, :pool, :request],
    [:alternera_proxy, :pool, :idle_timeout],
    [:alternera_proxy, :pool, :connection_closed],
    [:alternera_proxy, :pool, :goaway],
    [:alternera_proxy, :pool, :connection_decision],
    [:alternera_proxy, :pool, :checkin_event],
    [:alternera_proxy, :hot_path, :proxy_overhead],
    [:alternera_proxy, :hot_path, :request_complete],
    [:alternera_proxy, :hot_path, :response_send],
    [:alternera_proxy, :websocket, :connection],
    [:alternera_proxy, :inbound, :http2, :stream_refused],
    [:alternera_proxy, :outbound, :http2, :ttfb],
    [:alternera_proxy, :flow_control, :window_update],
    [:alternera_proxy, :stream_budget, :exhausted],
    [:alternera_proxy, :exchange_buffer, :mode_change],
    [:alternera_proxy, :exchange_buffer, :insert],
    [:alternera_proxy, :passthrough, :http]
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
