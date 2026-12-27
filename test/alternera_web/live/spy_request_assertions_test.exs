defmodule AlterneraWeb.SpyRequestAssertionsTest do
  # A spy evaluates one flat assertion structure against the request AND the
  # response, so its editor has to offer the request-side types too.
  use AlterneraWeb.ConnCase, async: true
  import AlterneraWeb.WorkbenchHelpers
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Testing.Test

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Test Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "admin_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp create_test_record(tenant, type, assertions) do
    Test
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "#{type} #{System.unique_integer([:positive])}",
        type: type,
        enabled: true,
        priority: 50,
        status_code: 200,
        conditions: %{
          "0" => %{"type" => "method", "value" => "GET"},
          "1" => %{"type" => "path", "pattern" => "/api/x", "operator" => "matches"}
        },
        assertions: assertions
      },
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp spy_assertions(type, operator) do
    %{
      "combinator" => "and",
      "groups" => [],
      "assertions" => [
        %{"id" => "a1", "type" => type, "operator" => operator, "enabled" => true}
      ]
    }
  end

  defp with_request_assertion(operator) do
    %{
      "combinator" => "and",
      "groups" => [],
      "assertions" => [],
      "request" => %{
        "combinator" => "and",
        "groups" => [],
        "assertions" => [
          %{"id" => "r1", "type" => "request_body", "operator" => operator, "enabled" => true}
        ]
      }
    }
  end

  describe "spy editor" do
    test "renders its own Request Assertions panel", %{conn: conn, tenant: tenant} do
      spy = create_test_record(tenant, :spy, spy_assertions("status_code", "equals"))

      {:ok, _view, html} = live_test_editor(conn, "/tests/#{spy.id}/edit")

      assert html =~ "Request Assertions"
      # Request types belong to that panel, not to the response builder.
      assert html =~ ~s(value="request_body")
      assert html =~ "Response Assertions"
    end

    test "a request_body assertion offers the emptiness operators", %{
      conn: conn,
      tenant: tenant
    } do
      spy = create_test_record(tenant, :spy, with_request_assertion("is_empty"))

      {:ok, _view, html} = live_test_editor(conn, "/tests/#{spy.id}/edit")

      assert html =~ ~s(value="is_empty")
      assert html =~ ~s(value="not_empty")
      assert html =~ "Passes when the request carries no payload."
    end

    test "editing the request panel persists under \"request\"", %{conn: conn, tenant: tenant} do
      spy = create_test_record(tenant, :spy, with_request_assertion("is_empty"))

      {:ok, view, _html} = live_test_editor(conn, "/tests/#{spy.id}/edit")

      # "probe" is the request panel's path (see request_assertion_path?/1).
      view
      |> element("#p0-assertion-operator-probe-0")
      |> render_change(%{"assertion_operator_probe_0" => "not_empty"})

      form =
        form(view, "#p0-test-editor-form",
          test: %{
            "name" => spy.name,
            "type" => "spy",
            "enabled" => "true",
            "priority" => "50"
          }
        )

      render_submit(form)

      reloaded =
        Ash.get!(Test, spy.id, actor: Alternera.SystemActor.new(), tenant: tenant.id)

      assert [%{"type" => "request_body", "operator" => "not_empty"}] =
               get_in(reloaded.assertions, ["request", "assertions"])
    end

    test "a mock keeps its own request panel", %{conn: conn, tenant: tenant} do
      mock = create_test_record(tenant, :mock, %{})

      {:ok, _view, html} = live_test_editor(conn, "/tests/#{mock.id}/edit")

      assert html =~ "Request Assertions"
      # The mock's middle column is the canned response, not an assertion builder.
      refute html =~ "Response Assertions"
    end
  end
end
