defmodule AlterneraWeb.ImportValidateStatusTest do
  @moduledoc """
  `POST /api/tenants/:id/import/validate` answered 200 with `valid: false`
  in the body, so a caller checking the status alone applied a broken file.
  An invalid preview now answers 422 and still carries the preview.
  """
  use AlterneraWeb.ConnCase, async: true

  import Alternera.TestHelpers

  alias Alternera.ExportImport.Exporter

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    key = create_api_key(user, tenant)

    conn =
      conn
      |> put_req_header("authorization", "Bearer #{key.__metadata__[:plaintext_api_key]}")
      |> put_req_header("content-type", "application/json")

    %{conn: conn, tenant: tenant}
  end

  test "an invalid file answers 422 with the preview", %{conn: conn, tenant: tenant} do
    yaml =
      Exporter.to_yaml(%{
        "format_version" => 1,
        "resource_type" => "test",
        "type" => "mock"
      })

    # Every other refusal is logged; this one left no trace. The test env
    # mutes Logger, so the level is raised for the controller alone.
    Logger.put_module_level(AlterneraWeb.ImportController, :warning)
    on_exit(fn -> Logger.delete_module_level(AlterneraWeb.ImportController) end)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        conn = post(conn, "/api/tenants/#{tenant.id}/import/validate", %{"data" => yaml})
        send(self(), {:response, json_response(conn, 422)})
      end)

    assert_received {:response, %{"data" => %{"valid" => false, "errors" => [error]}}}
    assert error =~ "missing required field: name"
    assert log =~ "Import refused for tenant #{tenant.id}"
    assert log =~ "missing required field: name"
  end

  test "a valid file answers 200", %{conn: conn, tenant: tenant} do
    yaml =
      Exporter.to_yaml(%{
        "format_version" => 1,
        "resource_type" => "test",
        "name" => "Named",
        "type" => "mock"
      })

    conn = post(conn, "/api/tenants/#{tenant.id}/import/validate", %{"data" => yaml})
    assert %{"data" => %{"valid" => true}} = json_response(conn, 200)
  end

  # Plug's own limit for what it keeps in memory is 1 MB; the endpoint sets
  # 8 MB, as for an uploaded file. The bodies are sent as text, so that they
  # are parsed.
  test "a JSON import over 1 MB is read", %{conn: conn, tenant: tenant} do
    body = Jason.encode!(%{"data" => large_yaml()})

    conn = post(conn, "/api/tenants/#{tenant.id}/import/validate", body)
    assert %{"data" => %{"valid" => true}} = json_response(conn, 200)
  end

  test "a multipart text field over 1 MB is read", %{conn: conn, tenant: tenant} do
    conn =
      conn
      |> put_req_header("content-type", "multipart/form-data; boundary=boundary")
      |> post(
        "/api/tenants/#{tenant.id}/import/validate",
        multipart(~s(name="data"), large_yaml())
      )

    assert %{"data" => %{"valid" => true}} = json_response(conn, 200)
  end

  test "a body over 8 MB answers 413 in every form", %{conn: conn, tenant: tenant} do
    text = String.duplicate("x", 8_100_000)

    bodies = [
      {"application/json", Jason.encode!(%{"data" => text})},
      {"multipart/form-data; boundary=boundary", multipart(~s(name="data"), text)},
      {"multipart/form-data; boundary=boundary",
       multipart(~s(name="file"; filename="export.yaml"), text)}
    ]

    for {type, body} <- bodies do
      assert_error_sent 413, fn ->
        conn
        |> put_req_header("content-type", type)
        |> post("/api/tenants/#{tenant.id}/import/validate", body)
      end
    end
  end

  defp multipart(disposition, content) do
    "--boundary\r\ncontent-disposition: form-data; #{disposition}\r\n\r\n" <>
      content <> "\r\n--boundary--\r\n"
  end

  defp large_yaml do
    yaml =
      Exporter.to_yaml(%{
        "format_version" => 1,
        "resource_type" => "test",
        "name" => "Large",
        "type" => "mock"
      })

    yaml <> "\n# " <> String.duplicate("x", 1_500_000)
  end
end
