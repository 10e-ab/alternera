defmodule ReactiveProxyWeb.RoutingRulesLive.EditorBodyTransformationsTest do
  @moduledoc """
  Body transformations in the routing rule editor: both pickers offer the
  type, a row's action select switches the inputs and the stored fields,
  an invalid one is refused without being saved, the note under the
  transformations follows the tenant's body transformations setting, and
  the rule detail panel names them.
  """

  # async: false — the editor reads the body transformations setting from
  # the application-wide settings cache. An async test gets a cache instance
  # of its own, which the LiveView process does not see.
  use ReactiveProxyWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers
  import ExUnit.CaptureLog

  alias ReactiveProxy.RoutingRules.RoutingRule

  @method %{"type" => "method", "value" => "POST"}
  @append %{"type" => "body", "action" => "append", "value" => "!"}

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Rule Body Tx Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "rule_body_tx_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp create_rule(tenant, attrs) do
    RoutingRule
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "Body Tx Rule #{System.unique_integer([:positive])}",
          host_pattern: "api.example.com",
          priority: 50,
          conditions: [@method]
        },
        attrs
      ),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp stored(rule, tenant),
    do: Ash.get!(RoutingRule, rule.id, authorize?: false, tenant: tenant.id)

  # Adds a body transformation on `side` through its picker and returns the
  # key of the new row.
  defp add_body_transformation(view, side) do
    before = transformation_keys(render(view), side)

    view
    |> element("#rule-add-#{side}-transformation-picker")
    |> render_change(%{"#{side}_transformation_type" => "body"})

    [key] = transformation_keys(render(view), side) -- before
    key
  end

  defp transformation_keys(html, side) do
    ~r/id="rule-#{side}-transformation-(transform_\d+)-action"/
    |> Regex.scan(html, capture: :all_but_first)
    |> List.flatten()
    |> Enum.uniq()
  end

  defp choose_action(view, side, key, action) do
    name = "body_action_#{side}_#{key}"

    view
    |> element("#rule-#{side}-transformation-#{key}-action")
    |> render_change(%{"_target" => [name], name => action})
  end

  defp blur(view, side, key, field, value) do
    view
    |> element("#rule-#{side}-transformation-#{key}-#{field}")
    |> render_blur(%{"value" => value})
  end

  defp save(view, rule) do
    view
    |> form("#routing-rule-editor-form", %{
      "routing_rule" => %{
        "name" => rule.name,
        "host_pattern" => rule.host_pattern,
        "priority" => "50"
      }
    })
    |> render_submit()
  end

  describe "adding and saving" do
    test "both pickers offer Body and say it holds the body", %{conn: conn, tenant: tenant} do
      rule = create_rule(tenant, %{})
      {:ok, view, _html} = live(conn, "/routing-rules/#{rule.id}/edit")

      for side <- ~w(request response) do
        option =
          view
          |> element("#rule-add-#{side}-transformation-picker option[value='body']")
          |> render()

        assert option =~ "Body (holds the body in memory)"

        option =
          view
          |> element("#rule-add-#{side}-transformation-picker option[value='headers']")
          |> render()

        refute option =~ "holds the body in memory"
      end
    end

    test "a request body append saves its action and value", %{conn: conn, tenant: tenant} do
      rule = create_rule(tenant, %{})
      {:ok, view, _html} = live(conn, "/routing-rules/#{rule.id}/edit")

      key = add_body_transformation(view, "request")
      choose_action(view, "request", key, "append")
      blur(view, "request", key, "value", "!")

      save(view, rule)

      saved = stored(rule, tenant)
      assert saved.request_transformations == [@append]
      assert saved.response_transformations == []
    end

    test "a response regex replace saves its pattern and replacement", %{
      conn: conn,
      tenant: tenant
    } do
      rule = create_rule(tenant, %{})
      {:ok, view, _html} = live(conn, "/routing-rules/#{rule.id}/edit")

      key = add_body_transformation(view, "response")
      choose_action(view, "response", key, "regex_replace")
      blur(view, "response", key, "pattern", "a+")
      blur(view, "response", key, "replacement", "b")

      save(view, rule)

      saved = stored(rule, tenant)

      assert saved.response_transformations == [
               %{
                 "type" => "body",
                 "action" => "regex_replace",
                 "pattern" => "a+",
                 "replacement" => "b"
               }
             ]

      assert saved.request_transformations == []
    end

    test "JSON set, remove and merge save the fields their action reads", %{
      conn: conn,
      tenant: tenant
    } do
      rule = create_rule(tenant, %{})
      {:ok, view, _html} = live(conn, "/routing-rules/#{rule.id}/edit")

      set = add_body_transformation(view, "request")
      choose_action(view, "request", set, "json_set")
      blur(view, "request", set, "field", "user.name")
      blur(view, "request", set, "value", ~s("Ada"))

      remove = add_body_transformation(view, "response")
      choose_action(view, "response", remove, "json_remove")
      blur(view, "response", remove, "field", "user.password")

      merge = add_body_transformation(view, "response")
      choose_action(view, "response", merge, "json_merge")
      blur(view, "response", merge, "value", ~s({"debug": true}))

      save(view, rule)

      saved = stored(rule, tenant)

      assert saved.request_transformations == [
               %{
                 "type" => "body",
                 "action" => "json_set",
                 "field" => "user.name",
                 "value" => ~s("Ada")
               }
             ]

      # Order is not significant here: the editor holds rows keyed, not ordered.
      assert Enum.sort_by(saved.response_transformations, & &1["action"]) == [
               %{"type" => "body", "action" => "json_merge", "value" => ~s({"debug": true})},
               %{"type" => "body", "action" => "json_remove", "field" => "user.password"}
             ]
    end

    test "switching the action switches the inputs and drops unused fields", %{
      conn: conn,
      tenant: tenant
    } do
      rule = create_rule(tenant, %{})
      {:ok, view, _html} = live(conn, "/routing-rules/#{rule.id}/edit")

      key = add_body_transformation(view, "request")
      prefix = "#rule-request-transformation-#{key}"

      # A new row replaces the body: one value input.
      assert has_element?(view, "#{prefix}-value")
      refute has_element?(view, "#{prefix}-pattern")
      refute has_element?(view, "#{prefix}-field")

      choose_action(view, "request", key, "regex_replace")
      assert has_element?(view, "#{prefix}-pattern")
      assert has_element?(view, "#{prefix}-replacement")
      refute has_element?(view, "#{prefix}-value")
      assert has_element?(view, "#{prefix}-action option[value='regex_replace'][selected]")

      blur(view, "request", key, "pattern", "x")

      choose_action(view, "request", key, "json_remove")
      assert has_element?(view, "#{prefix}-field")
      refute has_element?(view, "#{prefix}-pattern")
      refute has_element?(view, "#{prefix}-value")

      choose_action(view, "request", key, "json_set")
      assert has_element?(view, "#{prefix}-field")
      assert has_element?(view, "#{prefix}-value")

      blur(view, "request", key, "field", "a")
      save(view, rule)

      # The pattern of the earlier action is not carried into the stored row.
      assert stored(rule, tenant).request_transformations == [
               %{"type" => "body", "action" => "json_set", "field" => "a", "value" => ""}
             ]
    end

    test "an invalid body transformation shows the save error and is not stored", %{
      conn: conn,
      tenant: tenant
    } do
      rule = create_rule(tenant, %{})
      {:ok, view, _html} = live(conn, "/routing-rules/#{rule.id}/edit")

      key = add_body_transformation(view, "request")
      choose_action(view, "request", key, "regex_replace")
      blur(view, "request", key, "pattern", "(")

      # The refusal is logged as an error; keep it out of the test output.
      capture_log(fn -> save(view, rule) end)

      assert render(view) =~ "does not compile"
      assert stored(rule, tenant).request_transformations == []
    end
  end

  describe "the note under the transformations" do
    test "renders nothing without a body transformation", %{conn: conn, tenant: tenant} do
      rule = create_rule(tenant, %{})
      {:ok, view, _html} = live(conn, "/routing-rules/#{rule.id}/edit")

      refute has_element?(view, "#rule-body-transformation-off-note")
      refute has_element?(view, "#rule-body-transformation-cost-note")
    end

    test "with body transformations off, says they are skipped and links to the setting", %{
      conn: conn,
      tenant: tenant
    } do
      rule = create_rule(tenant, %{response_transformations: [@append]})
      {:ok, view, _html} = live(conn, "/routing-rules/#{rule.id}/edit")

      note = view |> element("#rule-body-transformation-off-note") |> render()
      assert note =~ "Body transformations are off for this tenant"
      assert note =~ "skipped"
      assert note =~ "Allow body transformations"

      assert has_element?(
               view,
               "#rule-body-transformation-off-note a#rule-body-transformation-settings-link[href='/tenants/#{tenant.id}?tenants_tab=settings']"
             )

      refute has_element?(view, "#rule-body-transformation-cost-note")
    end

    test "appears as soon as a body transformation is added", %{conn: conn, tenant: tenant} do
      rule = create_rule(tenant, %{})
      {:ok, view, _html} = live(conn, "/routing-rules/#{rule.id}/edit")

      add_body_transformation(view, "request")

      assert has_element?(view, "#rule-body-transformation-off-note")
    end

    test "with body transformations on, says what it costs, shows the cap and the exceptions", %{
      conn: conn,
      tenant: tenant
    } do
      rule = create_rule(tenant, %{request_transformations: [@append]})

      # The cache entry is what the editor reads; write it last, after every
      # other write of the setup.
      update_tenant_and_sync(tenant, %{
        body_transformations_enabled: true,
        body_inspect_max_bytes: 2_097_152
      })

      {:ok, view, _html} = live(conn, "/routing-rules/#{rule.id}/edit")

      note = view |> element("#rule-body-transformation-cost-note") |> render()
      assert note =~ "2 MB"
      assert note =~ "re-compresses"
      assert note =~ "gets nothing until the whole body has arrived"
      assert note =~ "206"
      assert note =~ "text/event-stream"
      refute has_element?(view, "#rule-body-transformation-off-note")
    end
  end

  test "the rule detail panel names the body transformations", %{conn: conn, tenant: tenant} do
    rule =
      create_rule(tenant, %{
        request_transformations: [
          @append,
          %{
            "type" => "body",
            "action" => "json_set",
            "field" => "user.name",
            "value" => ~s("Ada")
          }
        ],
        response_transformations: [
          %{
            "type" => "body",
            "action" => "regex_replace",
            "pattern" => "a+",
            "replacement" => "b"
          },
          %{"type" => "body", "action" => "json_remove", "field" => "user.password"}
        ]
      })

    {:ok, view, _html} = live(conn, "/routing-rules?rules_view=table")
    render_click(view, "toggle_expand", %{"id" => rule.id})
    html = render(view)

    assert html =~ "append &quot;!&quot;"
    assert html =~ "json_set user.name = &quot;Ada&quot;"
    assert html =~ "regex_replace /a+/ → b"
    assert html =~ "json_remove user.password"
  end
end
