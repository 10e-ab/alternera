defmodule ReactiveProxyWeb.RoutingRulesLive.EditorTest do
  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  import Ecto.Query, only: [from: 2]

  alias ReactiveProxy.Licensing
  alias ReactiveProxy.RoutingRules.RoutingRule

  describe "routing rule editor conditions" do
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

      # Create a test routing rule
      rule =
        RoutingRule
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
      {:ok, view, _html} = live(conn, "/routing-rules/#{rule.id}/edit")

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
      {:ok, view, html} = live(conn, "/routing-rules/#{rule.id}/edit")

      # Verify all conditions are displayed (port 443 is shown in input value)
      assert html =~ "443"
      # Check that conditions are being rendered
      assert html =~ "Conditions"

      # Save without changes - use form selector with phx-submit="save"
      view
      |> form("form[phx-submit='save']", %{
        "routing_rule" => %{
          "name" => rule.name,
          "host_pattern" => rule.host_pattern,
          "priority" => "50"
        }
      })
      |> render_submit()

      # Verify in database that conditions persisted
      saved_rule = RoutingRule |> Ash.get!(rule.id, authorize?: false, tenant: tenant.id)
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
        RoutingRule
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
      {:ok, view, _html} = live(ctx.conn, "/routing-rules/#{ctx.rule.id}/edit")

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
        "routing_rule" => %{"name" => "User Rule", "host_pattern" => "*.test.com"}
      })
      |> render_submit()

      saved = Ash.get!(RoutingRule, ctx.rule.id, authorize?: false, tenant: ctx.tenant.id)
      assert [%{"type" => "proxy_user", "value" => value}] = saved.conditions
      assert value == ctx.alice.id
    end

    test "cannot be saved without a proxy user", ctx do
      {:ok, view, _html} = live(ctx.conn, "/routing-rules/#{ctx.rule.id}/edit")

      view
      |> element("select[name='condition_type']")
      |> render_change(%{"condition_type" => "proxy_user"})

      html =
        view
        |> form("form[phx-submit='save']", %{
          "routing_rule" => %{"name" => "User Rule", "host_pattern" => "*.test.com"}
        })
        |> render_submit()

      assert html =~ "id of a proxy user"
      saved = Ash.get!(RoutingRule, ctx.rule.id, authorize?: false, tenant: ctx.tenant.id)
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

      {:ok, _view, html} = live(ctx.conn, "/routing-rules/#{ctx.rule.id}/edit")
      assert html =~ "Unknown proxy user (#{gone})"
    end
  end

  describe "configuration overrides" do
    setup %{conn: conn} do
      tenant = create_tenant()

      user =
        create_user(%{
          email: "overrides_#{System.unique_integer([:positive])}@example.com",
          password: "Password123!",
          password_confirmation: "Password123!",
          current_tenant_id: tenant.id
        })

      rule =
        RoutingRule
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            name: "Overrides Rule",
            host_pattern: "*.test.com",
            priority: 50,
            # Two 2025-10 spellings, to see them come back in today's vocabulary.
            metadata: %{
              "retry_policy" => "safe_methods",
              "timeout_ms" => 2000,
              "protocol_preference" => "http2_only"
            }
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.create!(tenant: tenant.id)

      {:ok, conn: log_in_user(conn, user), tenant: tenant, rule: rule}
    end

    test "licensed: the stored overrides are selected and editable", %{conn: conn, rule: rule} do
      {:ok, _view, html} = live(conn, "/routing-rules/#{rule.id}/edit")

      assert html =~ ~s(name="routing_rule[metadata][timeout_ms]")
      assert html =~ ~s(value="2000")
      # The 2025-10 spelling saved as `http2_only` renders as today's `http2`.
      assert html =~ ~s(<option value="http2" selected)
      refute html =~ "rule-overrides-gate"
      refute html =~ ~s(name="routing_rule[metadata][websocket_enabled]")
    end

    test "unlicensed: the fields are disabled with the reason and a save keeps the overrides",
         %{conn: conn, rule: rule, tenant: tenant} do
      Licensing.put_test_override(:features, %{rule_overrides: false})

      {:ok, view, html} = live(conn, "/routing-rules/#{rule.id}/edit")

      assert html =~ "rule-overrides-gate"
      assert html =~ "rule_overrides"
      assert html =~ ~s(name="routing_rule[metadata][timeout_ms]" value="2000" min=)
      # The hidden inputs carry the canonical stored form: the 2025-10
      # spellings `safe_methods` and `http2_only` become `safe` and `http2`.
      assert html =~ ~s(type="hidden" name="routing_rule[metadata][retry_policy]" value="safe")
      assert html =~ ~s(type="hidden" name="routing_rule[metadata][timeout_ms]" value="2000")

      assert html =~
               ~s(type="hidden" name="routing_rule[metadata][protocol_preference]" value="http2")

      refute html =~ ~s(value="safe_methods")
      refute html =~ ~s(value="http2_only")

      # The disabled controls are not submitted; the hidden inputs are
      # (`form/3` picks them up from the rendered form, so `retry_policy`
      # travels through the hidden input alone).
      view
      |> form("form[phx-submit='save']", %{
        "routing_rule" => %{
          "name" => "renamed",
          "host_pattern" => rule.host_pattern,
          "priority" => "50",
          "metadata" => %{"timeout_ms" => "2000", "protocol_preference" => "http2"}
        }
      })
      |> render_submit()

      saved = RoutingRule |> Ash.get!(rule.id, authorize?: false, tenant: tenant.id)
      assert saved.name == "renamed"
      assert saved.metadata["retry_policy"] == "safe"
      assert saved.metadata["timeout_ms"] == 2000
      assert saved.metadata["protocol_preference"] == "http2"
    end
  end

  describe "saving keeps metadata the editor has no field for" do
    setup %{conn: conn} do
      tenant = create_tenant()

      user =
        create_user(%{
          email: "metadata_#{System.unique_integer([:positive])}@example.com",
          password: "Password123!",
          password_confirmation: "Password123!",
          current_tenant_id: tenant.id
        })

      rule =
        RoutingRule
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            name: "Custom Metadata Rule",
            host_pattern: "*.test.com",
            priority: 50,
            metadata: %{"custom_key" => "kept", "retry_policy" => "safe"}
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.create!(tenant: tenant.id)

      {:ok, conn: log_in_user(conn, user), tenant: tenant, rule: rule}
    end

    test "a custom key survives a save that changes an override",
         %{conn: conn, rule: rule, tenant: tenant} do
      {:ok, view, _html} = live(conn, "/routing-rules/#{rule.id}/edit")

      view
      |> form("form[phx-submit='save']", %{
        "routing_rule" => %{
          "name" => rule.name,
          "host_pattern" => rule.host_pattern,
          "priority" => "50",
          "metadata" => %{"retry_policy" => "disabled"}
        }
      })
      |> render_submit()

      saved = RoutingRule |> Ash.get!(rule.id, authorize?: false, tenant: tenant.id)
      assert saved.metadata["custom_key"] == "kept"
      assert saved.metadata["retry_policy"] == "disabled"
    end

    test "picking Use Tenant Default removes the stored override and keeps the custom key",
         %{conn: conn, rule: rule, tenant: tenant} do
      {:ok, view, _html} = live(conn, "/routing-rules/#{rule.id}/edit")

      view
      |> form("form[phx-submit='save']", %{
        "routing_rule" => %{
          "name" => rule.name,
          "host_pattern" => rule.host_pattern,
          "priority" => "50",
          "metadata" => %{"retry_policy" => "", "timeout_ms" => "", "protocol_preference" => ""}
        }
      })
      |> render_submit()

      saved = RoutingRule |> Ash.get!(rule.id, authorize?: false, tenant: tenant.id)
      assert saved.metadata == %{"custom_key" => "kept"}
    end
  end

  describe "body transformations" do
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
        RoutingRule
        |> Ash.Changeset.for_create(
          :create,
          %{tenant_id: tenant.id, name: "Legacy Rule", host_pattern: "*.test.com", priority: 50},
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.create!(tenant: tenant.id)

      {:ok, conn: log_in_user(conn, user), tenant: tenant, rule: rule}
    end

    test "the editor does not offer body transformations", %{conn: conn, rule: rule} do
      {:ok, _view, html} = live(conn, "/routing-rules/#{rule.id}/edit")

      refute html =~ ~s(<option value="body">)
      assert html =~ ~s(<option value="headers">)
    end

    test "a stray body transformation still renders and can be deleted", %{
      conn: conn,
      rule: rule
    } do
      # The resource refuses this shape, so it can only be planted underneath
      # Ash. Nothing should create one any more, but a row that predates the
      # retirement must not break the editor that has to remove it.
      {1, _} =
        ReactiveProxy.Repo.update_all(
          from(r in "routing_rules", where: r.id == type(^rule.id, :binary_id)),
          set: [
            request_transformations: [
              %{"type" => "body", "action" => "replace", "value" => "{}"}
            ]
          ]
        )

      {:ok, _view, html} = live(conn, "/routing-rules/#{rule.id}/edit")

      # It falls through to the generic branch with a delete button, and says
      # it is retired: "Configuration needed" invited the author to configure
      # something the changeset refuses on every save.
      assert html =~ "Retired: body transformations can no longer be saved"
      refute html =~ "Configuration needed"
      assert html =~ ~s(phx-click="remove_transformation")
      refute html =~ ~s(phx-change="update_body_action")
    end
  end
end
