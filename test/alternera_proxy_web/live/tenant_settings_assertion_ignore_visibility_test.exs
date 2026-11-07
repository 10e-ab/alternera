defmodule AlterneraProxyWeb.TenantSettingsAssertionIgnoreVisibilityTest do
  @moduledoc """
  The tenant's global assertion ignore paths change what every test in the
  tenant compares, so they must be readable where the other ignore lists
  are: on the Auto-mock and staleness page, in their own section after the
  staleness ignore lists, showing what is stored.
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

  defp automock_page(ctx) do
    {:ok, view, html} = live(ctx.conn, "/tenants/#{ctx.tenant.id}?tenants_tab=automock")
    {view, html}
  end

  test "configured paths are shown in their box", ctx do
    set_paths(ctx.tenant, ["$.created_date", "$.items[*].id"])

    {view, _html} = automock_page(ctx)

    box = "#settings-card-assertion-ignore textarea#tenant-assertion-ignored-fields"
    assert has_element?(view, box, "$.created_date")
    assert has_element?(view, box, "$.items[*].id")
  end

  test "the row is shown even with nothing configured", ctx do
    {view, _html} = automock_page(ctx)

    assert has_element?(view, "#settings-card-assertion-ignore", "Ignored assertion body fields")
    assert has_element?(view, "textarea#tenant-assertion-ignored-fields")
  end

  test "the row sits after the staleness ignore lists, before the test headers", ctx do
    # Asserting only that the label appears SOMEWHERE let a first draft of this
    # row land in the Basic Information section at the top of the page, where
    # nobody looking for an assertion setting would ever find it.
    {_view, html} = automock_page(ctx)

    text_lines_row = index_of(html, ~s(id="tenant-settings-ignored-diff-text-lines"))
    assertion_row = index_of(html, ~s(id="settings-card-assertion-ignore"))
    headers_reference = index_of(html, ~s(id="settings-card-test-headers"))

    assert text_lines_row < assertion_row
    assert assertion_row < headers_reference
  end

  defp index_of(html, needle) do
    case :binary.match(html, needle) do
      {at, _} -> at
      :nomatch -> flunk("#{needle} is not on the Auto-mock and staleness page")
    end
  end
end
