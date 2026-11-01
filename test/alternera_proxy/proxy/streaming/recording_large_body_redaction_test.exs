defmodule AlterneraProxy.Proxy.Streaming.RecordingLargeBodyRedactionTest do
  @moduledoc """
  A spilled body past the realization ceiling is never read whole. Under
  body redaction the recorder's async commit task redacts the file in place
  (`DataRedactor.StagedFile`), and one it cannot redact is not kept.
  """

  # async: false — lowers the ceiling through the global :proxy_defaults app env.
  use AlterneraProxy.DataCase, async: false
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Proxy.Streaming.Recording
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxy.TrafficRepo

  @moduletag :use_traffic_repo

  @threshold 64
  @ceiling 1_000

  setup do
    defaults = Application.get_env(:alternera_proxy, :proxy_defaults, [])

    Application.put_env(
      :alternera_proxy,
      :proxy_defaults,
      Keyword.put(defaults, :max_decompressed_body_bytes, @ceiling)
    )

    on_exit(fn -> Application.put_env(:alternera_proxy, :proxy_defaults, defaults) end)

    tenant =
      create_tenant(%{redaction_enabled: true, redact_body_patterns: ["secret=\\w+"]})

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    %{tenant: tenant}
  end

  defp response_acc(tenant_id, body, response_headers \\ []) do
    Recording.start_stream(
      request_headers: [
        {":method", "GET"},
        {":scheme", "https"},
        {":authority", "upstream.test"},
        {":path", "/large"}
      ],
      on_overflow: :spill_to_file,
      threshold: @threshold,
      tenant_id: tenant_id,
      url: "https://upstream.test/large"
    )
    |> Recording.capture_response_headers(
      [{":status", "200"}, {"content-type", "text/plain"}] ++ response_headers
    )
    |> Recording.capture_response_data(body)
  end

  defp request_acc(tenant_id, body) do
    Recording.start_stream(
      request_headers: [
        {":method", "POST"},
        {":scheme", "https"},
        {":authority", "upstream.test"},
        {":path", "/large"},
        {"content-type", "text/plain"}
      ],
      on_overflow: :spill_to_file,
      threshold: @threshold,
      tenant_id: tenant_id,
      url: "https://upstream.test/large"
    )
    |> Recording.capture_request_data(body)
    |> Recording.capture_response_headers([{":status", "200"}])
  end

  defp emit(acc, tenant_id) do
    Recording.emit(acc, %{
      tenant_id: tenant_id,
      client_ip: "127.0.0.1",
      client_protocol: "HTTP/1.1"
    })
  end

  defp wait_for_row(record_id, side, attempts \\ 150) do
    case TrafficRepo.query(
           "SELECT #{side}_storage_type, #{side}_body_file_path, #{side}_body_size " <>
             "FROM http_exchanges WHERE id = $1",
           [Ecto.UUID.dump!(record_id)]
         ) do
      {:ok, %{rows: [row]}} ->
        row

      _ when attempts > 0 ->
        Process.sleep(20)
        wait_for_row(record_id, side, attempts - 1)

      other ->
        flunk("no row: #{inspect(other)}")
    end
  end

  defp large_text, do: String.duplicate("padding ", 200) <> "secret=hunter2 " <> "the end"

  test "redacts a response body past the ceiling in its file", %{tenant: tenant} do
    body = large_text()
    assert byte_size(body) > @ceiling

    acc = response_acc(tenant.id, body)
    path = acc.response_body_tee.file_path

    assert {:ok, view} = emit(acc, tenant.id)

    assert [_type, ^path, _size] = wait_for_row(view.id, "response")

    stored = File.read!(path)
    refute stored =~ "hunter2"
    assert stored =~ "secret=[REDACTED]"
    assert String.ends_with?(stored, "the end")
    File.rm(path)
  end

  test "redacts a request body past the ceiling in its file", %{tenant: tenant} do
    acc = request_acc(tenant.id, large_text())
    path = acc.request_body_tee.file_path

    assert {:ok, view} = emit(acc, tenant.id)

    assert [_type, ^path, _size] = wait_for_row(view.id, "request")

    refute File.read!(path) =~ "hunter2"
    File.rm(path)
  end

  test "keeps a body past the ceiling verbatim when its side has no patterns" do
    tenant = create_tenant(%{})
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    body = large_text()
    acc = response_acc(tenant.id, body)
    path = acc.response_body_tee.file_path

    assert {:ok, view} = emit(acc, tenant.id)

    assert [_type, ^path, _size] = wait_for_row(view.id, "response")

    assert File.read!(path) == body
    File.rm(path)
  end

  test "does not keep a compressed body past the ceiling", %{tenant: tenant} do
    body = :zlib.gzip(Base.encode16(:crypto.strong_rand_bytes(2_000)) <> " secret=hunter2")
    assert byte_size(body) > @ceiling

    acc = response_acc(tenant.id, body, [{"content-encoding", "gzip"}])
    path = acc.response_body_tee.file_path

    assert {:ok, view} = emit(acc, tenant.id)

    assert ["capture_failed", nil, _size] = wait_for_row(view.id, "response")
    refute File.exists?(path)
  end
end
