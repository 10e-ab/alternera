defmodule AlterneraWeb.TestsEditorSpyStatusTest do
  @moduledoc """
  Status code and delay are only in the form for a mock. The editor used to
  insert 200 and 0 for the missing keys, so a spy created from an exchange
  lost the recorded status the staleness differ compares against, and an
  update of a spy reset it.
  """

  use AlterneraWeb.ConnCase, async: true
  import AlterneraWeb.WorkbenchHelpers
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  require Ash.Query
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

  defp create_exchange(tenant, attrs) do
    Alternera.Proxy.HttpExchange
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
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
        },
        attrs
      )
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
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

  defp find_by_name(tenant, name) do
    Test
    |> Ash.Query.filter(name == ^name)
    |> Ash.read_one!(actor: Alternera.SystemActor.new(), tenant: tenant.id)
  end

  test "a spy created from an exchange keeps the recorded status code", %{
    conn: conn,
    tenant: tenant
  } do
    exchange = create_exchange(tenant, %{status_code: 201})
    name = "spy from 201 #{System.unique_integer([:positive])}"

    {:ok, view, _html} =
      live_test_editor(conn, "/tests/new?type=spy&from_exchange=#{exchange.id}")

    view
    |> form("#p0-test-editor-form", test: %{"name" => name, "type" => "spy", "enabled" => "true"})
    |> render_submit()

    assert %Test{status_code: 201, response_delay_ms: 0} = find_by_name(tenant, name)
  end

  test "updating a spy does not reset its status code", %{conn: conn, tenant: tenant} do
    spy = create_test(tenant, %{type: :spy, status_code: 404})

    {:ok, view, _html} = live_test_editor(conn, "/tests/#{spy.id}/edit")

    view
    |> form("#p0-test-editor-form",
      test: %{"name" => spy.name, "type" => "spy", "enabled" => "true"}
    )
    |> render_submit()

    assert Ash.get!(Test, spy.id, actor: Alternera.SystemActor.new(), tenant: tenant.id).status_code ==
             404
  end
end
