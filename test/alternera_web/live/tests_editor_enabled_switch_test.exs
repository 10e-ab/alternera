defmodule AlterneraWeb.TestsEditorEnabledSwitchTest do
  @moduledoc """
  A test's Enabled field is a switch in the editor's heading
  (`Components.EnabledSwitch`), outside the fieldset that disables the
  fields for a reader, so it disables itself. Off, it still posts
  `"false"`: a missing "enabled" saves as true.
  """

  use AlterneraWeb.ConnCase, async: true
  import AlterneraWeb.WorkbenchHelpers
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Testing.Test

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Editor Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "admin_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp create_test(tenant, attrs) do
    Test
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "Test #{System.unique_integer([:positive])}",
          type: :mock,
          enabled: true,
          priority: 50,
          status_code: 200,
          response_text_body: ~s({"ok": true}),
          conditions: %{"0" => %{"type" => "method", "value" => "GET"}}
        },
        attrs
      ),
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp stored(tenant, test),
    do: Ash.get!(Test, test.id, actor: Alternera.SystemActor.new(), tenant: tenant.id)

  for type <- [:mock, :spy] do
    test "a #{type}'s switch sits in the heading and saves off and on", %{
      conn: conn,
      tenant: tenant
    } do
      test = create_test(tenant, %{type: unquote(type)})
      {:ok, view, _html} = live_test_editor(conn, "/tests/#{test.id}/edit")

      assert has_element?(view, "#p0-test_enabled[role='switch'][checked]")
      refute has_element?(view, "#p0-test-editor-fields #p0-test_enabled")

      submit = fn enabled ->
        view
        |> form("#p0-test-editor-form",
          test: %{"name" => test.name, "type" => to_string(unquote(type)), "enabled" => enabled}
        )
        |> render_submit()
      end

      submit.("false")
      refute stored(tenant, test).enabled

      {:ok, view, _html} = live_test_editor(conn, "/tests/#{test.id}/edit")
      refute has_element?(view, "#p0-test_enabled[checked]")
      assert has_element?(view, "#p0-test_enabled-off", "Disabled")

      view
      |> form("#p0-test-editor-form",
        test: %{"name" => test.name, "type" => to_string(unquote(type)), "enabled" => "true"}
      )
      |> render_submit()

      assert stored(tenant, test).enabled
    end
  end
end
