defmodule AlterneraProxyWeb.TenantSettingsAssertionIgnoreVisibilityTest do
  @moduledoc """
  The tenant's global assertion ignore paths change what every test in the
  tenant compares, so they must be readable without entering edit mode — every
  other ignore list in Testing Settings already is. Without a view-mode row the
  only way to see them was to click Edit, which is exactly the state where a
  stray Save can rewrite them.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  setup %{conn: conn} do
    unique = System.unique_integer([:positive])
    tenant = create_tenant(%{})

    user =
      create_user(%{
        email: "assertion-ignore-#{unique}@test.com",
        current_tenant_id: tenant.id
      })

    %{tenant: tenant, conn: log_in_user(conn, user)}
  end

  defp set_paths(tenant, paths) do
    {:ok, updated} =
      tenant
      |> Ash.Changeset.for_update(
        :update_testing,
        %{
          assertion_ignored_field_patterns:
            Enum.map(paths, &%{"path" => &1, "reason" => "volatile"})
        },
        authorize?: false
      )
      |> Ash.update(authorize?: false)

    updated
  end

  defp settings_html(ctx) do
    {:ok, _view, html} = live(ctx.conn, "/tenants/#{ctx.tenant.id}?tenants_tab=settings")
    html
  end

  test "configured paths are listed in view mode", ctx do
    set_paths(ctx.tenant, ["$.created_date", "$.items[*].id"])

    html = settings_html(ctx)

    assert html =~ "Ignored Assertion Body Fields"
    assert html =~ "$.created_date"
    assert html =~ "$.items[*].id"
  end

  test "the row is shown even with nothing configured", ctx do
    html = settings_html(ctx)

    assert html =~ "Ignored Assertion Body Fields"
  end

  test "the row sits in the Testing & Auto-Mock section, next to the other ignore lists", ctx do
    # Asserting only that the label appears SOMEWHERE let a first draft of this
    # row land in the Basic Information section at the top of the page, where nobody
    # looking for an assertion setting would ever find it.
    html = settings_html(ctx)

    testing_heading = index_of(html, "Testing &amp; Auto-Mock")
    text_lines_row = index_of(html, "Ignored Text Lines")
    assertion_row = index_of(html, "Ignored Assertion Body Fields")
    headers_reference = index_of(html, "Supported Proxy Headers")

    assert testing_heading < assertion_row
    assert text_lines_row < assertion_row
    assert assertion_row < headers_reference
  end

  defp index_of(html, needle) do
    case :binary.match(html, needle) do
      {at, _} -> at
      :nomatch -> flunk("#{needle} is not on the settings page")
    end
  end
end
