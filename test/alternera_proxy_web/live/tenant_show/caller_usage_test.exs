defmodule AlterneraProxyWeb.TenantShow.CallerUsageTest do
  @moduledoc """
  Usage on screen (spec 068 S6, `TenantShow.CallerUsage`): a proxy user's
  Plan usage modal on the Proxy Users tab and the Usage section of its
  Workbench editor (plan, used and left per site, refusals today, Reset),
  a trusted issuer's Unmapped callers modal (most active subjects, Reset per
  subject) and a reverse site's Refused callers modal (most refused in the
  last hour).

  Counts are seeded as the proxy would leave them: `caller_quota_usage` rows
  as the flusher writes them, and refusals through `Refusals.record/2`.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.LogLevelHelpers, only: [raise_module_level: 2]

  alias AlterneraProxy.Accounts.{TrustedIssuer, UsagePlan}
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Proxy.CallerLimits.{Quota, Refusals}
  alias AlterneraProxy.Proxy.ReverseSite
  alias AlterneraProxy.Repo
  alias AlterneraProxyWeb.Workbench.ProxyUserItem
  alias AlterneraProxyWeb.WorkbenchLive

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})

    features = Map.new(Licensing.configured_features())

    Licensing.put_test_override(
      :features,
      features |> Map.put(:client_auth, true) |> Map.put(:reverse_proxy, true)
    )

    plan =
      UsagePlan
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Partner",
          rate_requests: 10,
          rate_per_seconds: 1,
          quota_requests: 1000,
          quota_period: :day
        },
        tenant: tenant.id
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    site = create_site(tenant, "Orders API")

    {:ok, conn: log_in_user(conn, admin), tenant: tenant, plan: plan, site: site}
  end

  defp create_site(tenant, name) do
    tag = System.unique_integer([:positive])

    ReverseSite
    |> Ash.Changeset.for_create(
      :create,
      %{
        name: name,
        hostnames: ["usage-#{tag}.alternera-test.example"],
        upstream_scheme: :http,
        upstream_host: "origin.example",
        upstream_port: 8080
      },
      tenant: tenant.id
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp create_issuer(tenant, plan) do
    tag = System.unique_integer([:positive])

    TrustedIssuer
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "Login #{tag}",
        issuer: "https://login-#{tag}.example.com/",
        jwks_url: "https://login-#{tag}.example.com/jwks.json",
        audiences: ["orders-api"],
        accept_unmapped_subjects: true,
        unmapped_usage_plan_id: plan && plan.id
      },
      tenant: tenant.id
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  # A row of today's window, as the flusher writes it.
  defp seed_used(tenant, caller_key, bucket, used) do
    {start, _end} = Quota.window(:day, DateTime.utc_now())

    Repo.query!(
      """
      INSERT INTO caller_quota_usage
        (tenant_id, caller_key, bucket, period, window_start, used, updated_at)
      VALUES ($1, $2, $3, 'day', $4, $5, now())
      ON CONFLICT (tenant_id, caller_key, bucket, period, window_start)
      DO UPDATE SET used = EXCLUDED.used
      """,
      [Ecto.UUID.dump!(tenant.id), caller_key, bucket, start, used]
    )
  end

  defp refuse(tenant, bucket, caller_key, times) do
    for _ <- 1..times,
        do: Refusals.record({:refuse, :rate_limited, 1000, []}, {tenant.id, bucket, caller_key})
  end

  defp open_tab(conn, tenant, tab) do
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=#{tab}")
    view
  end

  describe "Proxy Users tab" do
    test "a user with a plan shows plan, used and left per site, refusals, and resets", %{
      conn: conn,
      tenant: tenant,
      plan: plan,
      site: site
    } do
      user = create_proxy_user(tenant, %{display_name: "Partner app", usage_plan_id: plan.id})
      other = create_proxy_user(tenant, %{display_name: "No plan"})
      key = "user:" <> user.id

      seed_used(tenant, key, "site:" <> site.id, 250)
      seed_used(tenant, key, "forward", 10)
      refuse(tenant, "forward", key, 2)

      view = open_tab(conn, tenant, "proxy")

      assert_eventually(fn ->
        assert has_element?(view, "#show-proxy-user-usage-#{user.id}")
      end)

      refute has_element?(view, "#show-proxy-user-usage-#{other.id}")

      view |> element("#show-proxy-user-usage-#{user.id}") |> render_click()

      assert has_element?(view, "#proxy-user-usage-plan", "Partner")
      assert has_element?(view, "#proxy-user-usage-refusals", "2")

      site_row = "#proxy-user-usage-bucket-site-#{site.id}"
      assert has_element?(view, site_row, "Orders API")
      assert has_element?(view, "#{site_row} [data-role=used]", "250")
      assert has_element?(view, "#{site_row} [data-role=left]", "750")
      assert has_element?(view, "#proxy-user-usage-bucket-forward", "Forward proxy port")
      assert has_element?(view, "#proxy-user-usage-bucket-forward [data-role=left]", "990")

      # Traffic goes on while the panel is open: Refresh reads it again.
      seed_used(tenant, key, "site:" <> site.id, 300)
      assert has_element?(view, "#{site_row} [data-role=used]", "250")
      view |> element("#proxy-user-usage-refresh") |> render_click()
      assert has_element?(view, "#{site_row} [data-role=used]", "300")

      assert has_element?(view, "#proxy-user-usage-reset[data-confirm]")
      view |> element("#proxy-user-usage-reset") |> render_click()

      refute has_element?(view, "#proxy-user-usage-buckets")
      assert has_element?(view, "#proxy-user-usage-unused")
      assert has_element?(view, "#proxy-user-usage-refusals", "0")

      assert %{rows: [[0]]} =
               Repo.query!(
                 "SELECT COUNT(*) FROM caller_quota_usage WHERE tenant_id = $1 AND caller_key = $2",
                 [Ecto.UUID.dump!(tenant.id), key]
               )
    end

    test "the Workbench editor's Usage section shows the plan's usage and resets it", %{
      conn: conn,
      tenant: tenant,
      plan: plan,
      site: site
    } do
      set_feature_flag(:workbench_enabled, true)
      raise_module_level(WorkbenchLive, :info)

      user = create_proxy_user(tenant, %{display_name: "Partner app", usage_plan_id: plan.id})
      key = "user:" <> user.id
      seed_used(tenant, key, "site:" <> site.id, 400)

      {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
      render_hook(view, "init", %{"url" => "http://localhost/monitor", "stored" => nil})
      render_hook(view, "open", %{"item" => ProxyUserItem.key(tenant.id, user.id)})

      row = "#p0-proxy-user-plan-usage-bucket-site-#{site.id}"
      assert has_element?(view, "#p0-proxy-user-plan-usage-plan", "Partner")
      assert has_element?(view, "#{row} [data-role=left]", "600")

      # The tab stays open while traffic goes on: Refresh reads it again.
      seed_used(tenant, key, "site:" <> site.id, 500)
      assert has_element?(view, "#{row} [data-role=left]", "600")
      refute has_element?(view, "#p0-proxy-user-plan-usage-refresh")
      view |> element("#p0-proxy-user-refresh-usage") |> render_click()
      assert has_element?(view, "#{row} [data-role=left]", "500")
      assert has_element?(view, "#p0-proxy-user-last-request")

      view |> element("#p0-proxy-user-plan-usage-reset") |> render_click()

      refute has_element?(view, row)
      assert has_element?(view, "#p0-proxy-user-plan-usage-unused")
    end
  end

  describe "Trusted issuers" do
    test "lists the most active unmapped subjects and resets one", %{
      conn: conn,
      tenant: tenant,
      plan: plan,
      site: site
    } do
      issuer = create_issuer(tenant, plan)
      no_plan = create_issuer(tenant, nil)
      prefix = "subject:#{issuer.id}:"

      seed_used(tenant, prefix <> "alice", "site:" <> site.id, 40)
      seed_used(tenant, prefix <> "bob", "site:" <> site.id, 5)
      refuse(tenant, "site:" <> site.id, prefix <> "bob", 3)

      view = open_tab(conn, tenant, "caller_sign_in")

      refute has_element?(view, "#show-trusted-issuer-subjects-#{no_plan.id}")
      view |> element("#show-trusted-issuer-subjects-#{issuer.id}") |> render_click()

      assert has_element?(view, "#trusted-issuer-subjects-plan", "Partner")
      assert has_element?(view, "#trusted-issuer-subject-0", "alice")
      assert has_element?(view, "#trusted-issuer-subject-0 [data-role=used]", "40")
      assert has_element?(view, "#trusted-issuer-subject-1", "bob")
      assert has_element?(view, "#trusted-issuer-subject-1 [data-role=used]", "5")
      assert has_element?(view, "#trusted-issuer-subject-1 [data-role=refusals]", "3")

      assert has_element?(view, "#reset-trusted-issuer-subject-0[data-confirm]")
      view |> element("#reset-trusted-issuer-subject-0") |> render_click()

      # alice used nothing and was never refused now, so only bob is listed.
      assert has_element?(view, "#trusted-issuer-subject-0", "bob")
      refute has_element?(view, "#trusted-issuer-subject-1")
    end

    test "an issuer with no active subjects says so", %{conn: conn, tenant: tenant, plan: plan} do
      issuer = create_issuer(tenant, plan)
      view = open_tab(conn, tenant, "caller_sign_in")

      view |> element("#show-trusted-issuer-subjects-#{issuer.id}") |> render_click()

      assert has_element?(view, "#trusted-issuer-subjects-empty")
    end
  end

  describe "Reverse sites" do
    test "lists the callers refused most in the last hour, by readable name", %{
      conn: conn,
      tenant: tenant,
      plan: plan,
      site: site
    } do
      user = create_proxy_user(tenant, %{display_name: "Partner app", usage_plan_id: plan.id})
      issuer = create_issuer(tenant, plan)
      bucket = "site:" <> site.id

      refuse(tenant, bucket, "user:" <> user.id, 3)
      refuse(tenant, bucket, "subject:#{issuer.id}:carol", 2)
      refuse(tenant, bucket, "address:203.0.113.7", 1)

      view = open_tab(conn, tenant, "reverse_sites")
      view |> element("#show-site-refused-#{site.id}") |> render_click()

      assert has_element?(view, "#site-refused-0 [data-role=caller]", "Partner app")
      assert has_element?(view, "#site-refused-0 [data-role=count]", "3")
      assert has_element?(view, "#site-refused-1 [data-role=caller]", "#{issuer.name}: carol")
      assert has_element?(view, "#site-refused-2 [data-role=caller]", "Address 203.0.113.7")
    end

    test "a site without refusals says so", %{conn: conn, tenant: tenant} do
      quiet = create_site(tenant, "Quiet")
      view = open_tab(conn, tenant, "reverse_sites")

      view |> element("#show-site-refused-#{quiet.id}") |> render_click()

      assert has_element?(view, "#site-refused-empty")
      refute has_element?(view, "#site-refused-table")
    end
  end
end
