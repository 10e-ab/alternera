defmodule AlterneraProxyWeb.Live.Shared.AdminReturnTest do
  @moduledoc """
  Unit tests for the admin "return to where I was" query params: stamping,
  mutual exclusion, the three clearing paths, and the UUID guard that keeps a
  hand-edited param from reshaping the navigation target.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.Live.Shared.AdminReturn

  @tenant "11111111-1111-4111-8111-111111111111"
  @user "22222222-2222-4222-8222-222222222222"

  describe "stamping" do
    test "records the id alongside the params already being carried" do
      params = AdminReturn.stamp_tenant(%{"tenants_tab" => "settings"}, @tenant)

      assert params == %{"tenants_tab" => "settings", "admin_tenant" => @tenant}
    end

    test "the two params are mutually exclusive, last page visited wins" do
      tenant_first = AdminReturn.stamp_tenant(%{}, @tenant)
      then_user = AdminReturn.stamp_user(tenant_first, @user)

      assert then_user == %{"admin_user" => @user}
      assert AdminReturn.stamp_tenant(then_user, @tenant) == %{"admin_tenant" => @tenant}
    end

    test "revisiting the same page overwrites rather than accumulates" do
      params =
        %{}
        |> AdminReturn.stamp_tenant(@tenant)
        |> AdminReturn.stamp_tenant(@user)

      assert params == %{"admin_tenant" => @user}
    end
  end

  describe "clearing" do
    test "clear/1 drops both params and keeps the rest" do
      params = %{"admin_tenant" => @tenant, "admin_user" => @user, "admin_tab" => "tenants"}

      assert AdminReturn.clear(params) == %{"admin_tab" => "tenants"}
    end

    test "list_path/2 drops the memory and keeps the rest" do
      query = "?admin_tenant=#{@tenant}&tenants_tab=settings"

      assert AdminReturn.list_path("tenants", query) ==
               "/admin?admin_tab=tenants&tenants_tab=settings"
    end

    test "list_path/2 pins the tab the link claims to go to" do
      # Arriving by deep link carries no admin_tab, and /admin defaults to users
      # — the link would otherwise land somewhere its label doesn't promise.
      assert AdminReturn.list_path("tenants", "") == "/admin?admin_tab=tenants"
      assert AdminReturn.list_path("users", "") == "/admin?admin_tab=users"
    end

    test "list_path/2 overrides a stale admin_tab rather than appending to it" do
      assert AdminReturn.list_path("users", "?admin_tab=tenants") == "/admin?admin_tab=users"
    end

    test "list_path/2 preserves repeated keys" do
      assert AdminReturn.list_path("users", "?methods[]=GET&admin_user=#{@user}&methods[]=POST") ==
               "/admin?admin_tab=users&methods%5B%5D=GET&methods%5B%5D=POST"
    end
  end

  describe "target/1" do
    test "returns the remembered tenant page, query intact" do
      assert AdminReturn.target("?admin_tenant=#{@tenant}&tenants_tab=settings") ==
               "/tenants/#{@tenant}?admin_tenant=#{@tenant}&tenants_tab=settings"
    end

    test "returns the remembered user page" do
      assert AdminReturn.target("?admin_user=#{@user}") == "/users/#{@user}?admin_user=#{@user}"
    end

    test "falls back to the admin list when nothing is remembered" do
      assert AdminReturn.target("?admin_tab=tenants") == "/admin?admin_tab=tenants"
      assert AdminReturn.target("") == "/admin"
    end

    test "ignores a param that is not a UUID, so the path can never be reshaped" do
      for bogus <- ["../../etc", "1", "", "admin", "#{@tenant}/extra"] do
        query = "?admin_tenant=" <> URI.encode_www_form(bogus)
        assert AdminReturn.target(query) == "/admin" <> query
      end
    end
  end
end
