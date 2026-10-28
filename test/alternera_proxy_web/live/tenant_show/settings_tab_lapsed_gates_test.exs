defmodule AlterneraProxyWeb.TenantShow.SettingsTabLapsedGatesTest do
  @moduledoc """
  A write that moves a gated field back to its free-tier default is never
  gated, so a tenant whose licence lapsed is not locked in. The Ash policies
  honoured that; the settings page did not — it hid the Rate Limiting card and
  the bridging policy, while the stored values kept applying on the data plane.

  Unlicensed + a stored non-default value now renders the values read-only
  with a reset; unlicensed + defaults stays hidden; editing stays refused.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Licensing

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp put_features(features), do: Licensing.put_test_override(:features, features)

  # Stored while licensed: the write bypasses the policies the way a tenant
  # that WAS licensed would have passed them.
  defp store!(tenant, attrs), do: Tenant.update!(tenant, attrs, authorize?: false)

  defp reload(tenant), do: Ash.get!(Tenant, tenant.id, authorize?: false)

  defp gated_fields(feature) do
    {^feature, fields} = List.keyfind(Tenant.licensed_settings_gates(), feature, 0)
    fields
  end

  defp assert_all_default(tenant, feature) do
    for field <- gated_fields(feature) do
      refute Licensing.sets_non_default?(Tenant, field, Map.get(tenant, field)),
             "#{field} is still #{inspect(Map.get(tenant, field))}"
    end
  end

  describe "rate limiting, unlicensed" do
    test "stored limits render read-only and reset to the defaults", %{conn: conn, tenant: tenant} do
      store!(tenant, %{
        rate_limit_enabled: true,
        rate_limit_http_per_minute: 120,
        rate_limit_persist_hour: true
      })

      put_features(%{rate_limiting: false})

      {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")

      assert has_element?(view, "#rate-limits-card")
      assert has_element?(view, "#rate-limits-lapsed-notice")
      assert has_element?(view, "#rate-limits-card", "Per Minute: 120")
      assert has_element?(view, "#rate-limits-lapsed-persisted", "Per hour")
      refute has_element?(view, "#edit-rate-limits")
      refute has_element?(view, "#edit-rate-limits-form")

      view |> element("#reset-rate-limits") |> render_click()

      assert_all_default(reload(tenant), :rate_limiting)
      refute has_element?(view, "#rate-limits-card")
    end

    test "the card stays hidden when every field is at its default", %{conn: conn, tenant: tenant} do
      put_features(%{rate_limiting: false})

      {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")

      refute has_element?(view, "#rate-limits-card")
      refute has_element?(view, "#reset-rate-limits")
    end

    test "editing stays refused, also as a direct event", %{conn: conn, tenant: tenant} do
      store!(tenant, %{rate_limit_enabled: true, rate_limit_http_per_minute: 120})
      put_features(%{rate_limiting: false})

      {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")

      view
      |> with_target("#settings-tab")
      |> render_click("edit_section", %{"section" => "rate_limits"})

      refute has_element?(view, "#edit-rate-limits-form")
    end

    test "a save is refused when licensing lapses while the form is open", %{
      conn: conn,
      tenant: tenant
    } do
      store!(tenant, %{rate_limit_enabled: true, rate_limit_http_per_minute: 120})
      put_features(%{rate_limiting: true})

      {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")
      view |> element("#edit-rate-limits") |> render_click()

      put_features(%{rate_limiting: false})

      view
      |> form("#edit-rate-limits-form", %{"form" => %{"rate_limit_http_per_minute" => "999"}})
      |> render_submit()

      assert reload(tenant).rate_limit_http_per_minute == 120
    end
  end

  describe "rate limiting, licensed" do
    test "the card is editable and offers no reset", %{conn: conn, tenant: tenant} do
      store!(tenant, %{rate_limit_enabled: true, rate_limit_http_per_minute: 120})
      put_features(%{rate_limiting: true})

      {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")

      assert has_element?(view, "#rate-limits-card")
      assert has_element?(view, "#edit-rate-limits")
      refute has_element?(view, "#rate-limits-lapsed-notice")
      refute has_element?(view, "#reset-rate-limits")

      view |> element("#edit-rate-limits") |> render_click()
      assert has_element?(view, "#edit-rate-limits-form")
    end

    test "a direct reset event is refused and leaves the limits alone", %{
      conn: conn,
      tenant: tenant
    } do
      store!(tenant, %{rate_limit_enabled: true, rate_limit_http_per_minute: 120})
      put_features(%{rate_limiting: true})

      {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")

      view
      |> with_target("#settings-tab")
      |> render_click("reset_gated_fields", %{"feature" => "rate_limiting"})

      assert reload(tenant).rate_limit_http_per_minute == 120
    end
  end

  describe "protocol bridging, unlicensed" do
    test "a stored policy renders read-only and resets to the default", %{
      conn: conn,
      tenant: tenant
    } do
      store!(tenant, %{protocol_bridging: :explicit, allowed_protocol_bridges: [:h2_h2]})
      put_features(%{protocol_bridging: false})

      {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")

      assert has_element?(view, "#protocol-bridging-lapsed-notice")
      assert has_element?(view, "#settings-tab", "Explicit list")
      assert has_element?(view, "#settings-tab", "h2_h2")

      view |> element("#reset-protocol-bridging") |> render_click()

      reloaded = reload(tenant)
      assert reloaded.protocol_bridging == :any
      assert reloaded.allowed_protocol_bridges == []
      assert_all_default(reloaded, :protocol_bridging)

      refute has_element?(view, "#protocol-bridging-lapsed-notice")
      refute has_element?(view, "#reset-protocol-bridging")
    end

    test "nothing is shown when the policy is at its default", %{conn: conn, tenant: tenant} do
      put_features(%{protocol_bridging: false})

      {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")

      refute has_element?(view, "#protocol-bridging-lapsed-notice")
      refute has_element?(view, "#reset-protocol-bridging")
    end

    test "a proxy-section save still cannot change the policy", %{conn: conn, tenant: tenant} do
      store!(tenant, %{protocol_bridging: :same_only})
      put_features(%{protocol_bridging: false})

      {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")

      view
      |> element("button[phx-click='edit_section'][phx-value-section='proxy']")
      |> render_click()

      refute has_element?(view, "select[name='form[protocol_bridging]']")

      # The real form with the DOM's own values, a changed free-tier field, and
      # the bridging policy smuggled in as an extra (unrendered) param: the
      # save lands, the policy does not move.
      view
      |> form("#edit-proxy-form", %{"form" => %{"retry_policy" => "disabled"}})
      |> render_submit(%{"form" => %{"protocol_bridging" => "upgrade_only"}})

      assert reload(tenant).retry_policy == :disabled
      assert reload(tenant).protocol_bridging == :same_only
    end
  end

  describe "protocol bridging, licensed" do
    test "the policy shows without the notice", %{conn: conn, tenant: tenant} do
      store!(tenant, %{protocol_bridging: :same_only})
      put_features(%{protocol_bridging: true})

      {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")

      assert has_element?(view, "#settings-tab", "Same version only")
      refute has_element?(view, "#protocol-bridging-lapsed-notice")
      refute has_element?(view, "#reset-protocol-bridging")
    end
  end

  test "an unknown feature name is ignored", %{conn: conn, tenant: tenant} do
    store!(tenant, %{rate_limit_enabled: true, rate_limit_http_per_minute: 120})
    put_features(%{rate_limiting: false})

    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")

    view
    |> with_target("#settings-tab")
    |> render_click("reset_gated_fields", %{"feature" => "advanced_retention"})

    assert reload(tenant).rate_limit_enabled == true
    assert has_element?(view, "#rate-limits-card")
  end
end
