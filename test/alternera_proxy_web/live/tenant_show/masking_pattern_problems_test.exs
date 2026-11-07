defmodule AlterneraProxyWeb.TenantShow.MaskingPatternProblemsTest do
  @moduledoc """
  A body pattern saved before `MaskedSearch.check_pattern_syntax/1` existed
  is still applied on screen but may not keep what it masks out of search.
  Nothing forced such a list to be re-saved; the Data masking section of the Privacy page now names
  the patterns until it is.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import Ecto.Query

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  # The validation refuses the pattern, so a legacy list is written directly.
  defp save_legacy_patterns!(tenant, patterns) do
    {1, _} =
      from(t in "tenants", where: t.id == type(^tenant.id, Ecto.UUID))
      |> AlterneraProxy.Repo.update_all(set: [mask_body_patterns: patterns])

    :ok
  end

  test "the section names a pattern the validation would refuse", %{conn: conn, tenant: tenant} do
    save_legacy_patterns!(tenant, ["\\bsecret\\d*", ~s("password":\\s*"[^"]*")])

    {:ok, _view, html} = live(conn, ~p"/tenants/#{tenant.id}?tenants_tab=privacy")

    assert html =~ ~s(id="mask-pattern-problems")
    assert html =~ "\\bsecret\\d*"
    assert html =~ "Change them and save."
  end

  test "and says nothing for a list the validation accepts", %{conn: conn, tenant: tenant} do
    save_legacy_patterns!(tenant, [~s("password":\\s*"[^"]*")])

    {:ok, _view, html} = live(conn, ~p"/tenants/#{tenant.id}?tenants_tab=privacy")

    refute html =~ ~s(id="mask-pattern-problems")
  end
end
