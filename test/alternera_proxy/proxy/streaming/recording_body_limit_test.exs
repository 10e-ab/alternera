defmodule AlterneraProxy.Proxy.Streaming.RecordingBodyLimitTest do
  @moduledoc """
  The tenant's recording limit (`body_max_size_bytes`) on the streaming
  path: the tee stops writing a spilled body at the limit, and the row is
  marked truncated with the body's whole size, whether the tee's file is
  stored as it is or goes back through the recorder's redaction pipeline.
  A request feeding auto-mock is exempt: the mock gets the whole body.
  """

  # async: false — the recorder redacts a spilled body in its commit task,
  # which reads the global settings cache, not an async test's own instance.

  use AlterneraProxy.DataCase, async: false
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Proxy.Streaming.Recording
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxy.TrafficRepo

  @moduletag :use_traffic_repo

  @threshold 64
  @limit 1_000

  defp tenant(attrs) do
    tenant =
      create_tenant(
        Map.merge(
          %{body_max_size_bytes: @limit, save_large_payload_to_file_domains: ["upstream.test"]},
          attrs
        )
      )

    SettingsCache.update_tenant_settings_sync(
      tenant.id,
      Ash.get!(Tenant, tenant.id, authorize?: false)
    )

    tenant
  end

  defp start(tenant_id, extra_request_headers \\ []) do
    Recording.start_stream(
      request_headers:
        [
          {":method", "GET"},
          {":scheme", "https"},
          {":authority", "upstream.test"},
          {":path", "/big"}
        ] ++ extra_request_headers,
      on_overflow: :spill_to_file,
      threshold: @threshold,
      tenant_id: tenant_id,
      url: "https://upstream.test/big"
    )
  end

  defp with_response(acc, body) do
    acc
    |> Recording.capture_response_headers([{":status", "200"}, {"content-type", "text/plain"}])
    |> Recording.capture_response_data(body)
  end

  defp emit(acc, tenant_id) do
    Recording.emit(acc, %{
      tenant_id: tenant_id,
      client_ip: "127.0.0.1",
      client_protocol: "HTTP/1.1"
    })
  end

  defp wait_for_row(record_id, attempts \\ 150) do
    case TrafficRepo.query(
           """
           SELECT response_body_size, response_is_truncated, response_body_file_path,
                  response_text_body
           FROM http_exchanges WHERE id = $1
           """,
           [Ecto.UUID.dump!(record_id)]
         ) do
      {:ok, %{rows: [row]}} ->
        row

      _ when attempts > 0 ->
        Process.sleep(20)
        wait_for_row(record_id, attempts - 1)

      other ->
        flunk("no row for #{record_id}: #{inspect(other)}")
    end
  end

  defp body, do: :binary.copy("abcdefghij", 300)

  test "a spilled body stops at the limit and is recorded truncated" do
    tenant = tenant(%{})
    acc = tenant.id |> start() |> with_response(body())

    assert acc.response_body_tee.mode == :capped
    assert File.stat!(acc.response_body_tee.file_path).size == @limit

    assert {:ok, view} = emit(acc, tenant.id)
    [size, truncated?, path, nil] = wait_for_row(view.id)
    on_exit(fn -> path && File.rm(path) end)

    assert size == byte_size(body())
    assert truncated? == true
    assert File.read!(path) == binary_part(body(), 0, @limit)
  end

  # The recorder redacts the tee's file: the prefix it holds is under the
  # installation's inline threshold, so it is stored inline.
  test "under body redaction the recorder keeps the mark" do
    tenant = tenant(%{redaction_enabled: true, redact_body_patterns: ["secret=\\w+"]})
    acc = tenant.id |> start() |> with_response("secret=abc " <> body())

    assert {:ok, view} = emit(acc, tenant.id)
    [size, truncated?, nil, stored] = wait_for_row(view.id)

    assert size == byte_size(body()) + 11
    assert truncated? == true
    refute stored =~ "secret=abc"
    assert stored =~ "[REDACTED]"
    assert byte_size(stored) <= @limit
  end

  test "a request feeding auto-mock keeps the whole body" do
    tenant = tenant(%{})

    acc =
      tenant.id
      |> start([{"alternera-proxy-test-create", "mock"}])
      |> with_response(body())

    assert acc.response_body_tee.mode == :file
    assert {:ok, view} = emit(acc, tenant.id)
    assert view.response_is_truncated == false
    assert view.response_body_size == byte_size(body())
  end
end
