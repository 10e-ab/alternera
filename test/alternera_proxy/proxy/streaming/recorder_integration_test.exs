defmodule AlterneraProxy.Proxy.Streaming.RecorderIntegrationTest do
  @moduledoc """
  Integration tests for AlterneraProxy.Proxy.HttpExchangeRecorder when invoked
  by the streaming forwarding path.

  See specs/023-streaming-proxy/contracts/recorder-tee.md and
  FR-033, FR-033a, FR-034, FR-035, FR-029h.

  These pin the recorder contracts the streaming path relies on:
    - the caller hands the recorder case-preserved header maps and the
      recorder stores them without normalizing case (FR-035)
    - outbound connection ids ride `response.private` (FR-033a)
    - recorder-side decompression for storage (FR-029h)
    - request headers are redacted by the CALLER (the streaming view does
      this in `Recording`); the recorder itself redacts response headers
      and trailers; masking is a display-layer concern (DataMasker runs in
      the web components, never at rest)

  Some assertions exercise the recorder directly via its public API so we can
  drive it without a real proxy connection.
  """

  use AlterneraProxy.DataCase, async: false
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.DataMasker
  alias AlterneraProxy.DataRedactor
  alias AlterneraProxy.Proxy.HttpExchangeRecorder
  alias AlterneraProxy.Proxy.Response
  alias AlterneraProxy.Repo
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxy.TrafficRepo

  @moduletag :use_traffic_repo

  defp gzip(bin) do
    z = :zlib.open()
    :zlib.deflateInit(z, :default, :deflated, 16 + 15, 8, :default)
    compressed = :zlib.deflate(z, bin, :finish)
    :zlib.deflateEnd(z)
    :zlib.close(z)
    IO.iodata_to_binary(compressed)
  end

  defp build_prepared_request(tenant_id, overrides) do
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
      inbound_connection_id: nil,
      outbound_connection_id: nil,
      raw_request_headers: nil,
      matching_pipelines: [],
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
           "SELECT id, request_headers, response_headers, request_text_body, response_text_body, inbound_connection_id, outbound_connection_id FROM http_exchanges WHERE id = $1",
           [Ecto.UUID.dump!(record_id)]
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

  describe "FR-035: HTTP/1.1 raw_headers preserve original case" do
    test "request and response headers retain their original case from raw wire bytes" do
      tenant = create_tenant(%{})
      SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

      # The streaming path hands the recorder case-preserved header MAPS
      # (Recording.headers_to_map keeps original wire casing). The
      # recorder must store them without normalizing case (FR-035).
      prepared =
        build_prepared_request(tenant.id, %{
          headers: %{
            "Connection" => "Upgrade",
            "Upgrade" => "websocket",
            "Sec-WebSocket-Key" => "dGhlIHNhbXBsZSBub25jZQ=="
          }
        })

      response =
        build_response(%{
          headers: %{
            "Content-Type" => "text/plain",
            "X-Custom-Case-Sensitive" => "MixedCase"
          }
        })

      HttpExchangeRecorder.record_exchange_async(prepared, response, 1500, 0)

      assert {:ok, [_id, request_headers, response_headers | _]} =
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

      # Contract: inbound id rides prepared_request; outbound id rides
      # response.private (where the streaming Recording path threads it —
      # the recorder reads it via extract_protocol_info/1).
      prepared =
        build_prepared_request(tenant.id, %{
          inbound_connection_id: inbound_id
        })

      response =
        build_response(%{
          private: %{outbound_connection_id: outbound_id}
        })

      HttpExchangeRecorder.record_exchange_async(prepared, response, 1500, 0)

      assert {:ok, row} = wait_for_persisted_exchange(prepared.record_id)
      [_id, _req_h, _resp_h, _req_b, _resp_b, in_id, out_id] = row

      assert in_id != nil
      assert out_id != nil
    end
  end

  describe "upstream_protocol: nil from the codecs means no upstream was contacted" do
    # The streaming codecs stamp `upstream_protocol: nil` for mock-served
    # exchanges (H1PoolForwarder.emit_mock_recording, H2HolderCodec mock
    # branch). The recorder must store that NULL — not coerce it to HTTP/1.1 —
    # so the `none` protocol filter and Protocol Flow can tell a mock from a
    # real H1 fetch. An ABSENT key is the legacy H1-only path and stays HTTP/1.1.
    for {label, private, expected} <- [
          {"present nil is stored as NULL", %{upstream_protocol: nil}, nil},
          {"absent key means legacy H1", %{}, "HTTP/1.1"},
          {"explicit value is stored verbatim", %{upstream_protocol: "HTTP/2"}, "HTTP/2"}
        ] do
      test label do
        tenant = create_tenant(%{})
        SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

        prepared = build_prepared_request(tenant.id, %{})
        response = build_response(%{private: unquote(Macro.escape(private))})

        HttpExchangeRecorder.record_exchange_async(prepared, response, 1500, 0)

        assert {:ok, stored} = wait_for_upstream_protocol(prepared.record_id)
        assert stored == unquote(expected)
      end
    end
  end

  defp wait_for_upstream_protocol(record_id, attempts \\ 50) do
    case TrafficRepo.query(
           "SELECT upstream_protocol FROM http_exchanges WHERE id = $1",
           [Ecto.UUID.dump!(record_id)]
         ) do
      {:ok, %{rows: [[value]]}} ->
        {:ok, value}

      _ when attempts > 0 ->
        Process.sleep(20)
        wait_for_upstream_protocol(record_id, attempts - 1)

      other ->
        {:error, other}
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
            "content-type" => "text/plain",
            "content-encoding" => "gzip"
          },
          body: compressed
        })

      HttpExchangeRecorder.record_exchange_async(prepared, build_response(), 1500, 0)

      assert {:ok, [_id, _req_h, _resp_h, request_body | _]} =
               wait_for_persisted_exchange(prepared.record_id)

      # Recorder-side decompression: the stored body must be the decoded view,
      # independent of any inspection-buffer state (FR-029h).
      assert request_body
             |> inspect()
             |> String.contains?("the quick brown fox")
    end
  end

  describe "masking and redaction on the streaming view" do
    test "masking is a display-layer concern: stored at rest, masked by the view" do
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

      assert {:ok, [_id, request_headers | _]} =
               wait_for_persisted_exchange(prepared.record_id)

      # DataMasker is reversible display masking (web components call
      # config_masked_key?/3 at render time); the at-rest row keeps the
      # value. Irreversible at-rest protection is DataRedactor's job
      # (see the redaction tests below).
      assert request_headers
             |> inspect()
             |> String.contains?("super-secret-token")

      settings = SettingsCache.get_settings(tenant.id)
      mask_list = Map.get(settings, :mask_headers, [])
      assert DataMasker.config_masked_key?("x-api-key", true, mask_list)
    end

    test "redaction: request headers are redacted by the caller, response headers by the recorder" do
      tenant =
        create_tenant(%{
          redaction_enabled: true,
          redact_headers: ["authorization", "x-upstream-secret"],
          redact_query_params: [],
          redact_body_patterns: []
        })

      SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

      # The streaming view (Recording.do_emit_recording) redacts request
      # headers BEFORE handing them to the recorder — the recorder's
      # contract is that prepared_request.headers arrive already redacted.
      request_headers_redacted =
        DataRedactor.redact_headers(%{"authorization" => "Bearer plaintext-token"}, tenant.id)

      prepared =
        build_prepared_request(tenant.id, %{
          headers: request_headers_redacted
        })

      # Response headers, by contrast, are redacted by the recorder itself
      # (store_response_body / build_exchange_attrs).
      response =
        build_response(%{
          headers: %{
            "content-type" => "text/plain",
            "x-upstream-secret" => "upstream-plaintext-token"
          }
        })

      HttpExchangeRecorder.record_exchange_async(prepared, response, 1500, 0)

      assert {:ok, [_id, request_headers, response_headers | _]} =
               wait_for_persisted_exchange(prepared.record_id)

      refute request_headers
             |> inspect()
             |> String.contains?("plaintext-token")

      # DataRedactor replaces with [REDACTED] sentinel by convention.
      assert request_headers
             |> inspect()
             |> String.contains?("REDACTED")

      refute response_headers
             |> inspect()
             |> String.contains?("upstream-plaintext-token")

      assert response_headers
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
