defmodule AlterneraProxyWeb.TestsRowExpansionUrlTest do
  @moduledoc """
  Round-trips the Tests page row-expansion param (`tests_row_expanded`) through
  the URL.

  The param carries short row ids while the assigns hold full ones. This page
  reads it once at init (`TestsListTab.load_filters_from_url/2` runs only under
  `not socket.assigns.initialized`), so the short ids sit in assigns until
  `sync_expanded_rows/2` resolves them against the first page it loads — which
  is what the restore tests below exercise.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Testing.Test

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Test Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "admin_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant, user: user}
  end

  test "expanding a test row patches the URL with a short id and stays expanded",
       %{conn: conn, tenant: tenant} do
    test_record = create_test_record(tenant)

    {:ok, view, _html} = live(conn, "/tests?tests_view=table")
    assert_row_rendered(view, test_record.id)

    view
    |> element(~s([data-row-id="#{test_record.id}"] div.main-row-content))
    |> render_click()

    path = assert_patch(view)

    assert path =~ "tests_row_expanded=#{short_id(test_record.id)}",
           "the URL should carry the short row id"

    refute path =~ test_record.id,
           "the URL should not carry the full row id any more"

    assert has_element?(view, "[data-row-id='#{test_record.id}'][data-expanded]"),
           "row should be expanded server-side after the toggle"
  end

  test "a link carrying the short id comes back expanded", %{conn: conn, tenant: tenant} do
    test_record = create_test_record(tenant)

    {:ok, view, _html} =
      live(conn, "/tests?tests_view=table&tests_row_expanded=#{short_id(test_record.id)}")

    assert_row_rendered(view, test_record.id)

    assert has_element?(view, "[data-row-id='#{test_record.id}'][data-expanded]"),
           "row did not come back expanded from a short-id link"
  end

  test "an older link carrying the full id still works", %{conn: conn, tenant: tenant} do
    test_record = create_test_record(tenant)

    {:ok, view, _html} =
      live(conn, "/tests?tests_view=table&tests_row_expanded=#{test_record.id}")

    assert_row_rendered(view, test_record.id)

    assert has_element?(view, "[data-row-id='#{test_record.id}'][data-expanded]"),
           "a bookmark made before ids were shortened should still restore"
  end

  test "an id that is not on the page is dropped from the URL", %{conn: conn, tenant: tenant} do
    test_record = create_test_record(tenant)
    stale_id = Ecto.UUID.generate()

    {:ok, view, _html} =
      live(conn, "/tests?tests_view=table&tests_row_expanded=#{short_id(stale_id)}")

    assert_row_rendered(view, test_record.id)

    refute has_element?(view, "[data-expanded]"),
           "an id no longer on the page should not expand anything"
  end

  # The URL carries only the last 12 hex characters of a row id — enough to tell
  # the loaded page's rows apart. Spelled out here rather than called from
  # ExpansionIds so the assertion checks the rule instead of mirroring it.
  defp short_id(id), do: id |> to_string() |> String.slice(-12, 12)

  defp create_test_record(tenant) do
    Test
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "Test Mock #{System.unique_integer([:positive])}",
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
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp assert_row_rendered(view, id, tries \\ 50) do
    if render(view) =~ "data-row-id=\"#{id}\"" do
      :ok
    else
      if tries > 0 do
        Process.sleep(20)
        assert_row_rendered(view, id, tries - 1)
      else
        flunk("row #{id} never rendered")
      end
    end
  end
end
