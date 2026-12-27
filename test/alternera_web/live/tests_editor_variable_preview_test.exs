defmodule AlterneraWeb.TestsEditorVariablePreviewTest do
  @moduledoc """
  The editor's condition preview evaluated conditions without substituting
  `{{VARIABLES}}`, so a condition holding a reference always read as a
  mismatch while matching at run time. The response-body hints also promised
  a substitution mock responses never get.
  """

  use AlterneraWeb.ConnCase, async: true
  import AlterneraWeb.WorkbenchHelpers
  import Alternera.TestHelpers

  alias Alternera.Testing.{Environment, Test, Variable}

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Preview Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "preview_#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id
      })

    env =
      Environment
      |> Ash.Changeset.for_create(:create, %{name: "Preview"}, tenant: tenant.id)
      |> Ash.create!(tenant: tenant.id, authorize?: false)

    Variable
    |> Ash.Changeset.for_create(
      :create,
      %{key: "API_HOST", value: "api.example.com", is_global: false, environment_id: env.id},
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id, authorize?: false)

    exchange =
      Alternera.Proxy.HttpExchange
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          method: "GET",
          url: "https://api.example.com/api/test",
          status_code: 200,
          request_headers: %{"host" => "api.example.com"},
          response_text_body: ~s({"ok": true}),
          response_content_type: "application/json",
          response_time_us: 1000,
          client_ip: "127.0.0.1",
          requested_at: DateTime.utc_now()
        }
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    mock =
      Test
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Preview mock #{System.unique_integer([:positive])}",
          type: :mock,
          enabled: true,
          priority: 50,
          status_code: 200,
          response_text_body: ~s({"ok": true}),
          environment_id: env.id,
          created_from_request_id: exchange.id,
          # Host conditions are retired; the Host header carries the same value.
          conditions: %{
            "0" => %{
              "type" => "header",
              "field" => "host",
              "operator" => "equals",
              "value" => "{{API_HOST}}"
            }
          }
        },
        authorize?: false
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    {:ok, conn: log_in_user(conn, user), mock: mock}
  end

  test "a condition holding a variable previews against its resolved value", %{
    conn: conn,
    mock: mock
  } do
    {:ok, _view, html} = live_test_editor(conn, "/tests/#{mock.id}/edit")

    refute html =~ "Mismatch"
    assert html =~ "Condition matches source request"
  end

  test "the response body no longer promises substitution", %{conn: conn, mock: mock} do
    {:ok, _view, html} = live_test_editor(conn, "/tests/#{mock.id}/edit")

    assert html =~ "served exactly as stored"
    refute html =~ "syntax for dynamic values from your environment"
  end
end
