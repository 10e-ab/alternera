defmodule AlterneraProxyWeb.TestsEditorConditionsTest do
  @moduledoc """
  Editor behaviours around conditions and the linked exchange: a fresh
  condition's checkbox ignored its first click, a Query Parameter condition
  always previewed as a mismatch, and a bad exchange id on Update gave no
  feedback.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Testing.Test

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
    AlterneraProxy.Proxy.HttpExchange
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

  test "the first click on a fresh condition's checkbox disables it", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/tests/new?type=mock")

    selector = "input[phx-click='toggle_condition'][phx-value-key='item_0']"
    assert has_element?(view, selector <> "[checked]")

    view |> element(selector) |> render_click()

    refute has_element?(view, selector <> "[checked]")
  end

  test "a Query Parameter condition that matches the linked exchange shows no mismatch", %{
    conn: conn,
    tenant: tenant
  } do
    exchange =
      create_exchange(tenant, %{
        url: "https://api.example.com/api/test?page=1",
        query_params: %{"page" => "1"}
      })

    mock =
      create_test(tenant, %{
        created_from_request_id: exchange.id,
        conditions: %{
          "0" => %{"type" => "query", "field" => "page", "operator" => "equals", "value" => "1"}
        }
      })

    {:ok, _view, html} = live(conn, "/tests/#{mock.id}/edit")

    refute html =~ "Mismatch"
    assert html =~ "Condition matches source request"
  end

  test "linking a missing or malformed exchange id says so", %{conn: conn, tenant: tenant} do
    mock = create_test(tenant, %{})
    {:ok, view, _html} = live(conn, "/tests/#{mock.id}/edit")

    view |> element("#test-exchange-id-input") |> render_change(%{"exchange_id" => "not-an-id"})
    view |> element("button[phx-click='update_exchange_link']") |> render_click()
    assert_push_event(view, "notification", %{type: "error", message: message})
    assert message =~ "not an exchange id"

    missing = Ecto.UUID.generate()
    view |> element("#test-exchange-id-input") |> render_change(%{"exchange_id" => missing})
    view |> element("button[phx-click='update_exchange_link']") |> render_click()
    assert_push_event(view, "notification", %{type: "error", message: message})
    assert message =~ "No exchange with id #{missing}"
  end

  test "Enter in the box links the id instead of saving the test", %{conn: conn, tenant: tenant} do
    exchange = create_exchange(tenant, %{})
    mock = create_test(tenant, %{})
    {:ok, view, _html} = live(conn, "/tests/#{mock.id}/edit")

    # The input belongs to the box's own form, which is not inside the test
    # form, so the browser's implicit submit on Enter submits that.
    assert has_element?(view, "#test-exchange-id-input[form='test-linked-exchange-form']")
    assert has_element?(view, "form#test-linked-exchange-form")
    refute has_element?(view, "#test-editor-form #test-linked-exchange-form")

    view
    |> element("#test-linked-exchange-form")
    |> render_submit(%{"exchange_id" => " #{exchange.id} "})

    assert has_element?(view, "#copy-exchange-id-#{exchange.id}")
    # Linked in the editor only: nothing was saved.
    assert Ash.get!(Test, mock.id, tenant: tenant.id, authorize?: false).created_from_request_id ==
             nil
  end

  describe "a Proxy User condition" do
    setup %{tenant: tenant} do
      alice = create_proxy_user(tenant, %{display_name: "Alice client"})
      bob = create_proxy_user(tenant, %{display_name: "Bob client"})
      exchange = create_exchange(tenant, %{proxy_user_id: alice.id})
      mock = create_test(tenant, %{created_from_request_id: exchange.id})

      {:ok, alice: alice, bob: bob, mock: mock}
    end

    defp proxy_user_select_key(html) do
      [key] =
        Regex.run(~r/name="proxy_user_condition\[([^\]]+)\]"/, html, capture: :all_but_first)

      key
    end

    test "is prefilled with the linked exchange's proxy user and previews as a match", ctx do
      {:ok, view, _html} = live(ctx.conn, "/tests/#{ctx.mock.id}/edit")

      html =
        view
        |> element("#add-condition-picker")
        |> render_change(%{"condition_type" => "proxy_user"})

      key = proxy_user_select_key(html)
      select = "#condition-#{key}-proxy-user"

      assert has_element?(view, "#{select} option[selected][value='#{ctx.alice.id}']")
      assert has_element?(view, "#{select} option[value='#{ctx.bob.id}']", "Bob client")
      refute render(view) =~ "Mismatch"
    end

    test "saves the picked proxy user's id and previews another user as a mismatch", ctx do
      {:ok, view, _html} = live(ctx.conn, "/tests/#{ctx.mock.id}/edit")

      key =
        view
        |> element("#add-condition-picker")
        |> render_change(%{"condition_type" => "proxy_user"})
        |> proxy_user_select_key()

      html =
        view
        |> element("#condition-#{key}-proxy-user")
        |> render_change(%{"proxy_user_condition" => %{key => ctx.bob.id}})

      assert html =~ "Mismatch"

      view |> form("#test-editor-form", %{"test" => %{}}) |> render_submit()

      stored = Ash.get!(Test, ctx.mock.id, authorize?: false, tenant: ctx.tenant.id)

      assert Enum.any?(
               Map.values(stored.conditions),
               &(&1["type"] == "proxy_user" and &1["value"] == ctx.bob.id)
             )
    end
  end
end
