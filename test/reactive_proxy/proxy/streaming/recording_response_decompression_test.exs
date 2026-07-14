defmodule ReactiveProxy.Proxy.Streaming.RecordingResponseDecompressionTest do
  @moduledoc """
  The streaming `Recording` path must decompress the response body AT CAPTURE
  (before truncation), mirroring the SSL `StreamingBodyCollector`. Otherwise a
  large compressed body truncated to the inline threshold is stored as an
  un-inflatable gzip prefix and renders as raw binary in the monitor.

  Contract asserted here (against the persisted `http_exchanges` row):

    * a truncated gzip body is stored as a READABLE decoded prefix, with
      `response_body_decompressed = true` and `response_body_size` = the WIRE
      (compressed) byte count — not the decoded size.
    * the recorder does NOT re-decompress (the `content-encoding: gzip` header
      still stands) — the `body_decompressed` flag on the response short-
      circuits the commit-time decompression.
    * with tenant decompression disabled, the body is stored raw (compressed),
      `response_body_decompressed = false`.
  """

  use ReactiveProxy.DataCase, async: false
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Proxy.Streaming.Recording
  alias ReactiveProxy.SettingsCache
  alias ReactiveProxy.TrafficRepo

  @moduletag :use_traffic_repo

  setup do
    tenant = create_tenant(%{})
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    %{tenant: tenant}
  end

  defp gzip(bin) do
    z = :zlib.open()
    :zlib.deflateInit(z, :default, :deflated, 16 + 15, 8, :default)
    compressed = :zlib.deflate(z, bin, :finish)
    :zlib.deflateEnd(z)
    :zlib.close(z)
    IO.iodata_to_binary(compressed)
  end

  defp emit_gzip_response(tenant_id, plain, opts) do
    threshold = Keyword.fetch!(opts, :threshold)
    compressed = gzip(plain)

    acc =
      Recording.start_stream(
        request_headers: [
          {":method", "GET"},
          {":scheme", "https"},
          {":authority", "upstream.test"},
          {":path", "/body"}
        ],
        on_overflow: Keyword.get(opts, :on_overflow, :truncate),
        threshold: threshold,
        tenant_id: tenant_id,
        url: "https://upstream.test/body"
      )
      |> Recording.capture_response_headers([
        {":status", "200"},
        {"content-type", "application/json"},
        {"content-encoding", "gzip"}
      ])
      |> Recording.capture_response_data(compressed)

    assert {:ok, view} =
             Recording.emit(acc, %{
               tenant_id: tenant_id,
               client_ip: "127.0.0.1",
               client_protocol: "HTTP/1.1"
             })

    {view, compressed}
  end

  defp wait_for_row(record_id, attempts \\ 100) do
    case TrafficRepo.query(
           """
           SELECT response_text_body, response_binary_body, response_body_size,
                  response_is_truncated, response_body_decompressed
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

  test "truncated gzip body is stored as a readable decoded prefix", %{tenant: tenant} do
    # A JSON body that compresses well but whose DECODED size far exceeds the
    # inline threshold, forcing truncation of the decoded stream.
    plain = ~s({"items":[) <> String.duplicate(~s({"k":"value"},), 400) <> ~s(]})
    threshold = 128

    {view, compressed} = emit_gzip_response(tenant.id, plain, threshold: threshold)

    assert {:ok, [text_body, binary_body, size, truncated, decompressed]} =
             wait_for_row(view.id)

    # Stored as a readable decoded JSON prefix — NOT the gzip wire bytes.
    assert is_binary(text_body)
    assert is_nil(binary_body)
    assert String.starts_with?(text_body, ~s({"items":[))
    assert byte_size(text_body) <= threshold

    # Flagged decompressed and truncated…
    assert decompressed == true
    assert truncated == true

    # …and the reported size is the WIRE (compressed) size, not the decoded one.
    assert size == byte_size(compressed)
  end

  test "small gzip body is stored fully decompressed with the wire size", %{tenant: tenant} do
    plain = ~s({"hello":"world","n":) <> String.duplicate("1", 20) <> "}"
    # Threshold larger than the decoded body → no truncation.
    threshold = 64 * 1024

    {view, compressed} = emit_gzip_response(tenant.id, plain, threshold: threshold)

    assert {:ok, [text_body, _binary, size, truncated, decompressed]} = wait_for_row(view.id)

    assert text_body == plain
    assert decompressed == true
    assert truncated in [false, nil]
    assert size == byte_size(compressed)
  end

  test "decompression disabled stores the raw compressed body", %{tenant: tenant} do
    # Turn off response decompression for this tenant. The Recording path and the
    # recorder both read the flag through SettingsCache, so seeding the cache
    # with the disabled struct is sufficient (no DB write needed).
    tenant = %{tenant | enable_response_decompression: false}
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    plain = ~s({"hello":"world"}) <> String.duplicate(" ", 200)
    threshold = 64 * 1024

    {view, compressed} = emit_gzip_response(tenant.id, plain, threshold: threshold)

    assert {:ok, [text_body, binary_body, _size, _truncated, decompressed]} =
             wait_for_row(view.id)

    stored = text_body || binary_body
    assert stored == compressed
    assert decompressed in [false, nil]
  end
end
