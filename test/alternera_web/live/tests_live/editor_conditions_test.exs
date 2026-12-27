defmodule AlterneraWeb.TestsLive.EditorConditionsTest do
  @moduledoc """
  The tests editor's match conditions render through the shared
  `Components.ConditionEditor` (the picker, the rows with their enabled
  toggle and linked-exchange badge, header and query names under
  `"field"`), and the test's host is a field next to Priority
  (`Components.HostPatternField`).
  """

  use AlterneraWeb.ConnCase, async: true
  import AlterneraWeb.WorkbenchHelpers
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Testing.Test

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Conditions Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "admin_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp create_exchange(tenant, attrs \\ %{}) do
    Alternera.Proxy.HttpExchange
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          method: "GET",
          url: "https://api.example.com/api/test?page=1",
          status_code: 200,
          request_headers: %{"host" => "api.example.com", "x-trace" => "abc"},
          query_params: %{"page" => "1"},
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

  defp stored(tenant, test), do: Ash.get!(Test, test.id, authorize?: false, tenant: tenant.id)

  defp save(view), do: view |> form("#p0-test-editor-form", %{"test" => %{}}) |> render_submit()

  defp added_key(view, type) do
    before = row_keys(render(view))
    view |> element("#p0-add-condition-picker") |> render_change(%{"condition_type" => type})
    [key] = row_keys(render(view)) -- before
    key
  end

  defp row_keys(html) do
    ~r/id="p0-condition-([^"]+)"\s+data-condition-type=/
    |> Regex.scan(html, capture: :all_but_first)
    |> List.flatten()
  end

  describe "the picker" do
    test "is the shared picker, offering url but not host", %{conn: conn} do
      {:ok, view, _html} = live_test_editor(conn, "/tests/new?type=mock")

      assert has_element?(view, "select#p0-add-condition-picker[phx-hook='ResetSelect']")
      assert has_element?(view, "#p0-add-condition-picker option[value='url']", "URL Pattern")
      assert has_element?(view, "#p0-add-condition-picker option[value='header']", "Header")
      refute has_element?(view, "#p0-add-condition-picker option[value='host']")
      refute has_element?(view, "#p0-add-condition-picker option[value='headers']")
    end

    test "a type it does not offer adds nothing", %{conn: conn} do
      {:ok, view, _html} = live_test_editor(conn, "/tests/new?type=mock")
      before = row_keys(render(view))

      view |> element("#p0-add-condition-picker") |> render_change(%{"condition_type" => "host"})

      assert row_keys(render(view)) == before
    end
  end

  describe "the rows" do
    # The URL is taken from the test's name or description (a test created
    # from an exchange is named "<METHOD> <url>"), as the editor always did.
    test "a url condition starts as equals without query, prefilled from the test's name", ctx do
      exchange = create_exchange(ctx.tenant)

      mock =
        create_test(ctx.tenant, %{
          created_from_request_id: exchange.id,
          name: "GET https://api.example.com/api/test"
        })

      {:ok, view, _html} = live_test_editor(ctx.conn, "/tests/#{mock.id}/edit")

      key = added_key(view, "url")

      assert has_element?(view, "#p0-condition-#{key}[data-condition-type='url']")

      assert has_element?(
               view,
               "#p0-condition-#{key}-operator option[value='equals_without_query'][selected]"
             )

      for op <- ~w(equals starts_with contains wildcard regex) do
        assert has_element?(view, "#p0-condition-#{key}-operator option[value='#{op}']")
      end

      assert has_element?(view, "#p0-condition-#{key}-pattern[value^='https://api.example.com']")
    end

    test "a path condition offers both equals and reads the recorded query order", ctx do
      # The params map sorts as b, page; the request sent page, b.
      exchange =
        create_exchange(ctx.tenant, %{
          url: "https://api.example.com/api/test?page=1&b=2",
          query_params: %{"page" => "1", "b" => "2"}
        })

      mock =
        create_test(ctx.tenant, %{
          created_from_request_id: exchange.id,
          conditions: %{
            "0" => %{
              "type" => "path",
              "operator" => "equals_with_query",
              "pattern" => "/api/test?page=1&b=2"
            },
            "1" => %{
              "type" => "path",
              "operator" => "equals_with_query",
              "pattern" => "/api/test?page=2&b=2"
            }
          }
        })

      {:ok, view, _html} = live_test_editor(ctx.conn, "/tests/#{mock.id}/edit")

      refute has_element?(view, "#p0-condition-0-operator option[value='equals'][selected]")
      assert has_element?(view, "#p0-condition-0-operator option[value='equals']")

      assert has_element?(
               view,
               "#p0-condition-0-operator option[value='equals_with_query'][selected]"
             )

      assert has_element?(view, "#p0-condition-0 [title='Condition matches source request']")
      assert has_element?(view, "#p0-condition-1", "Mismatch")
    end

    test "carry the enabled toggle and the linked exchange's match badge", ctx do
      exchange = create_exchange(ctx.tenant)

      mock =
        create_test(ctx.tenant, %{
          created_from_request_id: exchange.id,
          conditions: %{
            "0" => %{"type" => "method", "value" => "GET"},
            "item_1" => %{"type" => "method", "value" => "POST"}
          }
        })

      {:ok, view, html} = live_test_editor(ctx.conn, "/tests/#{mock.id}/edit")

      assert has_element?(view, "#p0-condition-0-enabled[checked]")
      assert has_element?(view, "#p0-condition-0 [title='Condition matches source request']")
      assert has_element?(view, "#p0-condition-item_1", "Mismatch")
      assert html =~ "Linked exchange has:"

      assert has_element?(
               view,
               "#p0-condition-item_1-remove[aria-label='Remove condition 2: Method']"
             )

      view |> element("#p0-condition-item_1-enabled") |> render_click()
      refute has_element?(view, "#p0-condition-item_1-enabled[checked]")
    end

    test "a header the linked exchange lacks is named in the mismatch, not shown as nil", ctx do
      exchange = create_exchange(ctx.tenant)

      mock =
        create_test(ctx.tenant, %{
          created_from_request_id: exchange.id,
          conditions: %{
            "0" => %{"type" => "header", "field" => "ALTERNERA-TEST-ID", "value" => "abc"}
          }
        })

      {:ok, view, _html} = live_test_editor(ctx.conn, "/tests/#{mock.id}/edit")

      assert has_element?(view, "#p0-condition-0", "Mismatch")
      assert has_element?(view, "#p0-condition-0-mismatch", "Linked exchange has no")
      assert has_element?(view, "#p0-condition-0-mismatch .font-mono", "ALTERNERA-TEST-ID")

      assert has_element?(
               view,
               "#p0-condition-0 [title='Linked exchange has no ALTERNERA-TEST-ID header']"
             )

      refute view |> element("#p0-condition-0") |> render() =~ "nil"
    end

    test "a disabled condition shows no match badge", ctx do
      exchange = create_exchange(ctx.tenant)

      mock =
        create_test(ctx.tenant, %{
          created_from_request_id: exchange.id,
          conditions: %{
            "0" => %{
              "type" => "header",
              "field" => "ALTERNERA-TEST-ID",
              "value" => "abc",
              "enabled" => false
            }
          }
        })

      {:ok, view, _html} = live_test_editor(ctx.conn, "/tests/#{mock.id}/edit")

      refute has_element?(view, "#p0-condition-0-enabled[checked]")
      refute has_element?(view, "#p0-condition-0-mismatch")
      refute has_element?(view, "#p0-condition-0", "Mismatch")
      refute has_element?(view, "#p0-condition-0 [title='Condition matches source request']")
      refute has_element?(view, "#p0-condition-0 [title='Evaluating...']")
    end

    test "a header condition keeps its name under \"field\" and fills its value", ctx do
      exchange = create_exchange(ctx.tenant)
      mock = create_test(ctx.tenant, %{created_from_request_id: exchange.id})
      {:ok, view, _html} = live_test_editor(ctx.conn, "/tests/#{mock.id}/edit")

      key = added_key(view, "header")
      assert has_element?(view, ~s(#p0-condition-#{key}-field[data-suggestions*='"x-trace"']))

      view |> element("#p0-condition-#{key}-field") |> render_keyup(%{"value" => "x-trace"})
      assert has_element?(view, "#p0-condition-#{key}-value[value='abc']")

      view
      |> element("#p0-condition-#{key}-operator")
      |> render_change(%{"_target" => ["operator_#{key}"], "operator_#{key}" => "contains"})

      save(view)

      assert %{"type" => "header", "field" => "x-trace", "operator" => "contains"} =
               stored(ctx.tenant, mock).conditions[key]
    end

    test "an exists operator hides the value", ctx do
      mock =
        create_test(ctx.tenant, %{
          conditions: %{
            "0" => %{"type" => "query", "field" => "page", "operator" => "exists"}
          }
        })

      {:ok, view, _html} = live_test_editor(ctx.conn, "/tests/#{mock.id}/edit")

      assert has_element?(view, "#p0-condition-0-operator option[value='exists'][selected]")
      refute has_element?(view, "#p0-condition-0-value")
    end

    # Host conditions are refused on write; one the host-pattern migration
    # could not convert stays stored (on a disabled test), so it is written
    # past the resource here.
    test "a stored host condition still renders, and matches reads as wildcard", ctx do
      mock = create_test(ctx.tenant, %{})

      Alternera.Repo.query!("UPDATE tests SET conditions = $1 WHERE id = $2", [
        %{
          "0" => %{"type" => "host", "operator" => "matches", "pattern" => "*.example.com"},
          "1" => %{"type" => "method", "value" => "GET"}
        },
        Ecto.UUID.dump!(mock.id)
      ])

      {:ok, view, _html} = live_test_editor(ctx.conn, "/tests/#{mock.id}/edit")

      assert has_element?(view, "#p0-condition-0[data-condition-type='host']", "Host Pattern")
      assert has_element?(view, "#p0-condition-0-pattern[value='*.example.com']")
      assert has_element?(view, "#p0-condition-0-operator option[value='wildcard'][selected]")
    end

    test "keys sort by their number, whatever their prefix", ctx do
      mock =
        create_test(ctx.tenant, %{
          conditions: %{
            "item_10" => %{"type" => "method", "value" => "PUT"},
            "cond_3" => %{"type" => "method", "value" => "POST"},
            "item_2" => %{"type" => "method", "value" => "GET"},
            "0" => %{"type" => "method", "value" => "DELETE"}
          }
        })

      {:ok, view, html} = live_test_editor(ctx.conn, "/tests/#{mock.id}/edit")

      assert row_keys(html) == ["0", "item_2", "cond_3", "item_10"]

      # A key the editor did not write does not stop it numbering the next.
      assert added_key(view, "path") == "item_11"
    end
  end

  describe "the host field" do
    test "a new test opens on Specific hosts; Any host is a choice", %{conn: conn} do
      {:ok, view, _html} = live_test_editor(conn, "/tests/new?type=mock")

      assert has_element?(view, "#p0-test-host-specific[aria-checked='true']")
      assert has_element?(view, "#p0-test_host_pattern")

      view |> element("#p0-test-host-any") |> render_click()

      assert has_element?(view, "#p0-test-host-any[aria-checked='true']")
      assert has_element?(view, "#p0-test-host-any-note", "Checked on every request")
      refute has_element?(view, "#p0-test_host_pattern")
    end

    test "a saved test without a host opens on Any host", ctx do
      mock = create_test(ctx.tenant, %{})
      {:ok, view, _html} = live_test_editor(ctx.conn, "/tests/#{mock.id}/edit")

      assert has_element?(view, "#p0-test-host-any[aria-checked='true']")
    end

    test "a specific host is saved, and Any host saves nil", ctx do
      mock = create_test(ctx.tenant, %{})
      {:ok, view, _html} = live_test_editor(ctx.conn, "/tests/#{mock.id}/edit")

      view |> element("#p0-test-host-specific") |> render_click()
      assert has_element?(view, "#p0-test_host_pattern")

      view
      |> form("#p0-test-editor-form", %{"test" => %{"host_pattern" => "*.example.com"}})
      |> render_change()

      assert has_element?(
               view,
               "#p0-test-host-suffix-note",
               "Matches every host below example.com"
             )

      view
      |> form("#p0-test-editor-form", %{"test" => %{"host_pattern" => "api.example.com"}})
      |> render_submit()

      assert stored(ctx.tenant, mock).host_pattern == "api.example.com"

      {:ok, view, _html} = live_test_editor(ctx.conn, "/tests/#{mock.id}/edit")
      assert has_element?(view, "#p0-test-host-specific[aria-checked='true']")
      assert has_element?(view, "#p0-test_host_pattern[value='api.example.com']")

      view |> element("#p0-test-host-any") |> render_click()
      save(view)

      assert stored(ctx.tenant, mock).host_pattern == nil
    end

    # The field explains its own refusal; the session's check of the same
    # value is not listed a second time under it.
    test "a refused host is explained once, under the field", ctx do
      mock = create_test(ctx.tenant, %{})
      {:ok, view, _html} = live_test_editor(ctx.conn, "/tests/#{mock.id}/edit")

      view |> element("#p0-test-host-specific") |> render_click()

      view
      |> form("#p0-test-editor-form", %{"test" => %{"host_pattern" => "localhost:8082"}})
      |> render_change()

      assert has_element?(view, "#p0-test-host-invalid", "names a port")
      refute has_element?(view, "#p0-test-host-session-errors", "names a port")
    end

    test "body-only conditions save when the host is exact", ctx do
      mock = create_test(ctx.tenant, %{})
      {:ok, view, _html} = live_test_editor(ctx.conn, "/tests/#{mock.id}/edit")

      key = added_key(view, "request_body")
      view |> element("#p0-condition-#{key}-value") |> render_keyup(%{"value" => "needle"})
      view |> element("#p0-condition-0-enabled") |> render_click()
      view |> element("#p0-test-host-specific") |> render_click()

      view
      |> form("#p0-test-editor-form", %{"test" => %{"host_pattern" => "api.example.com"}})
      |> render_submit()

      saved = stored(ctx.tenant, mock)
      assert saved.host_pattern == "api.example.com"
      assert saved.conditions[key]["value"] == "needle"
      assert saved.conditions["0"]["enabled"] == false
    end
  end
end
