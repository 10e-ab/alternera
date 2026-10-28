defmodule AlterneraProxy.Proxy.Streaming.RecordingTerminationTest do
  @moduledoc """
  The recording-ctx contract for feature 038
  (`specs/038-exchange-termination/contracts/termination_classification.md` §4):

    * `ctx.termination` — `{termination, reason}` — is what a codec hands over;
      an ABSENT key means the exchange was completed.
    * `status_code` is `acc.response_status` verbatim: nil when no head was
      ever captured (the old `|| 0` sentinel is retired).
    * `termination_phase` is derived from whether a head was captured, unless the
      codec passed an `termination_phase` hint.
    * The recording rate-limit / manual-pause gate admits every NON-delivered
      exchange; the legacy `failure?` flag is dead.
    * The hot-path telemetry carries `completed?` so the aggregator can keep
      the request count but drop the latency sample.
  """
  use AlterneraProxy.DataCase, async: true
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.TelemetryHelpers

  alias AlterneraProxy.Proxy.Streaming.Recording
  alias AlterneraProxy.RateLimiting.RateLimitChecker
  alias AlterneraProxy.TrafficRepo

  @moduletag :use_traffic_repo

  @event [:alternera_proxy, :hot_path, :total_request]

  setup do
    tenant = create_tenant(%{})
    %{tenant: tenant}
  end

  defp acc(opts \\ []) do
    Recording.start_stream(
      Keyword.merge(
        [
          record_id: Uniq.UUID.uuid7(),
          request_headers: [
            {":method", "GET"},
            {":scheme", "https"},
            {":authority", "upstream.test"},
            {":path", "/big"}
          ]
        ],
        opts
      )
    )
  end

  defp acc_with_head(status, extra_headers \\ []) do
    Recording.capture_response_headers(acc(), [{":status", to_string(status)} | extra_headers])
  end

  defp ctx(tenant, extra \\ %{}) do
    Map.merge(
      %{tenant_id: tenant.id, client_ip: "127.0.0.1", client_protocol: "HTTP/1.1"},
      extra
    )
  end

  defp fetch_row(record_id, attempts \\ 50) do
    case TrafficRepo.query(
           "SELECT status_code, termination, termination_phase, termination_reason, " <>
             "response_delivered_bytes, response_advertised_bytes " <>
             "FROM http_exchanges WHERE id = $1",
           [Ecto.UUID.dump!(record_id)]
         ) do
      {:ok, %{rows: [[status, disp, phase, reason, delivered, advertised]]}} ->
        {:ok,
         %{
           status_code: status,
           termination: disp,
           termination_phase: phase,
           termination_reason: reason,
           response_delivered_bytes: delivered,
           response_advertised_bytes: advertised
         }}

      _ when attempts > 0 ->
        Process.sleep(20)
        fetch_row(record_id, attempts - 1)

      other ->
        {:error, other}
    end
  end

  defp emit_and_fetch(acc, ctx) do
    assert {:ok, view} = Recording.emit(acc, ctx)
    assert {:ok, row} = fetch_row(acc.record_id)
    {view, row}
  end

  describe "termination → row" do
    test "no termination in the ctx ⇒ delivered, no abort fields", %{tenant: tenant} do
      {view, row} = emit_and_fetch(acc_with_head(200), ctx(tenant))

      assert view.termination == nil
      assert view.termination_phase == nil
      assert view.termination_reason == nil

      assert row.status_code == 200
      assert is_nil(row.termination)
      assert row.termination_phase == nil
      assert row.termination_reason == nil
    end

    test "client aborted before any head ⇒ nil status, awaiting_response_head", %{
      tenant: tenant
    } do
      {view, row} =
        emit_and_fetch(acc(), ctx(tenant, %{termination: {:client_aborted, :inbound_closed}}))

      # The 0 sentinel is gone: nothing was ever sent to the client.
      assert view.status_code == nil
      assert row.status_code == nil
      assert row.termination == "client_aborted"
      assert row.termination_phase == "awaiting_response_head"
      assert row.termination_reason == "inbound_closed"
    end

    test "client aborted after the head ⇒ real status, response_body", %{tenant: tenant} do
      {_view, row} =
        emit_and_fetch(
          acc_with_head(200),
          ctx(tenant, %{termination: {:client_aborted, :inbound_send_failed}})
        )

      assert row.status_code == 200
      assert row.termination == "client_aborted"
      assert row.termination_phase == "response_body"
      assert row.termination_reason == "inbound_send_failed"
    end

    test "upstream aborted with a synthesized status keeps that status", %{tenant: tenant} do
      # H1PoolForwarder synthesizes a 502 head into the acc before emitting.
      {_view, row} =
        emit_and_fetch(
          acc_with_head(502),
          ctx(tenant, %{
            termination: {:upstream_aborted, :upstream_unreachable},
            termination_phase: :awaiting_response_head
          })
        )

      assert row.status_code == 502
      assert row.termination == "upstream_aborted"
      assert row.termination_phase == "awaiting_response_head"
      assert row.termination_reason == "upstream_unreachable"
    end

    test "an termination_phase hint wins over the derivation", %{tenant: tenant} do
      {_view, row} =
        emit_and_fetch(
          acc(),
          ctx(tenant, %{
            termination: {:client_aborted, :inbound_recv_failed},
            termination_phase: :request_body
          })
        )

      assert row.status_code == nil
      assert row.termination_phase == "request_body"
    end

    test "a raw codec term is classified on the way in", %{tenant: tenant} do
      {_view, row} =
        emit_and_fetch(acc_with_head(200), ctx(tenant, %{termination: {:rst_stream, 0x8}}))

      assert row.termination == "client_aborted"
      assert row.termination_reason == "rst_stream_cancel"
    end
  end

  describe "delivered / advertised bytes (step 2)" do
    defp acc_with_body(head_extra, body) do
      acc_with_head(200, head_extra)
      |> Recording.capture_response_data(body)
    end

    test "advertised comes from the response head's content-length", %{tenant: tenant} do
      {_view, row} =
        emit_and_fetch(
          acc_with_body([{"content-length", "7900000"}], :binary.copy("x", 4_096)),
          ctx(tenant, %{termination: {:client_aborted, :inbound_send_failed}})
        )

      assert row.response_advertised_bytes == 7_900_000
      assert row.response_delivered_bytes == 4_096
    end

    test "no content-length (chunked, length-less, no head) ⇒ advertised nil", %{tenant: tenant} do
      {_view, chunked} =
        emit_and_fetch(acc_with_body([{"transfer-encoding", "chunked"}], "abc"), ctx(tenant))

      assert chunked.response_advertised_bytes == nil
      assert chunked.response_delivered_bytes == 3

      {_view, no_head} =
        emit_and_fetch(acc(), ctx(tenant, %{termination: {:client_aborted, :inbound_closed}}))

      assert no_head.response_advertised_bytes == nil
      assert no_head.response_delivered_bytes == 0
    end

    test "a non-numeric content-length is ignored", %{tenant: tenant} do
      {_view, row} =
        emit_and_fetch(acc_with_body([{"content-length", "lots"}], "ab"), ctx(tenant))

      assert row.response_advertised_bytes == nil
    end

    test "delivered is the wire size minus what the codec never wrote", %{tenant: tenant} do
      {_view, row} =
        emit_and_fetch(
          acc_with_body([{"content-length", "100000"}], :binary.copy("y", 10_000)),
          ctx(tenant, %{termination: {:rst_stream, 0x8}, undelivered_bytes: 6_000})
        )

      assert row.response_delivered_bytes == 4_000
      assert row.response_advertised_bytes == 100_000
    end

    test "delivered never goes negative", %{tenant: tenant} do
      {_view, row} =
        emit_and_fetch(
          acc_with_body([], "abc"),
          ctx(tenant, %{termination: {:rst_stream, 0x8}, undelivered_bytes: 999})
        )

      assert row.response_delivered_bytes == 0
    end

    test "a delivered HEAD-style exchange may advertise more than it delivered", %{
      tenant: tenant
    } do
      {_view, row} = emit_and_fetch(acc_with_head(200, [{"content-length", "500"}]), ctx(tenant))

      assert is_nil(row.termination)
      assert row.response_advertised_bytes == 500
      assert row.response_delivered_bytes == 0
    end
  end

  describe "rate-limit gate" do
    setup %{tenant: tenant} do
      RateLimitChecker.manual_pause(tenant.id, :http)
      on_exit(fn -> RateLimitChecker.manual_resume(tenant.id, :http) end)
      :ok
    end

    test "a delivered exchange is skipped under a manual pause", %{tenant: tenant} do
      assert :noop = Recording.emit(acc_with_head(200), ctx(tenant))
    end

    test "every terminated exchange lands regardless of the pause", %{tenant: tenant} do
      for termination <- [
            {:client_aborted, :inbound_closed},
            {:upstream_aborted, :upstream_timeout},
            {:proxy_refused, :request_framing}
          ] do
        {_view, row} =
          emit_and_fetch(acc_with_head(200), ctx(tenant, %{termination: termination}))

        assert row.termination == Atom.to_string(elem(termination, 0))
      end
    end

    test "the legacy failure? flag no longer opens the gate", %{tenant: tenant} do
      assert :noop = Recording.emit(acc_with_head(200), ctx(tenant, %{failure?: true}))
    end
  end

  describe "hot-path telemetry" do
    setup do
      %{ref: attach(@event)}
    end

    test "carries completed?: true for a completed exchange", %{tenant: tenant, ref: ref} do
      Recording.emit(acc_with_head(200), ctx(tenant))

      assert {_measurements, meta} = assert_event(ref, @event, only: %{tenant_id: tenant.id})
      assert meta.completed? == true
    end

    test "carries completed?: false for a terminated exchange", %{tenant: tenant, ref: ref} do
      Recording.emit(acc(), ctx(tenant, %{termination: {:client_aborted, :inbound_closed}}))

      assert {_measurements, meta} = assert_event(ref, @event, only: %{tenant_id: tenant.id})
      assert meta.completed? == false
      assert meta.status_class == :none
    end
  end
end
