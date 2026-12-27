defmodule AlterneraWeb.TestsEditorBlankDelayTest do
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

      {:ok, view, _html} = live_test_editor(conn, "/tests/#{mock.id}/edit")

      form =
        form(view, "#p0-test-editor-form",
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
        Ash.get!(Test, mock.id, actor: Alternera.SystemActor.new(), tenant: tenant.id)

      assert reloaded.response_delay_ms == 0
    end
  end

  describe "the Serve compressed as picker" do
    defp submit_encoding(view, mock, encoding) do
      form =
        form(view, "#p0-test-editor-form",
          test: %{
            "name" => mock.name,
            "type" => "mock",
            "enabled" => "true",
            "priority" => "50",
            "status_code" => "200",
            "response_delay_ms" => "0",
            "response_content_encoding" => encoding,
            "response_text_body" => ~s({"ok": true})
          }
        )

      render_submit(form)
      assert Process.alive?(view.pid)
    end

    defp reload(mock, tenant) do
      Ash.get!(Test, mock.id, actor: Alternera.SystemActor.new(), tenant: tenant.id)
    end

    test "renders in the mock response section with the stored coding selected",
         %{conn: conn, tenant: tenant} do
      mock = create_mock(tenant, %{response_content_encoding: "br"})

      {:ok, view, _html} = live_test_editor(conn, "/tests/#{mock.id}/edit")

      assert has_element?(view, "select#p0-test_response_content_encoding")
      assert has_element?(view, "#p0-test_response_content_encoding option[value=br][selected]")
      refute has_element?(view, "#p0-test_response_content_encoding option[value=''][selected]")
    end

    test "stores the chosen coding", %{conn: conn, tenant: tenant} do
      mock = create_mock(tenant, %{})

      {:ok, view, _html} = live_test_editor(conn, "/tests/#{mock.id}/edit")
      submit_encoding(view, mock, "gzip")

      assert reload(mock, tenant).response_content_encoding == "gzip"
    end

    test "stores 'negotiate' so the executor follows the client's Accept-Encoding",
         %{conn: conn, tenant: tenant} do
      mock = create_mock(tenant, %{})

      {:ok, view, _html} = live_test_editor(conn, "/tests/#{mock.id}/edit")
      submit_encoding(view, mock, "negotiate")

      assert reload(mock, tenant).response_content_encoding == "negotiate"
    end

    test "'Not compressed' clears the coding", %{conn: conn, tenant: tenant} do
      mock = create_mock(tenant, %{response_content_encoding: "gzip"})

      {:ok, view, _html} = live_test_editor(conn, "/tests/#{mock.id}/edit")
      submit_encoding(view, mock, "")

      assert reload(mock, tenant).response_content_encoding == nil
    end
  end

  describe "repopulating a mock from its linked exchange" do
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

    defp repopulate(conn, mock) do
      {:ok, view, _html} = live_test_editor(conn, "/tests/#{mock.id}/edit")

      html =
        view
        |> element("button[phx-click='repopulate_response']")
        |> render_click()

      {view, html}
    end

    test "drops the same headers creation drops — redacted values and the strip list",
         %{conn: conn, tenant: tenant} do
      # `set-cookie` is on the strip list every tenant starts with, and the
      # editor used to reimplement only the `content-encoding` rule — so this
      # header, and the redacted one, survived a repopulate that creation would
      # have dropped. The tenant's own list cannot be exercised from here: the
      # settings cache is per-test-process and the LiveView runs in another one,
      # so it reads the installation default (`TestFromExchangeTest` covers a
      # configured list).
      exchange =
        create_exchange(tenant, %{
          response_headers: %{
            "Content-Type" => "application/json",
            "X-Trace-Id" => "keep-me",
            "X-Session-Token" => "[REDACTED]",
            "Set-Cookie" => "session=abc123",
            "Content-Length" => "13"
          }
        })

      mock = create_mock(tenant, %{created_from_request_id: exchange.id, response_headers: %{}})

      {_view, html} = repopulate(conn, mock)

      assert html =~ ~s(value="Content-Type")
      assert html =~ ~s(value="X-Trace-Id")

      # Redacted value: `[REDACTED]` is a placeholder, not a cookie.
      refute html =~ "[REDACTED]"
      refute html =~ ~s(value="X-Session-Token")
      # Strip list: a recorded session identifier a mock must never serve.
      refute html =~ ~s(value="Set-Cookie")
      refute html =~ "session=abc123"
      # Reserved: the proxy owns this one on the wire.
      refute html =~ ~s(value="Content-Length")
    end

    test "still drops a content-encoding that would mislabel a decompressed body",
         %{conn: conn, tenant: tenant} do
      exchange =
        create_exchange(tenant, %{
          response_headers: %{
            "Content-Type" => "application/json",
            "Content-Encoding" => "gzip"
          },
          response_body_decompressed: true
        })

      mock = create_mock(tenant, %{created_from_request_id: exchange.id, response_headers: %{}})

      {view, html} = repopulate(conn, mock)

      # The stored body is plaintext; the coding moves to the picker instead.
      assert html =~ ~s(value="Content-Type")
      refute html =~ ~s(value="Content-Encoding")
      assert has_element?(view, "#p0-test_response_content_encoding option[value=gzip][selected]")
    end

    test "says so when the linked exchange is no longer recorded", %{conn: conn, tenant: tenant} do
      # Retention removes exchanges; the button stays because the link is a
      # bare id on the mock. The click used to log and change nothing.
      mock =
        create_mock(tenant, %{
          created_from_request_id: Ecto.UUID.generate(),
          response_headers: %{"X-Keep" => "me"}
        })

      {view, html} = repopulate(conn, mock)

      assert_push_event(view, "notification", %{type: "error", message: message})
      assert message =~ "no longer recorded"
      assert html =~ ~s(value="X-Keep")
    end
  end
end
