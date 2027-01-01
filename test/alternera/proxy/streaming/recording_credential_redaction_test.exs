defmodule Alternera.Proxy.Streaming.RecordingCredentialRedactionTest do
  @moduledoc """
  An auth-profile token fetch is recorded like any exchange, but it carries
  credentials both ways: the client secret, password or refresh token in the
  form body, a Basic client credential in `Authorization`, the tokens in the
  response. With `redact_credentials: true` in the ctx (carried on the
  fetch's internal token) none of them reaches the stored row, on a tenant
  whose own redaction is off — the default.
  """

  use Alternera.DataCase, async: true
  import Alternera.TestHelpers

  alias Alternera.DataRedactor
  alias Alternera.Proxy.Streaming.Recording
  alias Alternera.SettingsCache
  alias Alternera.TrafficRepo

  @moduletag :use_traffic_repo

  @request_body "grant_type=client_credentials&client_id=demo&client_secret=s3cret-value"
  @response_body ~s({"access_token":"at-value","refresh_token":"rt-value","token_type":"Bearer"})

  setup do
    %{tenant: create_tenant()}
  end

  defp record(tenant_id, ctx_extra, response_headers \\ []) do
    Recording.start_stream(
      request_headers: [
        {":method", "POST"},
        {":scheme", "https"},
        {":authority", "idp.test"},
        {":path", "/token"},
        {"content-type", "application/x-www-form-urlencoded"},
        {"authorization", "Basic ZGVtbzpzM2NyZXQtdmFsdWU="}
      ],
      on_overflow: :truncate,
      tenant_id: tenant_id,
      url: "https://idp.test/token"
    )
    |> Recording.capture_request_data(@request_body)
    |> Recording.capture_response_headers([
      {":status", "200"},
      {"content-type", "application/json"}
      | response_headers
    ])
    |> Recording.capture_response_data(@response_body)
    |> Recording.emit(
      Map.merge(
        %{tenant_id: tenant_id, client_ip: "127.0.0.1", client_protocol: "HTTP/1.1"},
        ctx_extra
      )
    )
  end

  defp wait_for_row(record_id, attempts \\ 100) do
    case TrafficRepo.query(
           """
           SELECT request_text_body, request_headers, response_text_body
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

  defp header(headers, name) do
    Enum.find_value(headers, fn {k, v} -> if String.downcase(k) == name, do: v end)
  end

  test "a credential exchange is stored with its credentials redacted", %{tenant: tenant} do
    assert {:ok, view} = record(tenant.id, %{redact_credentials: true})

    [request_body, request_headers, response_body] = wait_for_row(view.id)
    stored = inspect([request_body, request_headers, response_body])

    for secret <- ["s3cret-value", "ZGVtbzpzM2NyZXQtdmFsdWU=", "at-value", "rt-value"] do
      refute stored =~ secret, "#{secret} reached the stored row"
    end

    # What is not a credential stays, so a failed grant can still be read.
    assert URI.decode_query(request_body)["grant_type"] == "client_credentials"
    assert URI.decode_query(request_body)["client_id"] == "demo"
    assert Jason.decode!(response_body)["token_type"] == "Bearer"
    assert header(request_headers, "authorization") == DataRedactor.redacted_value()

    # The view auto-mock creation reads is redacted as well.
    refute inspect(view) =~ "s3cret-value"
    refute inspect(view) =~ "at-value"
  end

  test "a credential exchange's response headers are redacted, its own and the tenant's" do
    tenant = create_tenant(%{redaction_enabled: true, redact_headers: ["x-api-key"]})
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    assert {:ok, view} =
             record(tenant.id, %{redact_credentials: true}, [
               {"authorization", "Bearer echoed"},
               {"x-api-key", "k1"},
               {"x-request-id", "r1"}
             ])

    wait_for_row(view.id)

    %{rows: [[stored]]} =
      TrafficRepo.query!("SELECT response_headers FROM http_exchanges WHERE id = $1", [
        Ecto.UUID.dump!(view.id)
      ])

    for headers <- [stored, view.response_headers] do
      assert header(headers, "authorization") == DataRedactor.redacted_value()
      assert header(headers, "x-api-key") == DataRedactor.redacted_value()
      assert header(headers, "x-request-id") == "r1"
    end
  end

  test "an ordinary exchange is stored as captured", %{tenant: tenant} do
    assert {:ok, view} = record(tenant.id, %{})

    [request_body, _request_headers, response_body] = wait_for_row(view.id)

    assert request_body == @request_body
    assert response_body == @response_body
  end
end
