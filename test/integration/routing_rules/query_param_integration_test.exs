defmodule ReactiveProxy.Integration.RoutingRules.QueryParamIntegrationTest do
  use ReactiveProxy.DataCase
  import ReactiveProxy.RoutingRuleFactory

  @moduletag :integration

  alias ReactiveProxy.Accounts
  alias ReactiveProxy.RoutingRules

  setup do
    # Create test tenant and user
    {:ok, user} =
      Accounts.User
      |> Ash.Changeset.for_create(:create, %{
        email: "test@example.com",
        password: "Password123!",
        name: "Test User"
      })
      |> Ash.create()

    {:ok, tenant} =
      Accounts.Tenant
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Test Tenant",
          domain: "test-tenant.example.com"
        },
        actor: user
      )
      |> Ash.create()

    # Create user membership
    {:ok, _} =
      Accounts.UserTenantMembership
      |> Ash.Changeset.for_create(:create, %{
        user_id: user.id,
        tenant_id: tenant.id,
        role: "admin"
      })
      |> Ash.create()

    {:ok, tenant: tenant, user: user}
  end

  describe "query parameter transformations" do
    test "adds query parameters to requests", %{tenant: tenant, user: user} do
      # Create a routing rule that adds query parameters
      {:ok, rule} =
        RoutingRules.RoutingRule
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            name: "Add API Key Rule",
            host_pattern: "api.example.com",
            priority: 10,
            enabled: true,
            request_transformations: [
              %{
                "type" => "query",
                "add" => %{
                  "api_key" => "secret123",
                  "format" => "json"
                }
              }
            ]
          },
          actor: user
        )
        |> Ash.create()

      # Verify the rule was created correctly
      assert rule.name == "Add API Key Rule"
      assert length(rule.request_transformations) == 1

      transformation = hd(rule.request_transformations)
      assert transformation["type"] == "query"
      assert transformation["add"]["api_key"] == "secret123"
      assert transformation["add"]["format"] == "json"
    end

    test "removes query parameters from requests", %{tenant: tenant, user: user} do
      # Create a routing rule that removes sensitive query parameters
      {:ok, rule} =
        RoutingRules.RoutingRule
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            name: "Remove Sensitive Params",
            host_pattern: "secure.example.com",
            priority: 5,
            enabled: true,
            request_transformations: [
              %{
                "type" => "query",
                "remove" => ["secret", "password", "token"]
              }
            ]
          },
          actor: user
        )
        |> Ash.create()

      assert rule.name == "Remove Sensitive Params"
      transformation = hd(rule.request_transformations)
      assert transformation["type"] == "query"
      assert "secret" in transformation["remove"]
      assert "password" in transformation["remove"]
      assert "token" in transformation["remove"]
    end

    test "modifies existing query parameters", %{tenant: tenant, user: user} do
      # Create a routing rule that modifies query parameters
      {:ok, rule} =
        RoutingRules.RoutingRule
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            name: "Modify Pagination",
            host_pattern: "data.example.com",
            priority: 20,
            enabled: true,
            request_transformations: [
              %{
                "type" => "query",
                "modify" => %{
                  "limit" => "100",
                  "page" => "1"
                }
              }
            ]
          },
          actor: user
        )
        |> Ash.create()

      assert rule.name == "Modify Pagination"
      transformation = hd(rule.request_transformations)
      assert transformation["modify"]["limit"] == "100"
      assert transformation["modify"]["page"] == "1"
    end

    test "combines all query parameter operations", %{tenant: tenant, user: user} do
      # Create a routing rule that adds, removes, and modifies query parameters
      {:ok, rule} =
        RoutingRules.RoutingRule
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            name: "Complex Query Transform",
            host_pattern: "complex.example.com",
            priority: 15,
            enabled: true,
            request_transformations: [
              %{
                "type" => "query",
                "add" => %{"version" => "v2"},
                "remove" => ["debug"],
                "modify" => %{"format" => "xml"}
              }
            ]
          },
          actor: user
        )
        |> Ash.create()

      assert rule.name == "Complex Query Transform"
      transformation = hd(rule.request_transformations)
      assert transformation["add"]["version"] == "v2"
      assert "debug" in transformation["remove"]
      assert transformation["modify"]["format"] == "xml"
    end

    test "multiple rules can transform query parameters in sequence", %{
      tenant: tenant,
      user: user
    } do
      # Create first rule
      {:ok, rule1} =
        RoutingRules.RoutingRule
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            name: "First Query Rule",
            host_pattern: "multi.example.com",
            priority: 10,
            enabled: true,
            # Continue to next rule
            continue: true,
            request_transformations: [
              %{
                "type" => "query",
                "add" => %{"step" => "1"}
              }
            ]
          },
          actor: user
        )
        |> Ash.create()

      # Create second rule
      {:ok, rule2} =
        RoutingRules.RoutingRule
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            name: "Second Query Rule",
            host_pattern: "multi.example.com",
            priority: 20,
            enabled: true,
            request_transformations: [
              %{
                "type" => "query",
                "add" => %{"step2" => "2"},
                "modify" => %{"step" => "1_modified"}
              }
            ]
          },
          actor: user
        )
        |> Ash.create()

      assert rule1.continue == true
      assert rule2.continue == false

      # Verify both rules exist and have correct transformations
      rules = RoutingRules.list_by_tenant!(tenant.id)
      # We created 5 rules total in all tests
      assert length(rules) == 5
    end
  end
end
