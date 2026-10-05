defmodule ReactiveProxyWeb.PipelinesLive.EditorTest do
  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Licensing
  alias ReactiveProxy.Pipelines.Pipeline

  describe "pipeline editor conditions" do
    setup %{conn: conn} do
      # Create test tenant and user
      tenant = create_tenant()

      user =
        create_user(%{
          email: "test_#{System.unique_integer([:positive])}@example.com",
          password: "Password123!",
          password_confirmation: "Password123!",
          current_tenant_id: tenant.id
        })

      # Create a test pipeline
      rule =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            name: "Test Rule",
            host_pattern: "*.test.com",
            priority: 50,
            conditions: [
              %{"type" => "path", "pattern" => "/api/*", "operator" => "matches"},
              %{"type" => "method", "value" => "GET"}
            ]
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.create!(tenant: tenant.id)

      conn = log_in_user(conn, user)

      {:ok, conn: conn, tenant: tenant, user: user, rule: rule}
    end

    test "displays existing conditions correctly", %{conn: conn, rule: rule} do
      {:ok, view, _html} = live(conn, "/pipelines/#{rule.id}/edit")

      html = render(view)

      # Check that conditions are displayed
      assert html =~ "Conditions"
      assert html =~ "/api/*"
      assert html =~ "GET"
    end

    test "conditions persist after save and reload", %{conn: conn, rule: rule, tenant: tenant} do
      # First update the rule with new conditions
      rule =
        rule
        |> Ash.Changeset.for_update(
          :update,
          %{
            conditions: [
              %{"type" => "scheme", "value" => "https"},
              %{"type" => "port", "value" => "443"},
              %{"type" => "headers", "name" => "X-API-Key", "pattern" => "*"}
            ]
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.update!(tenant: tenant.id)

      # Load the editor
      {:ok, view, html} = live(conn, "/pipelines/#{rule.id}/edit")

      # Verify all conditions are displayed (port 443 is shown in input value)
      assert html =~ "443"
      # Check that conditions are being rendered
      assert html =~ "Conditions"

      # Save without changes - use form selector with phx-submit="save"
      view
      |> form("form[phx-submit='save']", %{
        "pipeline" => %{
          "name" => rule.name,
          "host_pattern" => rule.host_pattern,
          "priority" => "50"
        }
      })
      |> render_submit()

      # Verify in database that conditions persisted
      saved_rule = Pipeline |> Ash.get!(rule.id, authorize?: false, tenant: tenant.id)
      assert length(saved_rule.conditions) == 3

      # Check specific conditions were saved
      scheme_condition = Enum.find(saved_rule.conditions, fn c -> c["type"] == "scheme" end)
      assert scheme_condition["value"] == "https"

      port_condition = Enum.find(saved_rule.conditions, fn c -> c["type"] == "port" end)
      assert port_condition["value"] == "443"

      headers_condition = Enum.find(saved_rule.conditions, fn c -> c["type"] == "headers" end)
      assert headers_condition["name"] == "X-API-Key"
    end
  end

  describe "proxy user condition" do
    setup %{conn: conn} do
      tenant = create_tenant()
      user = create_user(%{current_tenant_id: tenant.id})
      alice = create_proxy_user(tenant, %{display_name: "Alice client"})
      bob = create_proxy_user(tenant, %{display_name: "Bob client", active: false})

      rule =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{tenant_id: tenant.id, name: "User Rule", host_pattern: "*.test.com", priority: 50},
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.create!(tenant: tenant.id)

      {:ok, conn: log_in_user(conn, user), tenant: tenant, rule: rule, alice: alice, bob: bob}
    end

    test "is picked from the tenant's proxy users and saved as the user's id", ctx do
      {:ok, view, _html} = live(ctx.conn, "/pipelines/#{ctx.rule.id}/edit")

      view
      |> element("select[name='condition_type']")
      |> render_change(%{"condition_type" => "proxy_user"})

      html = render(view)
      assert html =~ "Alice client"
      assert html =~ "Bob client (inactive)"

      [key] =
        Regex.run(~r/name="proxy_user_condition\[([^\]]+)\]"/, html, capture: :all_but_first)

      view
      |> element("select[name='proxy_user_condition[#{key}]']")
      |> render_change(%{"proxy_user_condition" => %{key => ctx.alice.id}})

      view
      |> form("form[phx-submit='save']", %{
        "pipeline" => %{"name" => "User Rule", "host_pattern" => "*.test.com"}
      })
      |> render_submit()

      saved = Ash.get!(Pipeline, ctx.rule.id, authorize?: false, tenant: ctx.tenant.id)
      assert [%{"type" => "proxy_user", "value" => value}] = saved.conditions
      assert value == ctx.alice.id
    end

    test "cannot be saved without a proxy user", ctx do
      {:ok, view, _html} = live(ctx.conn, "/pipelines/#{ctx.rule.id}/edit")

      view
      |> element("select[name='condition_type']")
      |> render_change(%{"condition_type" => "proxy_user"})

      html =
        view
        |> form("form[phx-submit='save']", %{
          "pipeline" => %{"name" => "User Rule", "host_pattern" => "*.test.com"}
        })
        |> render_submit()

      assert html =~ "id of a proxy user"
      saved = Ash.get!(Pipeline, ctx.rule.id, authorize?: false, tenant: ctx.tenant.id)
      assert saved.conditions == []
    end

    test "a stored id no visible proxy user has is shown as unknown", ctx do
      gone = Ecto.UUID.generate()

      ctx.rule
      |> Ash.Changeset.for_update(
        :update,
        %{conditions: [%{"type" => "proxy_user", "value" => gone}]},
        authorize?: false,
        tenant: ctx.tenant.id
      )
      |> Ash.update!(tenant: ctx.tenant.id)

      {:ok, _view, html} = live(ctx.conn, "/pipelines/#{ctx.rule.id}/edit")
      assert html =~ "Unknown proxy user (#{gone})"
    end
  end

  describe "a Configuration step" do
    setup %{conn: conn} do
      tenant = create_tenant()

      user =
        create_user(%{
          email: "overrides_#{System.unique_integer([:positive])}@example.com",
          password: "Password123!",
          password_confirmation: "Password123!",
          current_tenant_id: tenant.id
        })

      # Two 2025-10 spellings, to see them come back in today's vocabulary.
      step = %{
        "plugin" => "configuration",
        "settings" => %{
          "retry_policy" => "safe_methods",
          "timeout_ms" => 2000,
          "protocol_preference" => "http2_only"
        }
      }

      rule =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            name: "Overrides Rule",
            host_pattern: "*.test.com",
            priority: 50,
            steps: [step]
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.create!(tenant: tenant.id)

      {:ok, conn: log_in_user(conn, user), tenant: tenant, rule: rule, step: step}
    end

    test "licensed: the stored overrides are selected and editable", %{conn: conn, rule: rule} do
      {:ok, view, _html} = live(conn, "/pipelines/#{rule.id}/edit")

      assert has_element?(view, "#pipeline-step-0-retry-policy option[value='safe'][selected]")
      assert has_element?(view, "#pipeline-step-0-timeout-ms[value='2000']")

      assert has_element?(
               view,
               "#pipeline-step-0-protocol-preference option[value='http2'][selected]"
             )

      refute has_element?(view, "#pipeline-step-0-unlicensed")
    end

    test "Use Tenant Default removes the key from the step", %{
      conn: conn,
      tenant: tenant,
      rule: rule
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{rule.id}/edit")

      view
      |> element("#pipeline-step-0-retry-policy")
      |> render_change(%{"pipeline-step-0-retry-policy" => ""})

      view
      |> form("form[phx-submit='save']", %{
        "pipeline" => %{
          "name" => rule.name,
          "host_pattern" => rule.host_pattern,
          "priority" => "50"
        }
      })
      |> render_submit()

      saved = Ash.get!(Pipeline, rule.id, authorize?: false, tenant: tenant.id)

      assert [%{"plugin" => "configuration", "settings" => settings}] = saved.steps
      refute Map.has_key?(settings, "retry_policy")
      assert settings["timeout_ms"] == 2000
    end

    test "unlicensed: the step's form is hidden and a save keeps the step", %{
      conn: conn,
      tenant: tenant,
      rule: rule,
      step: step
    } do
      Licensing.put_test_override(:features, %{configuration_plugin: false})

      try do
        {:ok, view, html} = live(conn, "/pipelines/#{rule.id}/edit")

        refute html =~ "configuration_plugin"
        refute has_element?(view, "#pipeline-step-0-retry-policy")
        refute has_element?(view, "#pipeline-step-0-timeout-ms")
        assert has_element?(view, "#pipeline-step-0-unlicensed")

        view
        |> form("form[phx-submit='save']", %{
          "pipeline" => %{
            "name" => rule.name,
            "host_pattern" => rule.host_pattern,
            "priority" => "50"
          }
        })
        |> render_submit()

        saved = Ash.get!(Pipeline, rule.id, authorize?: false, tenant: tenant.id)
        assert saved.steps == [step]
      after
        Licensing.delete_test_override(:features)
      end
    end
  end

  describe "a Transform step" do
    setup %{conn: conn} do
      tenant = create_tenant()

      user =
        create_user(%{
          email: "body_#{System.unique_integer([:positive])}@example.com",
          password: "Password123!",
          password_confirmation: "Password123!",
          current_tenant_id: tenant.id
        })

      rule =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            name: "Legacy Rule",
            host_pattern: "*.test.com",
            priority: 50,
            steps: [
              %{"plugin" => "request_transform", "settings" => %{}},
              %{"plugin" => "response_transform", "settings" => %{}}
            ]
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.create!(tenant: tenant.id)

      {:ok, conn: log_in_user(conn, user), tenant: tenant, rule: rule}
    end

    # `EditorBodyTransformationsTest` covers the body rows themselves.
    test "both transformation pickers offer body transformations", %{conn: conn, rule: rule} do
      {:ok, view, _html} = live(conn, "/pipelines/#{rule.id}/edit")

      assert has_element?(view, "#pipeline-step-0-add-request option[value='body']")
      assert has_element?(view, "#pipeline-step-1-add-response option[value='body']")
      assert has_element?(view, "#pipeline-step-0-add-request option[value='headers']")
    end
  end
end
