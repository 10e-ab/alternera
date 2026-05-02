defmodule ReactiveProxy.Proxy.Streaming.RecorderIntegrationTest do
  @moduledoc """
  Integration tests for ReactiveProxy.Proxy.HttpExchangeRecorder when invoked
  by the streaming forwarding path.

  See specs/023-streaming-proxy/contracts/recorder-tee.md and
  FR-033, FR-033a, FR-034, FR-035, FR-029h.

  These tests are written before the streaming forwarder exists (TDD red
  phase). They will fail until:
    - the streaming forwarder hands the recorder `forwarding_mode: :streaming`
      with raw_headers preserved (T046)
    - inbound/outbound connection rows are linked (FR-033a)
    - independent recorder-side decompression for storage (FR-029h)

  Some assertions exercise the recorder directly via its public API so we can
  drive it without a real proxy connection.
  """

  use ReactiveProxy.DataCase, async: false
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.DataMasker
  alias ReactiveProxy.DataRedactor
  alias ReactiveProxy.Proxy.HttpExchangeRecorder
  alias ReactiveProxy.Proxy.Response
  alias ReactiveProxy.Repo
  alias ReactiveProxy.SettingsCache
  alias ReactiveProxy.TrafficRepo

  @moduletag :use_traffic_repo

  defp gzip(bin) do
    z = :zlib.open()
    :zlib.deflateInit(z, :default, :deflated, 16 + 15, 8, :default)
    compressed = :zlib.deflate(z, bin, :finish)
    :zlib.deflateEnd(z)
    :zlib.close(z)
    IO.iodata_to_binary(compressed)
  end

  defp build_prepared_request(tenant_id, overrides \\ %{}) do
    base = %{
      record_id: Ecto.UUID.generate(),
      method: "GET",
      url: "https://upstream.test/path",
      headers: %{"accept" => "*/*"},
      query_params: %{},
      client_ip: "127.0.0.1",
      user_agent: "ex-unit",
      requested_at: DateTime.utc_now(),
      auth_method: :none,
      auth_ip: "127.0.0.1",
      tenant_id: tenant_id,
      proxy_user_id: nil,
      client_protocol: "HTTP/1.1",
      forwarding_mode: :streaming,
      inbound_connection_id: nil,
      outbound_connection_id: nil,
      raw_request_headers: nil,
      matching_rules: [],
      record_execution: false
    }

    Map.merge(base, overrides)
  end

  defp build_response(overrides \\ %{}) do
    base = %Response{
      status: 200,
      headers: %{"content-type" => "text/plain"},
      body: "ok",
      trailers: []
    }

    struct(base, overrides)
  end

  defp wait_for_persisted_exchange(record_id, attempts \\ 50) do
    case TrafficRepo.query(
           "SELECT id, forwarding_mode, request_headers, response_headers, request_body, response_body, inbound_connection_id, outbound_connection_id FROM http_exchanges WHERE id = $1",
           [Ecto.UUID.dump!(record_id) |> elem(1)]
         ) do
      {:ok, %{rows: [row]}} ->
        {:ok, row}

      _ when attempts > 0 ->
        Process.sleep(20)
        wait_for_persisted_exchange(record_id, attempts - 1)

      other ->
        {:error, other}
    end
  end

  describe "forwarding_mode :streaming" do
    test "streaming exchange persists with forwarding_mode = :streaming" do
      tenant = create_tenant(%{})
      SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

      prepared = build_prepared_request(tenant.id)
      response = build_response()

      HttpExchangeRecorder.record_exchange_async(prepared, response, 1500, 0)

      assert {:ok, [_id, mode | _]} = wait_for_persisted_exchange(prepared.record_id)
      # `:streaming` is one of the values allowed by the http_exchanges
      # constraint after T002. The recorder MUST persist it without
      # falling back to :parse_reserialize.
      assert to_string(mode) == "streaming"
    end
  end

  describe "FR-035: HTTP/1.1 raw_headers preserve original case" do
    test "request and response headers retain their original case from raw wire bytes" do
      tenant = create_tenant(%{})
      SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

      # Streaming path provides raw header views (case-preserved) alongside
      # the case-normalized parser output. The recorder MUST source from the
      # raw view per FR-035.
      raw_request_headers = [
        {"Connection", "Upgrade"},
        {"Upgrade", "websocket"},
        {"Sec-WebSocket-Key", "dGhlIHNhbXBsZSBub25jZQ=="}
      ]

      raw_response_headers = [
        {"Content-Type", "text/plain"},
        {"X-Custom-Case-Sensitive", "MixedCase"}
      ]

      prepared =
        build_prepared_request(tenant.id, %{
          raw_request_headers: raw_request_headers
        })

      response =
        build_response(%{
          headers: %{"content-type" => "text/plain"},
          raw_response_headers: raw_response_headers
        })

      HttpExchangeRecorder.record_exchange_async(prepared, response, 1500, 0)

      assert {:ok, [_id, _mode, request_headers, response_headers | _]} =
               wait_for_persisted_exchange(prepared.record_id)

      # request_headers and response_headers are stored as JSONB; the
      # streaming-path recorder MUST preserve the case observed on the wire.
      assert request_headers
             |> inspect()
             |> String.contains?("Connection")

      assert request_headers
             |> inspect()
             |> String.contains?("Upgrade")

      assert response_headers
             |> inspect()
             |> String.contains?("X-Custom-Case-Sensitive")
    end
  end

  describe "FR-033a: inbound and outbound connection IDs linked" do
    test "exchange row has both inbound_connection_id and outbound_connection_id set" do
      tenant = create_tenant(%{})
      SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

      inbound_id = Ecto.UUID.generate()
      outbound_id = Ecto.UUID.generate()

      prepared =
        build_prepared_request(tenant.id, %{
          inbound_connection_id: inbound_id,
          outbound_connection_id: outbound_id
        })

      HttpExchangeRecorder.record_exchange_async(prepared, build_response(), 1500, 0)

      assert {:ok, row} = wait_for_persisted_exchange(prepared.record_id)
      [_id, _mode, _req_h, _resp_h, _req_b, _resp_b, in_id, out_id] = row

      assert in_id != nil
      assert out_id != nil
    end
  end

  describe "FR-029h: recorder decompresses bodies independently of inspection buffer" do
    test "gzip-encoded request body is stored decompressed" do
      tenant = create_tenant(%{})
      SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

      plain = "the quick brown fox"
      compressed = gzip(plain)

      prepared =
        build_prepared_request(tenant.id, %{
          method: "POST",
          headers: %{
            "content-type" => "application/octet-stream",
            "content-encoding" => "gzip"
          },
          body: compressed
        })

      HttpExchangeRecorder.record_exchange_async(prepared, build_response(), 1500, 0)

      assert {:ok, [_id, _mode, _req_h, _resp_h, request_body | _]} =
               wait_for_persisted_exchange(prepared.record_id)

      # Recorder-side decompression: the stored body must be the decoded view,
      # independent of any inspection-buffer state (FR-029h).
      assert request_body
             |> inspect()
             |> String.contains?("the quick brown fox")
    end
  end

  describe "masking and redaction on the streaming view" do
    test "masking pattern is applied to recorded header value" do
      tenant =
        create_tenant(%{
          mask_headers: ["x-api-key"]
        })

      SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

      prepared =
        build_prepared_request(tenant.id, %{
          headers: %{"x-api-key" => "super-secret-token"}
        })

      HttpExchangeRecorder.record_exchange_async(prepared, build_response(), 1500, 0)

      assert {:ok, [_id, _mode, request_headers | _]} =
               wait_for_persisted_exchange(prepared.record_id)

      # The masked value must NOT appear in plaintext.
      refute request_headers
             |> inspect()
             |> String.contains?("super-secret-token")
    end

    test "redaction is applied when redaction_enabled true" do
      tenant =
        create_tenant(%{
          redaction_enabled: true,
          redact_headers: ["authorization"],
          redact_query_params: [],
          redact_body_patterns: []
        })

      SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

      prepared =
        build_prepared_request(tenant.id, %{
          headers: %{"authorization" => "Bearer plaintext-token"}
        })

      HttpExchangeRecorder.record_exchange_async(prepared, build_response(), 1500, 0)

      assert {:ok, [_id, _mode, request_headers | _]} =
               wait_for_persisted_exchange(prepared.record_id)

      refute request_headers
             |> inspect()
             |> String.contains?("plaintext-token")

      # DataRedactor replaces with [REDACTED] sentinel by convention.
      assert request_headers
             |> inspect()
             |> String.contains?("REDACTED")
    end

    test "DataMasker direct invocation on streaming-path headers (sanity)" do
      tenant =
        create_tenant(%{
          mask_headers: ["x-secret"]
        })

      SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

      headers = %{"x-secret" => "value-to-mask", "other" => "kept"}

      masked = DataMasker.mask_headers(headers, tenant.id)

      assert masked["other"] == "kept"
      refute masked["x-secret"] == "value-to-mask"
    end

    test "DataRedactor direct invocation on streaming-path headers (sanity)" do
      tenant =
        create_tenant(%{
          redaction_enabled: true,
          redact_headers: ["x-redact"]
        })

      SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

      headers = %{"x-redact" => "to-redact", "other" => "kept"}

      redacted = DataRedactor.redact_headers(headers, tenant.id)

      assert redacted["other"] == "kept"
      assert redacted["x-redact"] == "[REDACTED]"
    end

    # Suppress unused-alias warnings for aliases that are referenced only in
    # forward-looking assertions.
    @doc false
    def _unused_aliases, do: {Repo}
  end
end
