defmodule AlterneraWeb.TestsLive.EditorSuggestionsTest do
  @moduledoc """
  The tests editor's name and path fields suggest from the linked exchange
  (`<.suggest_input>`): a mock's response header names, a probe's request
  header and query parameter names (probes are off in the test config, so
  those tests turn them on), a body assertion's JSON path and Ignore
  fields (`BodyPathSuggestions.paths/1`), and the probe's Target URL offers
  the environment's variables after `{{`.
  """

  use AlterneraWeb.ConnCase, async: true
  import AlterneraWeb.WorkbenchHelpers
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Testing.{Environment, Test, Variable}

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Suggestions Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "suggest_#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id
      })

    exchange =
      Alternera.Proxy.HttpExchange
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          method: "POST",
          url: "https://api.example.com/api/orders?page=1",
          status_code: 200,
          request_headers: %{"host" => "api.example.com", "x-trace" => "abc"},
          query_params: %{"page" => "1"},
          request_text_body: ~s({"order": {"id": 7}}),
          response_headers: %{"content-type" => "application/json", "x-request-id" => "r1"},
          response_text_body: ~s({"user": {"email": "a@example.com"}, "items": [{"id": 1}]}),
          response_content_type: "application/json",
          response_time_us: 1000,
          client_ip: "127.0.0.1",
          requested_at: DateTime.utc_now()
        }
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    {:ok, conn: log_in_user(conn, user), tenant: tenant, exchange: exchange}
  end

  defp create_test(tenant, attrs) do
    Test
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "Suggest #{System.unique_integer([:positive])}",
          enabled: true,
          priority: 50,
          status_code: 200,
          conditions: %{"0" => %{"type" => "method", "value" => "POST"}}
        },
        attrs
      ),
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp suggests?(view, selector, value),
    do: has_element?(view, ~s(#{selector}[data-suggestions*='"#{value}"']))

  test "a mock's response header names suggest the exchange's", ctx do
    mock =
      create_test(ctx.tenant, %{
        type: :mock,
        response_text_body: ~s({"ok": true}),
        response_headers: %{"x-old" => "1"},
        created_from_request_id: ctx.exchange.id
      })

    {:ok, view, _html} = live_test_editor(ctx.conn, "/tests/#{mock.id}/edit")

    assert suggests?(view, ~s(input[id^="p0-response-header-name-"]), "x-request-id")
  end

  test "a probe's header and parameter names suggest the exchange's request's", ctx do
    set_feature_flag(:probes_enabled, true)

    probe =
      create_test(ctx.tenant, %{
        type: :probe,
        target_url: "https://api.example.com/api/orders",
        timeout_ms: 1_000,
        conditions: %{},
        request_headers: %{"x-old" => "1"},
        query_params: %{"q" => "1"},
        created_from_request_id: ctx.exchange.id
      })

    {:ok, view, _html} = live_test_editor(ctx.conn, "/tests/#{probe.id}/edit")

    assert suggests?(
             view,
             ~s(input[id^="p0-header-name-"][phx-value-old-name="x-old"]),
             "x-trace"
           )

    assert suggests?(view, ~s(input[id^="p0-query-param-name-"][phx-value-old-name="q"]), "page")
  end

  test "the probe's Target URL offers the environment's variables after {{", ctx do
    set_feature_flag(:probes_enabled, true)

    env =
      Environment
      |> Ash.Changeset.for_create(:create, %{name: "Suggest env"}, tenant: ctx.tenant.id)
      |> Ash.create!(tenant: ctx.tenant.id, authorize?: false)

    Variable
    |> Ash.Changeset.for_create(
      :create,
      %{key: "API_HOST", value: "api.example.com", is_global: false, environment_id: env.id},
      tenant: ctx.tenant.id
    )
    |> Ash.create!(tenant: ctx.tenant.id, authorize?: false)

    probe =
      create_test(ctx.tenant, %{
        type: :probe,
        target_url: "https://{{API_HOST}}/health",
        timeout_ms: 1_000,
        conditions: %{},
        environment_id: env.id
      })

    {:ok, view, _html} = live_test_editor(ctx.conn, "/tests/#{probe.id}/edit")

    assert has_element?(
             view,
             ~s(#p0-test_target_url[phx-hook$=".SuggestInput"][data-suggest-mode="variable"])
           )

    assert suggests?(view, "#p0-test_target_url", "API_HOST")
    assert has_element?(view, "#p0-test_target_url-suggestions[phx-update='ignore']")
  end

  test "body assertions suggest the bodies' JSON paths", ctx do
    spy =
      create_test(ctx.tenant, %{
        type: :spy,
        created_from_request_id: ctx.exchange.id,
        assertions: %{
          "combinator" => "and",
          "groups" => [],
          "assertions" => [
            %{
              "id" => "a1",
              "type" => "response_body",
              "operator" => "json_path_equals",
              "enabled" => true
            },
            %{"id" => "a2", "type" => "response_body", "operator" => "equals", "enabled" => true}
          ],
          "request" => %{
            "combinator" => "and",
            "groups" => [],
            "assertions" => [
              %{
                "id" => "r1",
                "type" => "request_body",
                "operator" => "json_path_equals",
                "enabled" => true
              }
            ]
          }
        }
      })

    {:ok, view, _html} = live_test_editor(ctx.conn, "/tests/#{spy.id}/edit")

    # JSON path: written as Warpath reads it.
    assert suggests?(view, ~s(input[id$="-json-path"]), "$.user.email")
    assert suggests?(view, ~s(input[id$="-json-path"]), "$.order.id")
    # Ignore fields: one item of the comma-separated list at a time.
    assert has_element?(view, ~s(input[id$="-ignore-fields"][data-suggest-mode="list"]))
    assert suggests?(view, ~s(input[id$="-ignore-fields"]), "$.items[*].id")
  end
end
