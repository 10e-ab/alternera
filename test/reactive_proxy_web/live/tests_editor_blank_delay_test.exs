defmodule ReactiveProxyWeb.TestsEditorBlankDelayTest do
  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Testing.Test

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

  defp create_mock(tenant, attrs) do
    Test
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "Mock #{System.unique_integer([:positive])}",
          type: :mock,
          enabled: true,
          priority: 50,
          status_code: 200,
          response_text_body: ~s({"ok": true}),
          conditions: %{
            "0" => %{"type" => "method", "value" => "GET"},
            "1" => %{"type" => "path", "pattern" => "/api/test", "operator" => "matches"}
          }
        },
        attrs
      ),
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  describe "saving with a cleared delay field" do
    test "keeps the editor alive and stores 0", %{conn: conn, tenant: tenant} do
      mock = create_mock(tenant, %{response_delay_ms: 500})

      {:ok, view, _html} = live(conn, "/tests/#{mock.id}/edit")

      form =
        form(view, "#test-editor-form",
          test: %{
            "name" => mock.name,
            "type" => "mock",
            "enabled" => "true",
            "priority" => "50",
            "status_code" => "200",
            "response_delay_ms" => "",
            "response_text_body" => ~s({"ok": true})
          }
        )

      # Before the fix the blank field raised in prepare_test_params and took
      # the LiveView down; the save now goes through and stores no delay.
      render_submit(form)
      assert Process.alive?(view.pid)

      reloaded =
        Ash.get!(Test, mock.id, actor: ReactiveProxy.SystemActor.new(), tenant: tenant.id)

      assert reloaded.response_delay_ms == 0
    end
  end
end
