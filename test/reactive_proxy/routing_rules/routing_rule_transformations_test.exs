defmodule ReactiveProxy.RoutingRules.RoutingRuleTransformationsTest do
  use ReactiveProxy.DataCase, async: true

  alias ReactiveProxy.RoutingRules.RoutingRule

  describe "routing rule transformations persistence" do
    setup do
      # A REAL tenant: routing_rules.tenant_id is a foreign key (ON DELETE
      # RESTRICT), so a fabricated id is rejected by the database.
      tenant = ReactiveProxy.TestHelpers.create_tenant()
      {:ok, tenant_id: tenant.id}
    end

    test "can save and retrieve host rewrite transformations", %{tenant_id: tenant_id} do
      # Create a rule with host rewrite transformation
      rule =
        RoutingRule
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant_id,
            name: "Host Rewrite Rule",
            host_pattern: "*.source.com",
            priority: 50,
            request_transformations: [
              %{"type" => "rewrite_host", "target_host" => "localhost:8089"}
            ]
          },
          authorize?: false
        )
        |> Ash.create!(tenant: tenant_id)

      assert length(rule.request_transformations) == 1
      transformation = Enum.at(rule.request_transformations, 0)
      assert transformation["type"] == "rewrite_host"
      assert transformation["target_host"] == "localhost:8089"

      # Retrieve the rule and verify transformation persisted
      retrieved_rule = RoutingRule |> Ash.get!(rule.id, authorize?: false, tenant: tenant_id)
      assert length(retrieved_rule.request_transformations) == 1
      transformation = Enum.at(retrieved_rule.request_transformations, 0)
      assert transformation["type"] == "rewrite_host"
      assert transformation["target_host"] == "localhost:8089"
    end

    test "can update host rewrite target", %{tenant_id: tenant_id} do
      # Create a rule with host rewrite
      rule =
        RoutingRule
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant_id,
            name: "Update Host Test",
            host_pattern: "*.test.com",
            priority: 60,
            request_transformations: [
              %{"type" => "rewrite_host", "target_host" => "original.local:3000"}
            ]
          },
          authorize?: false
        )
        |> Ash.create!(tenant: tenant_id)

      # Update the target host
      updated_rule =
        rule
        |> Ash.Changeset.for_update(
          :update,
          %{
            request_transformations: [
              %{"type" => "rewrite_host", "target_host" => "updated.local:4000"}
            ]
          },
          authorize?: false,
          tenant: tenant_id
        )
        |> Ash.update!(tenant: tenant_id)

      assert length(updated_rule.request_transformations) == 1
      transformation = Enum.at(updated_rule.request_transformations, 0)
      assert transformation["target_host"] == "updated.local:4000"
    end

    test "can save header transformations with add and remove", %{tenant_id: tenant_id} do
      # Create a rule with header transformations
      rule =
        RoutingRule
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant_id,
            name: "Header Transform Rule",
            host_pattern: "api.example.com",
            priority: 70,
            request_transformations: [
              %{
                "type" => "headers",
                "add" => %{"X-Custom" => "value1", "X-Another" => "value2"},
                "remove" => ["Authorization", "Cookie"]
              }
            ],
            response_transformations: [
              %{
                "type" => "headers",
                "add" => %{"Cache-Control" => "no-cache"},
                "remove" => ["Server", "X-Powered-By"]
              }
            ]
          },
          authorize?: false
        )
        |> Ash.create!(tenant: tenant_id)

      # Verify request transformations
      req_transform = Enum.at(rule.request_transformations, 0)
      assert req_transform["type"] == "headers"
      assert req_transform["add"]["X-Custom"] == "value1"
      assert req_transform["add"]["X-Another"] == "value2"
      assert "Authorization" in req_transform["remove"]
      assert "Cookie" in req_transform["remove"]

      # Verify response transformations
      resp_transform = Enum.at(rule.response_transformations, 0)
      assert resp_transform["type"] == "headers"
      assert resp_transform["add"]["Cache-Control"] == "no-cache"
      assert "Server" in resp_transform["remove"]
      assert "X-Powered-By" in resp_transform["remove"]
    end

    test "can save path rewrite transformations", %{tenant_id: tenant_id} do
      # Create a rule with path rewrite
      rule =
        RoutingRule
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant_id,
            name: "Path Rewrite Rule",
            host_pattern: "*.api.com",
            priority: 80,
            request_transformations: [
              %{"type" => "rewrite", "new_path" => "/api/v2$1"}
            ]
          },
          authorize?: false
        )
        |> Ash.create!(tenant: tenant_id)

      transformation = Enum.at(rule.request_transformations, 0)
      assert transformation["type"] == "rewrite"
      assert transformation["new_path"] == "/api/v2$1"
    end

    test "can have multiple transformations of different types", %{tenant_id: tenant_id} do
      # Create a rule with multiple transformations
      rule =
        RoutingRule
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant_id,
            name: "Multi Transform Rule",
            host_pattern: "*.multi.com",
            priority: 90,
            request_transformations: [
              %{"type" => "rewrite_host", "target_host" => "backend.local:5000"},
              %{"type" => "rewrite", "new_path" => "/v2$1"},
              %{
                "type" => "headers",
                "add" => %{"X-Forwarded-For" => "proxy"},
                "remove" => ["Cookie"]
              }
            ]
          },
          authorize?: false
        )
        |> Ash.create!(tenant: tenant_id)

      assert length(rule.request_transformations) == 3

      # Verify each transformation type
      host_transform = Enum.find(rule.request_transformations, &(&1["type"] == "rewrite_host"))
      assert host_transform["target_host"] == "backend.local:5000"

      path_transform = Enum.find(rule.request_transformations, &(&1["type"] == "rewrite"))
      assert path_transform["new_path"] == "/v2$1"

      header_transform = Enum.find(rule.request_transformations, &(&1["type"] == "headers"))
      assert header_transform["add"]["X-Forwarded-For"] == "proxy"
      assert "Cookie" in header_transform["remove"]
    end

    test "empty transformations are saved as empty lists", %{tenant_id: tenant_id} do
      # Create a rule without transformations
      rule =
        RoutingRule
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant_id,
            name: "No Transform Rule",
            host_pattern: "*.empty.com",
            priority: 100,
            request_transformations: [],
            response_transformations: []
          },
          authorize?: false
        )
        |> Ash.create!(tenant: tenant_id)

      assert rule.request_transformations == []
      assert rule.response_transformations == []

      # Add transformations later
      updated_rule =
        rule
        |> Ash.Changeset.for_update(
          :update,
          %{
            request_transformations: [
              %{"type" => "rewrite_host", "target_host" => "added.local"}
            ]
          },
          authorize?: false,
          tenant: tenant_id
        )
        |> Ash.update!(tenant: tenant_id)

      assert length(updated_rule.request_transformations) == 1
      assert updated_rule.response_transformations == []
    end

    test "transformations persist after multiple updates", %{tenant_id: tenant_id} do
      # Create initial rule
      rule =
        RoutingRule
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant_id,
            name: "Persistence Test",
            host_pattern: "*.persist.com",
            priority: 110
          },
          authorize?: false
        )
        |> Ash.create!(tenant: tenant_id)

      # First update - add host rewrite
      rule =
        rule
        |> Ash.Changeset.for_update(
          :update,
          %{
            request_transformations: [
              %{"type" => "rewrite_host", "target_host" => "first.local"}
            ]
          },
          authorize?: false,
          tenant: tenant_id
        )
        |> Ash.update!(tenant: tenant_id)

      assert length(rule.request_transformations) == 1

      # Second update - add headers transformation
      rule =
        rule
        |> Ash.Changeset.for_update(
          :update,
          %{
            request_transformations:
              rule.request_transformations ++
                [
                  %{"type" => "headers", "add" => %{"X-Test" => "yes"}, "remove" => []}
                ]
          },
          authorize?: false,
          tenant: tenant_id
        )
        |> Ash.update!(tenant: tenant_id)

      assert length(rule.request_transformations) == 2

      # Verify both transformations are still there
      retrieved_rule = RoutingRule |> Ash.get!(rule.id, authorize?: false, tenant: tenant_id)
      assert length(retrieved_rule.request_transformations) == 2

      host_transform =
        Enum.find(retrieved_rule.request_transformations, &(&1["type"] == "rewrite_host"))

      assert host_transform["target_host"] == "first.local"

      header_transform =
        Enum.find(retrieved_rule.request_transformations, &(&1["type"] == "headers"))

      assert header_transform["add"]["X-Test"] == "yes"
    end
  end

  # A rule's header names and its rewritten path are written into the request
  # head the upstream reads; see `H1PoolForwarder` for what happens to a rule
  # that was stored before this was checked.
  describe "what a transformation may write into a request head" do
    setup do
      tenant = ReactiveProxy.TestHelpers.create_tenant()
      {:ok, tenant_id: tenant.id}
    end

    defp create_rule(tenant_id, field, transformations) do
      RoutingRule
      |> Ash.Changeset.for_create(
        :create,
        Map.put(
          %{tenant_id: tenant_id, name: "Shape", host_pattern: "*.shape.test", priority: 50},
          field,
          transformations
        ),
        authorize?: false
      )
      |> Ash.create(tenant: tenant_id)
    end

    test "header names must be tokens, wherever the rule names them", %{tenant_id: tenant_id} do
      for transformation <- [
            %{"type" => "headers", "add" => %{"X Space" => "v"}},
            %{"type" => "headers", "set" => %{"X-Colon: y" => "v"}},
            %{"type" => "headers", "modify" => %{"Content-Length " => "0"}},
            %{"type" => "headers", "remove" => ["X-Ok", "not a name"]},
            %{"type" => "headers", "add" => %{"" => "v"}}
          ],
          field <- [:request_transformations, :response_transformations] do
        assert {:error, error} = create_rule(tenant_id, field, [transformation])
        assert Exception.message(error) =~ "is not a valid header name"
      end
    end

    test "valid header names are accepted in any case", %{tenant_id: tenant_id} do
      assert {:ok, _rule} =
               create_rule(tenant_id, :request_transformations, [
                 %{
                   "type" => "headers",
                   "add" => %{"X-Custom-Header" => "v", "x_lower.case~1" => "v"},
                   "set" => %{"Authorization" => "Bearer {{token}}"},
                   "remove" => ["X-Debug"]
                 }
               ])
    end

    test "a path may not carry a space or a control character", %{tenant_id: tenant_id} do
      for transformation <- [
            %{"type" => "path", "action" => "rewrite", "value" => "/a b"},
            %{"type" => "path", "action" => "prefix", "value" => "/pre\tfix"},
            %{"type" => "rewrite", "new_path" => "/a\r\nb"}
          ] do
        assert {:error, error} =
                 create_rule(tenant_id, :request_transformations, [transformation])

        assert Exception.message(error) =~ "space or a control character"
      end
    end

    test "an ordinary path is accepted", %{tenant_id: tenant_id} do
      assert {:ok, _rule} =
               create_rule(tenant_id, :request_transformations, [
                 %{"type" => "path", "action" => "rewrite", "value" => "/api/v2/users?x=%20y"},
                 %{"type" => "path", "action" => "strip_prefix", "value" => "/old"}
               ])
    end
  end
end
