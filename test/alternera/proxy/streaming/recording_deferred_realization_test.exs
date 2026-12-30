defmodule Alternera.Proxy.Streaming.RecordingDeferredRealizationTest do
  @moduledoc """
  7.3 — `Recording.emit/2` must not do blocking `File.read` in the codec
  process for file-spilled bodies that need the recorder pipeline
  (compressed / body-redaction). The read is deferred into
  `HttpExchangeRecorder`'s async commit task via the
  `realize_before_store: true` storage marker — EXCEPT when the request
  carries a ALTERNERA-TEST-* header, because then the returned
  exchange view feeds auto-mock and needs the body content synchronously.

  Observable contract used here:

    * deferred: the view's response body is empty (nothing was read in
      the emit caller); the staging file is consumed by the async commit;
      the persisted row carries the DECOMPRESSED body (the pipeline ran).
    * sync (auto-mock header): the view carries the staged bytes. Capture-
      time decompression is scoped to `:truncate` captures, so a spilled
      staging file holds the WIRE (still-compressed) bytes — that's what
      the view carries; the persisted row is decompressed by the pipeline.
  """

  use Alternera.DataCase, async: true
  import Alternera.TestHelpers

  alias Alternera.Proxy.Streaming.Recording
  alias Alternera.SettingsCache
  alias Alternera.TrafficRepo

  @moduletag :use_traffic_repo

  # Small threshold so a modest body spills the tee to file.
  @threshold 64

  setup do
    tenant = create_tenant(%{})
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    %{tenant: tenant}
  end

  # Accumulate a gzip response body large enough to spill to file, with
  # content-encoding: gzip so `needs_recorder_pipeline?` reroutes it.
  defp acc_with_spilled_gzip_response(tenant_id, plain, extra_request_headers) do
    compressed = :zlib.gzip(plain)
    assert byte_size(compressed) > @threshold, "test body must exceed the spill threshold"

    Recording.start_stream(
      request_headers:
        [
          {":method", "GET"},
          {":scheme", "https"},
          {":authority", "upstream.test"},
          {":path", "/deferred"}
        ] ++ extra_request_headers,
      on_overflow: :spill_to_file,
      threshold: @threshold,
      tenant_id: tenant_id,
      url: "https://upstream.test/deferred"
    )
    |> Recording.capture_response_headers([
      {":status", "200"},
      {"content-type", "text/plain"},
      {"content-encoding", "gzip"}
    ])
    |> Recording.capture_response_data(compressed)
  end

  defp wait_for_persisted_body(record_id, attempts \\ 100) do
    case TrafficRepo.query(
           "SELECT response_text_body, response_body_size FROM http_exchanges WHERE id = $1",
           [Ecto.UUID.dump!(record_id)]
         ) do
      {:ok, %{rows: [row]}} ->
        {:ok, row}

      _ when attempts > 0 ->
        Process.sleep(20)
        wait_for_persisted_body(record_id, attempts - 1)

      other ->
        {:error, other}
    end
  end

  defp wait_for_deleted(path, attempts \\ 100) do
    cond do
      not File.exists?(path) ->
        :ok

      attempts == 0 ->
        {:error, :still_exists}

      true ->
        Process.sleep(20)
        wait_for_deleted(path, attempts - 1)
    end
  end

  # Printable but incompressible, so the gzip output stays over the spill
  # threshold (repeated text compresses below it).
  defp random_text(bytes), do: Base.encode16(:crypto.strong_rand_bytes(bytes))

  test "file-spilled compressed body defers realization to the async commit", %{tenant: tenant} do
    plain = random_text(512)
    acc = acc_with_spilled_gzip_response(tenant.id, plain, [])

    staging_path = acc.response_body_tee.file_path
    assert is_binary(staging_path) and File.exists?(staging_path)

    assert {:ok, view} =
             Recording.emit(acc, %{
               tenant_id: tenant.id,
               client_ip: "127.0.0.1",
               client_protocol: "HTTP/1.1"
             })

    # Deferred: emit did NOT read the staged bytes into the view — the
    # pre-7.3 synchronous realization would have put the raw gzip bytes
    # here (content-type text/plain routes them into response_text_body).
    assert view.response_text_body == nil
    assert view.response_binary_body == nil

    # The async commit consumes the staging file…
    assert :ok = wait_for_deleted(staging_path)

    # …and the persisted row went through the full pipeline: the stored
    # body is the DECOMPRESSED plaintext, not the gzip bytes.
    assert {:ok, [response_text_body, _size]} = wait_for_persisted_body(view.id)
    assert response_text_body == plain
  end

  test "auto-mock header keeps the synchronous realization for the view", %{tenant: tenant} do
    plain = random_text(512)
    compressed = :zlib.gzip(plain)

    acc =
      acc_with_spilled_gzip_response(tenant.id, plain, [
        {"alternera-test-create", "test-#{System.unique_integer([:positive])}"}
      ])

    staging_path = acc.response_body_tee.file_path

    assert {:ok, view} =
             Recording.emit(acc, %{
               tenant_id: tenant.id,
               client_ip: "127.0.0.1",
               client_protocol: "HTTP/1.1"
             })

    # Sync path: the staged (still-compressed) bytes were realized into the
    # view for the auto-mock consumer — capture-time decompression only
    # applies to `:truncate` captures, so a spilled staging file holds the
    # wire bytes. The staging file is gone immediately (consumed by emit
    # itself).
    assert view.response_text_body == compressed
    refute File.exists?(staging_path)
  end

  # Named by the exchange alone, the response's file took the request's
  # place: the record of what was sent held what came back.
  for {name, redact?} <- [{"as captured", false}, {"redacted", true}] do
    test "a request and a response body of one type are two files, #{name}" do
      tenant =
        create_tenant(%{
          redaction_enabled: unquote(redact?),
          redact_body_patterns: [~s("password":"[^"]*")],
          save_large_payload_to_file_domains: ["upstream.test"]
        })

      SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

      size = Alternera.BodyStorage.inline_threshold() + 100
      sent = ~s({"side":"sent","pad":"#{String.duplicate("Q", size)}"})
      answered = ~s({"side":"answered","pad":"#{String.duplicate("R", size + 50)}"})

      acc =
        Recording.start_stream(
          request_headers: [
            {":method", "POST"},
            {":scheme", "https"},
            {":authority", "upstream.test"},
            {":path", "/upload"},
            {"content-type", "application/json"}
          ],
          record_id: Uniq.UUID.uuid7(),
          on_overflow: :spill_to_file,
          threshold: @threshold,
          tenant_id: tenant.id,
          url: "https://upstream.test/upload",
          request_content_type: "application/json"
        )
        |> Recording.capture_request_data(sent)
        |> Recording.capture_response_headers([
          {":status", "200"},
          {"content-type", "application/json"}
        ])
        |> Recording.capture_response_data(answered)

      assert {:ok, view} =
               Recording.emit(acc, %{
                 tenant_id: tenant.id,
                 client_ip: "127.0.0.1",
                 client_protocol: "HTTP/1.1"
               })

      assert {:ok, _row} = wait_for_persisted_body(view.id)

      assert {:ok, %{rows: [[request_path, response_path]]}} =
               TrafficRepo.query(
                 "SELECT request_body_file_path, response_body_file_path FROM http_exchanges WHERE id = $1",
                 [Ecto.UUID.dump!(view.id)]
               )

      on_exit(fn -> Enum.each([request_path, response_path], &(&1 && File.rm(&1))) end)

      assert File.read!(request_path) == sent
      assert File.read!(response_path) == answered
    end
  end

  test "uncompressed spilled body without redaction passes storage through untouched",
       %{tenant: tenant} do
    # No content-encoding, no body redaction → no recorder pipeline needed;
    # the pre-baked file storage is used verbatim (no marker, no reroute).
    body = String.duplicate("plain spilled content! ", 40)

    acc =
      Recording.start_stream(
        request_headers: [
          {":method", "GET"},
          {":scheme", "https"},
          {":authority", "upstream.test"},
          {":path", "/plain"}
        ],
        on_overflow: :spill_to_file,
        threshold: @threshold,
        tenant_id: tenant.id,
        url: "https://upstream.test/plain"
      )
      |> Recording.capture_response_headers([
        {":status", "200"},
        {"content-type", "text/plain"}
      ])
      |> Recording.capture_response_data(body)

    staging_path = acc.response_body_tee.file_path

    assert {:ok, view} =
             Recording.emit(acc, %{
               tenant_id: tenant.id,
               client_ip: "127.0.0.1",
               client_protocol: "HTTP/1.1"
             })

    # Storage short-circuit: the spilled file IS the canonical storage —
    # it must survive (not be consumed as a staging file).
    assert {:ok, [_response_text_body, size]} = wait_for_persisted_body(view.id)
    assert size == byte_size(body)
    assert File.exists?(staging_path)

    File.rm(staging_path)
  end
end
