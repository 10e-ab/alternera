defmodule AlterneraProxyWeb.ProxyMonitor.TestExecutionAssertionGroupsTest do
  @moduledoc """
  The expanded exchange's Test Execution section lists a spy's request and
  response assertion results. They are one list in the stored execution;
  each result's `assertion_type` says which side it checked, and the section
  draws them as a "Request assertions" and a "Response assertions" group,
  each with its own passed and failed count. It said "Request Assertions:"
  over both before, with the response checks among them.

  The diff of a failed result follows the theme: a light panel with dark
  text in light mode, the dark one under `dark:`.
  """

  # async: false — the LiveView process reads the application-wide settings
  # cache, not the per-test instance an async test gets.
  use AlterneraProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.ListFixtures
  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.SettingsCache

  setup %{conn: conn} do
    tenant = create_tenant()
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    admin = MaskingFixtures.member(tenant, "tenant_admin")

    spy =
      AlterneraProxy.Testing.Test
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "Grouped spy #{System.unique_integer([:positive])}",
        type: :spy,
        enabled: true,
        priority: 50,
        status_code: 200,
        conditions: %{"0" => %{"type" => "method", "value" => "GET"}},
        assertions: %{
          "assertions" => [
            %{
              "id" => "b1b2c3d4-0000-4000-8000-000000000002",
              "type" => "response_body",
              "operator" => "json_equals",
              "value" => ~s({"a": 1}),
              "enabled" => true
            }
          ],
          "request" => %{
            "assertions" => [
              %{
                "id" => "b1b2c3d4-0000-4000-8000-000000000001",
                "type" => "request_method",
                "operator" => "equals",
                "value" => "GET",
                "enabled" => true
              }
            ]
          }
        }
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    ex =
      ListFixtures.create_http_exchange(tenant, %{
        url: "https://groups.example.test/forecast",
        executed_test_id: spy.id
      })

    AlterneraProxy.Testing.TestExecution
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        test_id: spy.id,
        http_exchange_id: ex.id,
        execution_type: :spy,
        execution_result: :failure,
        match_type: :conditions,
        assertion_results: %{
          "passed_count" => 1,
          "failed_count" => 1,
          "assertions" => [
            %{
              "assertion_id" => "b1b2c3d4-0000-4000-8000-000000000002",
              "assertion_type" => "response_body",
              "operator" => "json_equals",
              "passed" => false,
              "expected" => ~s({"a": 1}),
              "actual" => ~s({"a": 2}),
              "reason" => "Response body JSON does not match expected JSON"
            }
          ],
          "groups" => [
            %{
              "assertions" => [
                %{
                  "assertion_id" => "b1b2c3d4-0000-4000-8000-000000000001",
                  "assertion_type" => "request_method",
                  "operator" => "equals",
                  "passed" => true,
                  "expected" => "GET",
                  "actual" => "GET"
                }
              ]
            }
          ]
        }
      },
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)

    {:ok, conn: log_in_user(conn, admin), ex: ex}
  end

  defp expand(conn, ex) do
    {:ok, view, _html} = live(conn, "/monitor")
    render_async(view, 5_000)
    view |> element("[data-row-id='#{ex.id}'] .main-row-content") |> render_click()
    view
  end

  test "request and response results are drawn as two groups with their own counts", ctx do
    view = expand(ctx.conn, ctx.ex)
    request = "#exchange-test-request-assertions-#{ctx.ex.id}"
    response = "#exchange-test-response-assertions-#{ctx.ex.id}"

    assert has_element?(view, request, "Request assertions:")
    assert has_element?(view, "#{request}-counts", "1 passed, 0 failed")
    assert has_element?(view, request, "request_method")
    refute has_element?(view, request, "response_body")

    assert has_element?(view, response, "Response assertions:")
    assert has_element?(view, "#{response}-counts", "0 passed, 1 failed")
    assert has_element?(view, response, "Response body JSON does not match expected JSON")
    refute has_element?(view, response, "request_method")

    refute render(view) =~ "Request Assertions:"
  end

  test "the assertion diff is light in light mode and dark under dark:", ctx do
    view = expand(ctx.conn, ctx.ex)
    response = "#exchange-test-response-assertions-#{ctx.ex.id}"

    assert has_element?(view, "#{response} div.bg-gray-50.dark\\:bg-gray-900 pre")
    assert has_element?(view, "#{response} span.text-red-800.dark\\:text-red-300")
    assert has_element?(view, "#{response} span.text-blue-800.dark\\:text-blue-300")
  end
end
