defmodule AlterneraProxy.Proxy.Streaming.RecordingTruncationMarkerTest do
  @moduledoc """
  A `:truncate` capture keeps only the first `threshold` bytes and records
  the true wire size separately. Two things must hold for that shape:

    1. It must be MARKED truncated everywhere it surfaces. When body
       redaction is active, `realize_body_if_needed/4` has to drop BodyTee's
       pre-baked storage map (which carried `is_truncated: true`) so the
       recorder can redact — and the marker used to die there. The stored row
       then claimed a complete body while `size` reported the full length.
       Nothing downstream could tell: a truncated capture is exactly
       `threshold` bytes, so the recorder's own over-the-threshold test can
       never re-derive it.

    2. It must never happen at all for a request that is about to become a
       MOCK. `ALTERNERA-PROXY-TEST-CREATE/UPDATE/DELETE` forces
       `:spill_to_file` regardless of the tenant's
       `save_large_payload_to_file_domains` allowlist, because a mock built
       from a 64 KB prefix replays it as a complete 200.
  """

  use AlterneraProxy.DataCase, async: true
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Proxy.Streaming.Recording
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxy.TrafficRepo

  @moduletag :use_traffic_repo

  @threshold 64

  setup do
    # Body redaction active ⇒ `needs_recorder_pipeline?/3` is true ⇒ the
    # pre-baked truncated-inline storage map gets dropped. This is the exact
    # tenant shape that lost the marker in production.
    tenant =
      create_tenant(%{
        redaction_enabled: true,
        redact_body_patterns: ["(?i)\"secret\"\\s*:\\s*\"[^\"]*\""]
      })

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    %{tenant: tenant}
  end

  defp start(tenant_id, overflow, extra_request_headers) do
    Recording.start_stream(
      request_headers:
        [
          {":method", "GET"},
          {":scheme", "https"},
          {":authority", "upstream.test"},
          {":path", "/big"}
        ] ++ extra_request_headers,
      on_overflow: overflow,
      threshold: @threshold,
      tenant_id: tenant_id,
      url: "https://upstream.test/big"
    )
  end

  defp with_response(acc, body) do
    acc
    |> Recording.capture_response_headers([
      {":status", "200"},
      {"content-type", "application/json"}
    ])
    |> Recording.capture_response_data(body)
  end

  defp emit(acc, tenant_id) do
    Recording.emit(acc, %{
      tenant_id: tenant_id,
      client_ip: "127.0.0.1",
      client_protocol: "HTTP/1.1"
    })
  end

  defp wait_for_row(record_id, attempts \\ 100) do
    case TrafficRepo.query(
           """
           SELECT response_body_size, response_is_truncated, octet_length(response_text_body)
           FROM http_exchanges WHERE id = $1
           """,
           [Ecto.UUID.dump!(record_id)]
         ) do
      {:ok, %{rows: [row]}} ->
        {:ok, row}

      _ when attempts > 0 ->
        Process.sleep(20)
        wait_for_row(record_id, attempts - 1)

      other ->
        {:error, other}
    end
  end

  # Incompressible printable filler so nothing here depends on compression.
  defp json_body(bytes),
    do: ~s({"pad":") <> Base.encode16(:crypto.strong_rand_bytes(bytes)) <> ~s("})

  describe "truncated capture" do
    test "is marked truncated in the view and the persisted row", %{tenant: tenant} do
      body = json_body(400)
      assert byte_size(body) > @threshold

      acc = tenant.id |> start(:truncate, []) |> with_response(body)

      assert {:ok, view} = emit(acc, tenant.id)

      # The view is what AutoMockCreator consumes — it must not present a
      # prefix as a whole body.
      assert view.response_is_truncated == true
      assert view.response_body_size == byte_size(body)
      assert byte_size(view.response_text_body) == @threshold

      assert {:ok, [size, is_truncated, stored_bytes]} = wait_for_row(view.id)
      assert size == byte_size(body)
      assert is_truncated == true
      assert stored_bytes == @threshold
    end

    test "a complete capture is still reported as complete", %{tenant: tenant} do
      body = ~s({"ok":true})
      assert byte_size(body) < @threshold

      acc = tenant.id |> start(:truncate, []) |> with_response(body)

      assert {:ok, view} = emit(acc, tenant.id)
      assert view.response_is_truncated == false
      assert view.response_text_body == body

      assert {:ok, [size, is_truncated, _]} = wait_for_row(view.id)
      assert size == byte_size(body)
      assert is_truncated == false
    end
  end

  describe "auto-mock requests override the truncate strategy" do
    for header <- [
          "alternera-proxy-test-create",
          "alternera-proxy-test-update",
          "alternera-proxy-test-delete"
        ] do
      test "#{header} forces spill-to-file and keeps the whole body", %{tenant: tenant} do
        body = json_body(400)

        acc =
          tenant.id
          |> start(:truncate, [{unquote(header), "mock,spy"}])
          |> with_response(body)

        # The tee spilled instead of truncating, even though the tenant's
        # allowlist is empty (`:truncate` is what overflow_strategy_for
        # returns for an unlisted host).
        assert acc.response_body_tee.mode == :file

        assert {:ok, view} = emit(acc, tenant.id)

        assert view.response_is_truncated == false
        assert view.response_text_body == body
        assert view.response_body_size == byte_size(body)
      end
    end

    test "a plain request keeps :truncate", %{tenant: tenant} do
      acc = tenant.id |> start(:truncate, []) |> with_response(json_body(400))

      assert acc.response_body_tee.mode == :memory
      assert acc.response_body_tee.truncated?
    end

    test "an explicit :discard strategy is never upgraded", %{tenant: tenant} do
      acc =
        tenant.id
        |> start(:discard, [{"alternera-proxy-test-create", "mock"}])
        |> with_response(json_body(400))

      assert acc.response_body_tee.mode == :discard
    end
  end
end
