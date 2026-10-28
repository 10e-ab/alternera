defmodule AlterneraProxy.Integration.Testing.BodyConditionsIntegrationTest do
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.UserTenantMembership
  alias AlterneraProxy.Testing
  alias AlterneraProxy.Testing.TestMatcher

  setup do
    # Create test tenant and user using helpers
    tenant = create_tenant()
    user = create_user()

    # Create user membership
    _membership =
      UserTenantMembership
      |> Ash.Changeset.for_create(:create, %{
        user_id: user.id,
        tenant_id: tenant.id,
        role: "tenant_admin"
      })
      |> Ash.create!(authorize?: false)

    {:ok, tenant: tenant, user: user, tenant_id: tenant.id}
  end

  describe "request body text conditions" do
    test "matches mock when body contains expected text", %{tenant_id: tenant_id, user: user} do
      # Create a mock test that matches requests containing "admin_action"
      {:ok, test} =
        Testing.Test
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant_id,
            name: "Admin Action Mock",
            type: :mock,
            enabled: true,
            priority: 100,
            conditions: %{
              "0" => %{
                "type" => "method",
                "operator" => "equals",
                "value" => "POST",
                "enabled" => true
              },
              "1" => %{
                "type" => "request_body",
                "operator" => "contains",
                "value" => "admin_action",
                "enabled" => true
              }
            },
            status_code: 200,
            response_text_body: ~s({"status": "admin_action_processed"})
          },
          actor: user,
          tenant: tenant_id
        )
        |> Ash.create()

      assert test.name == "Admin Action Mock"
      assert test.type == :mock
      assert map_size(test.conditions) == 2

      condition = test.conditions["1"]
      assert condition["type"] == "request_body"
      assert condition["operator"] == "contains"
      assert condition["value"] == "admin_action"

      # Test the matcher directly with a matching request
      request = %{
        method: "POST",
        path: "/api/actions",
        body: ~s({"action": "admin_action", "user_id": 123})
      }

      assert TestMatcher.matches?(test, request)

      # Test with non-matching request
      non_matching_request = %{
        method: "POST",
        path: "/api/actions",
        body: ~s({"action": "user_action", "user_id": 123})
      }

      refute TestMatcher.matches?(test, non_matching_request)
    end

    test "matches mock with exact body match", %{tenant_id: tenant_id, user: user} do
      exact_body = ~s({"exact":"match"})

      {:ok, test} =
        Testing.Test
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant_id,
            name: "Exact Body Mock",
            type: :mock,
            enabled: true,
            priority: 100,
            conditions: %{
              "0" => %{
                "type" => "method",
                "operator" => "equals",
                "value" => "POST",
                "enabled" => true
              },
              "1" => %{
                "type" => "request_body",
                "operator" => "equals",
                "value" => exact_body,
                "enabled" => true
              }
            },
            status_code: 200,
            response_text_body: ~s({"status": "exact_match"})
          },
          actor: user,
          tenant: tenant_id
        )
        |> Ash.create()

      # Test exact match
      matching_request = %{
        method: "POST",
        path: "/api/data",
        body: exact_body
      }

      assert TestMatcher.matches?(test, matching_request)

      # Test non-exact match
      non_matching_request = %{
        method: "POST",
        path: "/api/data",
        body: ~s({"exact":"no_match"})
      }

      refute TestMatcher.matches?(test, non_matching_request)
    end

    test "matches mock with regex pattern", %{tenant_id: tenant_id, user: user} do
      {:ok, test} =
        Testing.Test
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant_id,
            name: "Regex Body Mock",
            type: :mock,
            enabled: true,
            priority: 100,
            conditions: %{
              "0" => %{
                "type" => "method",
                "operator" => "equals",
                "value" => "POST",
                "enabled" => true
              },
              "1" => %{
                "type" => "request_body",
                "operator" => "regex",
                "value" => "user_\\d+",
                "enabled" => true
              }
            },
            status_code: 200,
            response_text_body: ~s({"status": "regex_match"})
          },
          actor: user,
          tenant: tenant_id
        )
        |> Ash.create()

      # Test regex match
      matching_request = %{
        method: "POST",
        path: "/api/users",
        body: ~s({"user_id": "user_123"})
      }

      assert TestMatcher.matches?(test, matching_request)

      # Test non-match
      non_matching_request = %{
        method: "POST",
        path: "/api/users",
        body: ~s({"user_id": "admin"})
      }

      refute TestMatcher.matches?(test, non_matching_request)
    end
  end

  describe "request body JSON path conditions" do
    test "matches mock based on JSON path value", %{tenant_id: tenant_id, user: user} do
      # Create a mock that matches when user role is "admin"
      {:ok, test} =
        Testing.Test
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant_id,
            name: "Admin Role Mock",
            type: :mock,
            enabled: true,
            priority: 100,
            conditions: %{
              "0" => %{
                "type" => "method",
                "operator" => "equals",
                "value" => "POST",
                "enabled" => true
              },
              "1" => %{
                "type" => "request_body_json",
                "operator" => "json_path",
                "json_path" => "$.user.role",
                "expected_value" => "admin",
                "enabled" => true
              }
            },
            status_code: 200,
            response_text_body: ~s({"access": "granted"})
          },
          actor: user,
          tenant: tenant_id
        )
        |> Ash.create()

      assert test.name == "Admin Role Mock"
      condition = test.conditions["1"]
      assert condition["type"] == "request_body_json"
      assert condition["json_path"] == "$.user.role"
      assert condition["expected_value"] == "admin"

      # Test matching request
      matching_request = %{
        method: "POST",
        path: "/api/admin",
        body: ~s({"user": {"role": "admin", "name": "John"}})
      }

      assert TestMatcher.matches?(test, matching_request)

      # Test non-matching request (different role)
      non_matching_request = %{
        method: "POST",
        path: "/api/admin",
        body: ~s({"user": {"role": "user", "name": "John"}})
      }

      refute TestMatcher.matches?(test, non_matching_request)
    end

    test "matches mock based on JSON path existence", %{tenant_id: tenant_id, user: user} do
      # Create a mock that matches when email field exists (no expected value)
      {:ok, test} =
        Testing.Test
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant_id,
            name: "Email Exists Mock",
            type: :mock,
            enabled: true,
            priority: 100,
            conditions: %{
              "0" => %{
                "type" => "method",
                "operator" => "equals",
                "value" => "POST",
                "enabled" => true
              },
              "1" => %{
                "type" => "request_body_json",
                "operator" => "json_path",
                "json_path" => "$.user.email",
                "enabled" => true
              }
            },
            status_code: 200,
            response_text_body: ~s({"status": "email_found"})
          },
          actor: user,
          tenant: tenant_id
        )
        |> Ash.create()

      # Test when email exists
      matching_request = %{
        method: "POST",
        path: "/api/users",
        body: ~s({"user": {"email": "test@example.com", "name": "John"}})
      }

      assert TestMatcher.matches?(test, matching_request)

      # Test when email doesn't exist
      non_matching_request = %{
        method: "POST",
        path: "/api/users",
        body: ~s({"user": {"name": "John"}})
      }

      refute TestMatcher.matches?(test, non_matching_request)
    end

    test "matches mock with nested JSON path", %{tenant_id: tenant_id, user: user} do
      {:ok, test} =
        Testing.Test
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant_id,
            name: "Nested JSON Mock",
            type: :mock,
            enabled: true,
            priority: 100,
            conditions: %{
              "0" => %{
                "type" => "method",
                "operator" => "equals",
                "value" => "POST",
                "enabled" => true
              },
              "1" => %{
                "type" => "request_body_json",
                "operator" => "json_path",
                "json_path" => "$.data.profile.subscription",
                "expected_value" => "premium",
                "enabled" => true
              }
            },
            status_code: 200,
            response_text_body: ~s({"access": "premium_features"})
          },
          actor: user,
          tenant: tenant_id
        )
        |> Ash.create()

      # Test matching nested path
      matching_request = %{
        method: "POST",
        path: "/api/features",
        body: ~s({"data": {"profile": {"subscription": "premium", "user": "john"}}})
      }

      assert TestMatcher.matches?(test, matching_request)

      # Test non-matching value
      non_matching_request = %{
        method: "POST",
        path: "/api/features",
        body: ~s({"data": {"profile": {"subscription": "free", "user": "john"}}})
      }

      refute TestMatcher.matches?(test, non_matching_request)
    end

    test "matches mock with array element JSON path", %{tenant_id: tenant_id, user: user} do
      {:ok, test} =
        Testing.Test
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant_id,
            name: "Array Element Mock",
            type: :mock,
            enabled: true,
            priority: 100,
            conditions: %{
              "0" => %{
                "type" => "method",
                "operator" => "equals",
                "value" => "POST",
                "enabled" => true
              },
              "1" => %{
                "type" => "request_body_json",
                "operator" => "json_path",
                "json_path" => "$.items[0].category",
                "expected_value" => "electronics",
                "enabled" => true
              }
            },
            status_code: 200,
            response_text_body: ~s({"discount": "10%"})
          },
          actor: user,
          tenant: tenant_id
        )
        |> Ash.create()

      # Test matching array element
      matching_request = %{
        method: "POST",
        path: "/api/cart",
        body: ~s({"items": [{"category": "electronics", "price": 100}]})
      }

      assert TestMatcher.matches?(test, matching_request)

      # Test non-matching category
      non_matching_request = %{
        method: "POST",
        path: "/api/cart",
        body: ~s({"items": [{"category": "books", "price": 20}]})
      }

      refute TestMatcher.matches?(test, non_matching_request)
    end
  end

  describe "combined conditions with body matching" do
    test "matches mock when both path and body conditions match", %{
      tenant_id: tenant_id,
      user: user
    } do
      {:ok, test} =
        Testing.Test
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant_id,
            name: "Combined Conditions Mock",
            type: :mock,
            enabled: true,
            priority: 100,
            conditions: %{
              "1" => %{
                "type" => "path",
                "operator" => "equals",
                "pattern" => "/api/admin",
                "enabled" => true
              },
              "2" => %{
                "type" => "request_body_json",
                "operator" => "json_path",
                "json_path" => "$.user.role",
                "expected_value" => "admin",
                "enabled" => true
              }
            },
            status_code: 200,
            response_text_body: ~s({"access": "admin_granted"})
          },
          actor: user,
          tenant: tenant_id
        )
        |> Ash.create()

      # Test when both conditions match
      matching_request = %{
        method: "POST",
        path: "/api/admin",
        body: ~s({"user": {"role": "admin"}})
      }

      assert TestMatcher.matches?(test, matching_request)

      # Test when path matches but body doesn't
      path_only_match = %{
        method: "POST",
        path: "/api/admin",
        body: ~s({"user": {"role": "user"}})
      }

      refute TestMatcher.matches?(test, path_only_match)

      # Test when body matches but path doesn't
      body_only_match = %{
        method: "POST",
        path: "/api/users",
        body: ~s({"user": {"role": "admin"}})
      }

      refute TestMatcher.matches?(test, body_only_match)
    end
  end

  describe "error handling" do
    test "handles invalid JSON gracefully", %{tenant_id: tenant_id, user: user} do
      {:ok, test} =
        Testing.Test
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant_id,
            name: "JSON Path Mock",
            type: :mock,
            enabled: true,
            priority: 100,
            conditions: %{
              "0" => %{
                "type" => "method",
                "operator" => "equals",
                "value" => "POST",
                "enabled" => true
              },
              "1" => %{
                "type" => "request_body_json",
                "operator" => "json_path",
                "json_path" => "$.user.role",
                "expected_value" => "admin",
                "enabled" => true
              }
            },
            status_code: 200,
            response_text_body: ~s({"status": "ok"})
          },
          actor: user,
          tenant: tenant_id
        )
        |> Ash.create()

      # Test with invalid JSON - should not match
      invalid_json_request = %{
        method: "POST",
        path: "/api/data",
        body: "invalid json {"
      }

      refute TestMatcher.matches?(test, invalid_json_request)
    end

    test "handles empty body gracefully", %{tenant_id: tenant_id, user: user} do
      {:ok, test} =
        Testing.Test
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant_id,
            name: "Body Contains Mock",
            type: :mock,
            enabled: true,
            priority: 100,
            conditions: %{
              "0" => %{
                "type" => "method",
                "operator" => "equals",
                "value" => "GET",
                "enabled" => true
              },
              "1" => %{
                "type" => "request_body",
                "operator" => "contains",
                "value" => "something",
                "enabled" => true
              }
            },
            status_code: 200,
            response_text_body: ~s({"status": "ok"})
          },
          actor: user,
          tenant: tenant_id
        )
        |> Ash.create()

      # Test with no body - should not match
      no_body_request = %{
        method: "GET",
        path: "/api/data"
      }

      refute TestMatcher.matches?(test, no_body_request)
    end
  end
end
