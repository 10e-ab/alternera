defmodule AlterneraProxyWeb.TenantShow.SettingsTabBodyTransformationsTest do
  @moduledoc """
  The body transformations switch and its cost box on the Settings page.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Settings
  alias AlterneraProxy.SettingsCache

  setup %{conn: conn} do
    tenant = create_tenant(%{body_transformations_enabled: false})
    user = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, user), user: user, tenant: tenant}
  end

  @body_step %{
    "id" => "append",
    "plugin" => "transform",
    "settings" => %{"actions" => [%{"action" => "append", "value" => "!"}]}
  }
  @head_step %{
    "id" => "tag",
    "plugin" => "rewrite",
    "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"x-tag" => "1"}}]}
  }

  @params %{
    "allowed_inbound_protocols" => ["http1", "https1"],
    "allowed_outbound_protocols" => ["http1", "https1"],
    "recording_mode" => "record_all",
    "retry_policy" => "safe",
    "enable_response_decompression" => "true",
    "body_inspect_max_bytes" => "1048576",
    # What an unticked box posts: the hidden "false" before it.
    "body_transformations_enabled" => "false"
  }

  defp open_proxy_form(conn, tenant) do
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}?tenants_tab=settings")
    view
  end

  defp stored(tenant), do: Ash.get!(Tenant, tenant.id, authorize?: false)

  test "the form has the switch unticked and the cost box", %{conn: conn, tenant: tenant} do
    view = open_proxy_form(conn, tenant)

    assert has_element?(view, "#tenant-settings-body-transformations-enabled")

    refute has_element?(
             view,
             "#tenant-settings-form input[name='form[body_transformations_enabled]'][checked]"
           )

    assert has_element?(view, "#tenant-settings-body-transformations-cost")
    assert render(view) =~ "no streaming, added latency and memory"
  end

  test "saving turns it on, and an unticked box turns it off", %{conn: conn, tenant: tenant} do
    view = open_proxy_form(conn, tenant)
    component = with_target(view, "#settings-tab")

    render_submit(component, "save", %{
      "form" => Map.put(@params, "body_transformations_enabled", "true")
    })

    assert stored(tenant).body_transformations_enabled == true

    view = open_proxy_form(conn, tenant)

    assert has_element?(
             view,
             "#tenant-settings-form input[name='form[body_transformations_enabled]'][checked]"
           )

    render_submit(with_target(view, "#settings-tab"), "save", %{"form" => @params})
    assert stored(tenant).body_transformations_enabled == false
  end

  test "the page names the switch", %{conn: conn, tenant: tenant} do
    {:ok, _view, html} = live(conn, ~p"/tenants/#{tenant.id}?tenants_tab=settings")
    assert html =~ "Allow body transformations"
  end

  describe "turning body transformations off" do
    setup %{tenant: tenant} do
      {:ok, tenant: update_tenant_and_sync(tenant, %{body_transformations_enabled: true})}
    end

    defp create_pipeline(user, tenant, attrs) do
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(
          %{
            tenant_id: tenant.id,
            name: "Body Off #{System.unique_integer([:positive])}",
            host_pattern: "body-off.example.com"
          },
          attrs
        )
      )
      |> Ash.create!(actor: user)
    end

    defp submit_off(view) do
      render_submit(with_target(view, "#settings-tab"), "save", %{"form" => @params})
    end

    test "asks first, listing Refuse and Bypass pipelines apart", ctx do
      %{conn: conn, user: user, tenant: tenant} = ctx
      refuse = create_pipeline(user, tenant, %{before: [@body_step]})
      bypass = create_pipeline(user, tenant, %{after: [@body_step], over_limit: "bypass"})
      head = create_pipeline(user, tenant, %{before: [@head_step]})

      view = open_proxy_form(conn, tenant)
      submit_off(view)

      assert has_element?(view, "#body-transformations-off-confirm")

      assert has_element?(
               view,
               "#body-transformations-off-refuse #body-transformations-off-refuse-#{refuse.id} a[href='/pipelines/#{refuse.id}/flow']",
               refuse.name
             )

      assert has_element?(
               view,
               "#body-transformations-off-bypass #body-transformations-off-bypass-#{bypass.id} a[href='/pipelines/#{bypass.id}/flow']",
               bypass.name
             )

      refute has_element?(view, "#body-transformations-off-refuse-#{bypass.id}")
      refute has_element?(view, "#body-transformations-off-bypass-#{refuse.id}")
      refute has_element?(view, "#body-transformations-off-refuse-#{head.id}")
      refute has_element?(view, "#body-transformations-off-bypass-#{head.id}")

      assert stored(tenant).body_transformations_enabled == true
      assert has_element?(view, "#tenant-settings-unsaved", "unsaved change")
    end

    test "a list with Refuse pipelines only leaves the Bypass heading out", ctx do
      create_pipeline(ctx.user, ctx.tenant, %{before: [@body_step]})

      view = open_proxy_form(ctx.conn, ctx.tenant)
      submit_off(view)

      assert has_element?(view, "#body-transformations-off-refuse")
      refute has_element?(view, "#body-transformations-off-bypass")
    end

    test "Turn off saves", %{conn: conn, user: user, tenant: tenant} do
      create_pipeline(user, tenant, %{before: [@body_step]})

      view = open_proxy_form(conn, tenant)
      submit_off(view)

      view |> element("#body-transformations-off-confirm-button") |> render_click()

      assert stored(tenant).body_transformations_enabled == false
      # The view writes the application-wide settings cache (this test
      # process reads its own instance): a Task, which has none, reads that
      # one, after a call that waits for the save's cast to land.
      cached =
        Task.async(fn ->
          _ = :sys.get_state(SettingsCache.server_name())
          Settings.body_transformations_enabled?(tenant.id)
        end)
        |> Task.await()

      assert cached == false
      refute has_element?(view, "#body-transformations-off-confirm")
      assert has_element?(view, "#tenant-settings-unsaved", "No unsaved changes")
    end

    test "Cancel saves nothing and keeps the form", %{conn: conn, user: user, tenant: tenant} do
      create_pipeline(user, tenant, %{before: [@body_step]})

      view = open_proxy_form(conn, tenant)
      submit_off(view)

      view |> element("#body-transformations-off-cancel-button") |> render_click()

      refute has_element?(view, "#body-transformations-off-confirm")
      assert has_element?(view, "#tenant-settings-unsaved", "unsaved change")

      refute has_element?(
               view,
               "#tenant-settings-form input[name='form[body_transformations_enabled]'][checked]"
             )

      assert stored(tenant).body_transformations_enabled == true
    end

    test "with no affected pipeline it saves at once", %{conn: conn, user: user, tenant: tenant} do
      create_pipeline(user, tenant, %{before: [@head_step]})
      # A disabled pipeline does not run, so it is not asked about.
      create_pipeline(user, tenant, %{before: [@body_step], enabled: false})

      view = open_proxy_form(conn, tenant)
      submit_off(view)

      refute has_element?(view, "#body-transformations-off-confirm")
      assert stored(tenant).body_transformations_enabled == false
    end
  end

  test "turning it on saves at once, whatever the pipelines", ctx do
    %{conn: conn, user: user, tenant: tenant} = ctx

    Pipeline
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      name: "Body On",
      host_pattern: "body-on.example.com",
      before: [@body_step]
    })
    |> Ash.create!(actor: user)

    view = open_proxy_form(conn, tenant)

    render_submit(with_target(view, "#settings-tab"), "save", %{
      "form" => Map.put(@params, "body_transformations_enabled", "true")
    })

    refute has_element?(view, "#body-transformations-off-confirm")
    assert stored(tenant).body_transformations_enabled == true
  end
end
