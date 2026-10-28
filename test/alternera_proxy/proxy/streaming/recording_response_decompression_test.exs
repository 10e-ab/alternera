defmodule AlterneraProxy.Proxy.Streaming.RecordingResponseDecompressionTest do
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

  use AlterneraProxy.DataCase, async: false
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Proxy.Streaming.Recording
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxy.TrafficRepo

  @moduletag :use_traffic_repo

  setup do
    tenant = create_tenant(%{})
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    %{tenant: tenant}
  end

  defp emit_gzip_response(tenant_id, plain, opts) do
    threshold = Keyword.fetch!(opts, :threshold)
    compressed = :zlib.gzip(plain)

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

  # br and zstd stream through different NIF APIs (`:brotli_decoder.stream/2`,
  # `:ezstd.decompress_streaming/2`) than zlib's `:zlib.inflate/2`, with their
  # own statefulness — lock in that the 16KB-slice cap loop and truncation
  # behave the same across all supported encodings, not just gzip.
  for encoding <- ["br", "zstd"] do
    test "truncated #{encoding} body is stored as a readable decoded prefix", %{tenant: tenant} do
      encoding = unquote(encoding)
      plain = ~s({"items":[) <> String.duplicate(~s({"k":"value"},), 400) <> ~s(]})
      {:ok, compressed} = AlterneraProxy.Compression.compress(plain, encoding)
      threshold = 128

      acc =
        Recording.start_stream(
          request_headers: [
            {":method", "GET"},
            {":scheme", "https"},
            {":authority", "upstream.test"},
            {":path", "/body-#{encoding}"}
          ],
          on_overflow: :truncate,
          threshold: threshold,
          tenant_id: tenant.id,
          url: "https://upstream.test/body-#{encoding}"
        )
        |> Recording.capture_response_headers([
          {":status", "200"},
          {"content-type", "application/json"},
          {"content-encoding", encoding}
        ])
        |> Recording.capture_response_data(compressed)

      assert acc.response_decompressed?

      assert {:ok, view} =
               Recording.emit(acc, %{
                 tenant_id: tenant.id,
                 client_ip: "127.0.0.1",
                 client_protocol: "HTTP/1.1"
               })

      assert {:ok, [text_body, binary_body, size, truncated, decompressed]} =
               wait_for_row(view.id)

      assert is_binary(text_body)
      assert is_nil(binary_body)
      assert String.starts_with?(text_body, ~s({"items":[))
      assert byte_size(text_body) <= threshold

      assert decompressed == true
      assert truncated == true
      assert size == byte_size(compressed)
    end
  end

  test "truncated decoded body still goes through redaction" do
    # Pre-fix, the truncated-compressed exclusion in needs_recorder_pipeline?
    # kept the pre-baked storage map verbatim — correct for an un-inflatable
    # gzip prefix, but a capture-DECODED prefix is readable plaintext that
    # must not skip DataRedactor.
    tenant =
      create_tenant(%{
        redaction_enabled: true,
        redact_headers: [],
        redact_query_params: [],
        redact_body_patterns: ["secret-[a-z0-9]+"]
      })

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    plain =
      ~s({"token":"secret-abc123","items":[) <>
        String.duplicate(~s({"k":"value"},), 400) <> ~s(]})

    {view, compressed} = emit_gzip_response(tenant.id, plain, threshold: 256)

    assert {:ok, [text_body, _binary, size, _truncated, decompressed]} =
             wait_for_row(view.id)

    assert is_binary(text_body)
    refute text_body =~ "secret-abc123"
    assert text_body =~ "[REDACTED]"
    assert decompressed == true
    assert size == byte_size(compressed)
  end

  test "mid-stream corruption keeps the clean decoded prefix, marked truncated", %{
    tenant: tenant
  } do
    # First chunk decodes fine, second chunk is garbage. The raw form of the
    # already-decoded prefix is gone, so appending raw bytes would persist
    # mixed decoded+raw garbage that nothing can ever decode — instead the
    # decoded prefix is kept, the capture is marked truncated, and the wire
    # size stays honest.
    plain = ~s({"items":[) <> String.duplicate(~s({"k":"value"},), 100) <> ~s(]})
    compressed = :zlib.gzip(plain)
    valid_prefix = binary_part(compressed, 0, byte_size(compressed) - 8)
    garbage = "XXXX-not-gzip-XXXX"

    acc =
      Recording.start_stream(
        request_headers: [
          {":method", "GET"},
          {":scheme", "https"},
          {":authority", "upstream.test"},
          {":path", "/corrupt"}
        ],
        on_overflow: :truncate,
        threshold: 64 * 1024,
        tenant_id: tenant.id,
        url: "https://upstream.test/corrupt"
      )
      |> Recording.capture_response_headers([
        {":status", "200"},
        {"content-type", "application/json"},
        {"content-encoding", "gzip"}
      ])
      |> Recording.capture_response_data(valid_prefix)
      |> Recording.capture_response_data(garbage)

    assert acc.response_decompressed?

    assert {:ok, view} =
             Recording.emit(acc, %{
               tenant_id: tenant.id,
               client_ip: "127.0.0.1",
               client_protocol: "HTTP/1.1"
             })

    assert {:ok, [text_body, _binary, size, truncated, decompressed]} = wait_for_row(view.id)

    # A clean decoded prefix — never mixed with raw compressed bytes.
    assert is_binary(text_body)
    assert String.starts_with?(text_body, ~s({"items":[))
    refute text_body =~ garbage
    assert decompressed == true
    assert truncated == true
    assert size == byte_size(valid_prefix) + byte_size(garbage)
  end

  test "corruption before any decoded output stores the raw bytes", %{tenant: tenant} do
    # Undecodable from the very first chunk: the tee holds pure raw bytes and
    # the decompressed flag stays false, so the recorder still runs its own
    # best-effort decode at commit (which fails on garbage → stored verbatim).
    garbage = "XXXX-not-gzip-XXXX" <> String.duplicate("Y", 64)

    acc =
      Recording.start_stream(
        request_headers: [
          {":method", "GET"},
          {":scheme", "https"},
          {":authority", "upstream.test"},
          {":path", "/corrupt-first"}
        ],
        on_overflow: :truncate,
        threshold: 64 * 1024,
        tenant_id: tenant.id,
        url: "https://upstream.test/corrupt-first"
      )
      |> Recording.capture_response_headers([
        {":status", "200"},
        {"content-type", "application/json"},
        {"content-encoding", "gzip"}
      ])
      |> Recording.capture_response_data(garbage)

    refute acc.response_decompressed?

    assert {:ok, view} =
             Recording.emit(acc, %{
               tenant_id: tenant.id,
               client_ip: "127.0.0.1",
               client_protocol: "HTTP/1.1"
             })

    assert {:ok, [text_body, binary_body, size, _truncated, decompressed]} = wait_for_row(view.id)

    assert (text_body || binary_body) == garbage
    assert decompressed in [false, nil]
    assert size == byte_size(garbage)
  end

  test "spill-to-file captures store WIRE bytes (no capture-time inflation)", %{tenant: tenant} do
    # Spilled staging files hold the complete body, so the recorder's capped
    # commit-time pipeline decompresses them — inflating at capture instead
    # would write unbounded DECODED bytes to disk (zip-bomb amplification).
    # Printable but incompressible, so the gzip output exceeds the spill
    # threshold (repetitive text would compress below it and stay inline).
    plain = Base.encode16(:crypto.strong_rand_bytes(512))
    compressed = :zlib.gzip(plain)
    assert byte_size(compressed) > 128

    acc =
      Recording.start_stream(
        request_headers: [
          {":method", "GET"},
          {":scheme", "https"},
          {":authority", "upstream.test"},
          {":path", "/spill"}
        ],
        on_overflow: :spill_to_file,
        threshold: 128,
        tenant_id: tenant.id,
        url: "https://upstream.test/spill"
      )
      |> Recording.capture_response_headers([
        {":status", "200"},
        {"content-type", "application/json"},
        {"content-encoding", "gzip"}
      ])
      |> Recording.capture_response_data(compressed)

    # No decompressor was initialized; the staging file holds the wire bytes.
    refute acc.response_decompressed?
    staging_path = acc.response_body_tee.file_path
    assert File.read!(staging_path) == compressed

    assert {:ok, view} =
             Recording.emit(acc, %{
               tenant_id: tenant.id,
               client_ip: "127.0.0.1",
               client_protocol: "HTTP/1.1"
             })

    # The async commit still decompresses (complete file → decode succeeds).
    assert {:ok, [text_body, _binary, size, _truncated, decompressed]} = wait_for_row(view.id)
    assert text_body == plain
    assert decompressed == true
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
