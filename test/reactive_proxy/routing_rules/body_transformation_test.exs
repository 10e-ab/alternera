defmodule ReactiveProxy.RoutingRules.BodyTransformationTest do
  @moduledoc """
  Unit tests for body transformations in the RoutingRuleTransformer module.
  Tests various body manipulation operations including replace, append, prepend,
  regex replace, and JSON operations.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Proxy.RoutingRuleTransformer

  describe "body replace transformation" do
    test "replaces entire body with new value" do
      request = %{
        method: "POST",
        url: "http://example.com/api",
        body: "original body content"
      }

      rules = [
        %{
          request_transformations: [
            %{"type" => "body", "action" => "replace", "value" => "new body content"}
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      assert result.body == "new body content"
    end

    test "replaces empty body" do
      request = %{body: ""}

      rules = [
        %{
          request_transformations: [
            %{"type" => "body", "action" => "replace", "value" => "new content"}
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      assert result.body == "new content"
    end

    test "replaces nil body" do
      request = %{}

      rules = [
        %{
          request_transformations: [
            %{"type" => "body", "action" => "replace", "value" => "new content"}
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      assert result.body == "new content"
    end
  end

  describe "body append transformation" do
    test "appends value to end of body" do
      request = %{body: "Hello"}

      rules = [
        %{
          request_transformations: [
            %{"type" => "body", "action" => "append", "value" => " World"}
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      assert result.body == "Hello World"
    end

    test "appends to empty body" do
      request = %{body: ""}

      rules = [
        %{
          request_transformations: [
            %{"type" => "body", "action" => "append", "value" => "appended"}
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      assert result.body == "appended"
    end
  end

  describe "body prepend transformation" do
    test "prepends value to beginning of body" do
      request = %{body: "World"}

      rules = [
        %{
          request_transformations: [
            %{"type" => "body", "action" => "prepend", "value" => "Hello "}
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      assert result.body == "Hello World"
    end

    test "prepends to empty body" do
      request = %{body: ""}

      rules = [
        %{
          request_transformations: [
            %{"type" => "body", "action" => "prepend", "value" => "prepended"}
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      assert result.body == "prepended"
    end
  end

  describe "body regex_replace transformation" do
    test "replaces pattern with replacement" do
      request = %{body: "Hello World, Hello Universe"}

      rules = [
        %{
          request_transformations: [
            %{
              "type" => "body",
              "action" => "regex_replace",
              "pattern" => "Hello",
              "replacement" => "Hi"
            }
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      assert result.body == "Hi World, Hi Universe"
    end

    test "handles capture groups in replacement" do
      request = %{body: "user_id=123, user_id=456"}

      rules = [
        %{
          request_transformations: [
            %{
              "type" => "body",
              "action" => "regex_replace",
              "pattern" => "user_id=(\\d+)",
              "replacement" => "id=\\1"
            }
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      assert result.body == "id=123, id=456"
    end

    test "handles invalid regex pattern gracefully" do
      request = %{body: "some content"}

      rules = [
        %{
          request_transformations: [
            %{
              "type" => "body",
              "action" => "regex_replace",
              "pattern" => "[invalid",
              "replacement" => "test"
            }
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      # Should return unchanged body on invalid pattern
      assert result.body == "some content"
    end

    test "removes pattern when replacement is empty" do
      request = %{body: "Hello SECRET World"}

      rules = [
        %{
          request_transformations: [
            %{
              "type" => "body",
              "action" => "regex_replace",
              "pattern" => "SECRET ",
              "replacement" => ""
            }
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      assert result.body == "Hello World"
    end
  end

  describe "json_set transformation" do
    test "sets a top-level JSON field" do
      request = %{body: ~s({"name": "John", "age": 30})}

      rules = [
        %{
          request_transformations: [
            %{
              "type" => "body",
              "action" => "json_set",
              "field" => "email",
              "value" => "john@example.com"
            }
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      decoded = Jason.decode!(result.body)
      assert decoded["email"] == "john@example.com"
      assert decoded["name"] == "John"
      assert decoded["age"] == 30
    end

    test "overwrites existing JSON field" do
      request = %{body: ~s({"name": "John", "age": 30})}

      rules = [
        %{
          request_transformations: [
            %{"type" => "body", "action" => "json_set", "field" => "name", "value" => "Jane"}
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      decoded = Jason.decode!(result.body)
      assert decoded["name"] == "Jane"
    end

    test "sets nested JSON field with dot notation" do
      request = %{body: ~s({"user": {"name": "John"}})}

      rules = [
        %{
          request_transformations: [
            %{
              "type" => "body",
              "action" => "json_set",
              "field" => "user.email",
              "value" => "john@example.com"
            }
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      decoded = Jason.decode!(result.body)
      assert decoded["user"]["email"] == "john@example.com"
      assert decoded["user"]["name"] == "John"
    end

    test "creates nested path if it doesn't exist" do
      request = %{body: ~s({"name": "John"})}

      rules = [
        %{
          request_transformations: [
            %{
              "type" => "body",
              "action" => "json_set",
              "field" => "meta.created_at",
              "value" => "2024-01-01"
            }
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      decoded = Jason.decode!(result.body)
      assert decoded["meta"]["created_at"] == "2024-01-01"
    end

    test "handles non-JSON body gracefully" do
      request = %{body: "not json content"}

      rules = [
        %{
          request_transformations: [
            %{"type" => "body", "action" => "json_set", "field" => "key", "value" => "value"}
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      # Should return unchanged body for non-JSON
      assert result.body == "not json content"
    end
  end

  describe "json_remove transformation" do
    test "removes a top-level JSON field" do
      request = %{body: ~s({"name": "John", "password": "secret", "age": 30})}

      rules = [
        %{
          request_transformations: [
            %{"type" => "body", "action" => "json_remove", "field" => "password"}
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      decoded = Jason.decode!(result.body)
      refute Map.has_key?(decoded, "password")
      assert decoded["name"] == "John"
      assert decoded["age"] == 30
    end

    test "removes nested JSON field with dot notation" do
      request = %{body: ~s({"user": {"name": "John", "secret": "hidden"}})}

      rules = [
        %{
          request_transformations: [
            %{"type" => "body", "action" => "json_remove", "field" => "user.secret"}
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      decoded = Jason.decode!(result.body)
      refute Map.has_key?(decoded["user"], "secret")
      assert decoded["user"]["name"] == "John"
    end

    test "handles non-existent field gracefully" do
      request = %{body: ~s({"name": "John"})}

      rules = [
        %{
          request_transformations: [
            %{"type" => "body", "action" => "json_remove", "field" => "nonexistent"}
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      decoded = Jason.decode!(result.body)
      assert decoded["name"] == "John"
    end
  end

  describe "json_merge transformation" do
    test "merges map value into JSON body" do
      request = %{body: ~s({"name": "John"})}

      rules = [
        %{
          request_transformations: [
            %{
              "type" => "body",
              "action" => "json_merge",
              "value" => %{"age" => 30, "city" => "NYC"}
            }
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      decoded = Jason.decode!(result.body)
      assert decoded["name"] == "John"
      assert decoded["age"] == 30
      assert decoded["city"] == "NYC"
    end

    test "merges JSON string value into body" do
      request = %{body: ~s({"name": "John"})}

      rules = [
        %{
          request_transformations: [
            %{
              "type" => "body",
              "action" => "json_merge",
              "value" => ~s({"age": 30})
            }
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      decoded = Jason.decode!(result.body)
      assert decoded["name"] == "John"
      assert decoded["age"] == 30
    end

    test "invalid JSON string merge value is ignored, body left intact" do
      # Operator-supplied merge value that is not valid JSON must not crash the
      # transform (previously Jason.decode! raised into the catch-all rescue).
      request = %{body: ~s({"name": "John"})}

      rules = [
        %{
          request_transformations: [
            %{
              "type" => "body",
              "action" => "json_merge",
              "value" => ~s({"age": )
            }
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      decoded = Jason.decode!(result.body)
      assert decoded == %{"name" => "John"}
    end

    test "deep merges nested objects" do
      request = %{body: ~s({"user": {"name": "John", "settings": {"theme": "dark"}}})}

      rules = [
        %{
          request_transformations: [
            %{
              "type" => "body",
              "action" => "json_merge",
              "value" => %{"user" => %{"settings" => %{"notifications" => true}}}
            }
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      decoded = Jason.decode!(result.body)
      assert decoded["user"]["name"] == "John"
      assert decoded["user"]["settings"]["theme"] == "dark"
      assert decoded["user"]["settings"]["notifications"] == true
    end

    test "overwrites with merge value on conflict" do
      request = %{body: ~s({"name": "John", "age": 25})}

      rules = [
        %{
          request_transformations: [
            %{
              "type" => "body",
              "action" => "json_merge",
              "value" => %{"age" => 30}
            }
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      decoded = Jason.decode!(result.body)
      assert decoded["name"] == "John"
      assert decoded["age"] == 30
    end
  end

  describe "response body transformations" do
    test "applies body transformation to response" do
      response = %{
        status: 200,
        headers: %{"Content-Type" => "application/json"},
        body: ~s({"status": "ok"})
      }

      rules = [
        %{
          response_transformations: [
            %{
              "type" => "body",
              "action" => "json_set",
              "field" => "processed_by",
              "value" => "proxy"
            }
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_response_transformations(response, rules)
      decoded = Jason.decode!(result.body)
      assert decoded["status"] == "ok"
      assert decoded["processed_by"] == "proxy"
    end

    test "removes sensitive fields from response" do
      response = %{
        status: 200,
        body: ~s({"data": "public", "internal_id": "secret123"})
      }

      rules = [
        %{
          response_transformations: [
            %{"type" => "body", "action" => "json_remove", "field" => "internal_id"}
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_response_transformations(response, rules)
      decoded = Jason.decode!(result.body)
      assert decoded["data"] == "public"
      refute Map.has_key?(decoded, "internal_id")
    end
  end

  describe "multiple body transformations" do
    test "applies multiple transformations in sequence" do
      request = %{body: ~s({"name": "John", "password": "secret"})}

      rules = [
        %{
          request_transformations: [
            # First, remove password
            %{"type" => "body", "action" => "json_remove", "field" => "password"},
            # Then add a timestamp
            %{"type" => "body", "action" => "json_set", "field" => "processed", "value" => true}
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      decoded = Jason.decode!(result.body)
      assert decoded["name"] == "John"
      refute Map.has_key?(decoded, "password")
      assert decoded["processed"] == true
    end
  end

  describe "body transformation with atom keys" do
    test "supports atom keys in transformation config" do
      request = %{body: "original"}

      rules = [
        %{
          request_transformations: [
            %{type: "body", action: "replace", value: "replaced"}
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      assert result.body == "replaced"
    end
  end

  describe "edge cases" do
    test "handles unknown action gracefully" do
      request = %{body: "original"}

      rules = [
        %{
          request_transformations: [
            %{"type" => "body", "action" => "unknown_action", "value" => "test"}
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      # Body should be unchanged for unknown action
      assert result.body == "original"
    end

    test "handles nil value gracefully" do
      request = %{body: "original"}

      rules = [
        %{
          request_transformations: [
            %{"type" => "body", "action" => "append"}
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      # Should append empty string when value is nil
      assert result.body == "original"
    end

    test "handles map body by converting to JSON string" do
      request = %{body: %{"key" => "value"}}

      rules = [
        %{
          request_transformations: [
            %{"type" => "body", "action" => "json_set", "field" => "added", "value" => true}
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      decoded = Jason.decode!(result.body)
      assert decoded["key"] == "value"
      assert decoded["added"] == true
    end
  end

  # XML Transformation Tests

  describe "xml_set transformation" do
    test "sets text content of an XML element" do
      request = %{body: "<root><name>John</name><age>25</age></root>"}

      rules = [
        %{
          request_transformations: [
            %{"type" => "body", "action" => "xml_set", "path" => "root/name", "value" => "Jane"}
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      assert result.body =~ "<name>Jane</name>"
    end

    test "sets nested element text" do
      request = %{body: "<root><user><name>John</name></user></root>"}

      rules = [
        %{
          request_transformations: [
            %{
              "type" => "body",
              "action" => "xml_set",
              "path" => "root/user/name",
              "value" => "Updated"
            }
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      assert result.body =~ "<name>Updated</name>"
    end

    test "handles non-XML body gracefully" do
      request = %{body: "not xml content"}

      rules = [
        %{
          request_transformations: [
            %{"type" => "body", "action" => "xml_set", "path" => "root/item", "value" => "test"}
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      assert result.body == "not xml content"
    end
  end

  describe "xml_remove transformation" do
    test "removes an XML element" do
      request = %{body: "<root><keep>value</keep><remove>secret</remove></root>"}

      rules = [
        %{
          request_transformations: [
            %{"type" => "body", "action" => "xml_remove", "path" => "root/remove"}
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      assert result.body =~ "<keep>value</keep>"
      refute result.body =~ "<remove>"
      refute result.body =~ "secret"
    end

    test "removes nested XML element" do
      request = %{body: "<root><user><name>John</name><password>secret</password></user></root>"}

      rules = [
        %{
          request_transformations: [
            %{"type" => "body", "action" => "xml_remove", "path" => "root/user/password"}
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      assert result.body =~ "<name>John</name>"
      refute result.body =~ "<password>"
      refute result.body =~ "secret"
    end
  end

  describe "xml_add_element transformation" do
    test "adds a new child element" do
      request = %{body: "<root><existing>value</existing></root>"}

      rules = [
        %{
          request_transformations: [
            %{
              "type" => "body",
              "action" => "xml_add_element",
              "path" => "root",
              "element" => "new_item",
              "value" => "added_value"
            }
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      assert result.body =~ "<existing>value</existing>"
      assert result.body =~ "<new_item>added_value</new_item>"
    end

    test "adds element to nested path" do
      request = %{body: "<root><container><item>1</item></container></root>"}

      rules = [
        %{
          request_transformations: [
            %{
              "type" => "body",
              "action" => "xml_add_element",
              "path" => "root/container",
              "element" => "item",
              "value" => "2"
            }
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      # Should have both items
      assert result.body =~ "<item>1</item>"
      assert result.body =~ "<item>2</item>"
    end

    test "adds empty element when value is nil" do
      request = %{body: "<root></root>"}

      rules = [
        %{
          request_transformations: [
            %{
              "type" => "body",
              "action" => "xml_add_element",
              "path" => "root",
              "element" => "empty_tag"
            }
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      assert result.body =~ "empty_tag"
    end
  end

  describe "xml_set_attribute transformation" do
    test "sets an attribute on an element" do
      request = %{body: "<root><item>value</item></root>"}

      rules = [
        %{
          request_transformations: [
            %{
              "type" => "body",
              "action" => "xml_set_attribute",
              "path" => "root/item",
              "attribute" => "id",
              "value" => "123"
            }
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      assert result.body =~ ~r/<item[^>]*id="123"/
    end

    test "updates existing attribute" do
      request = %{body: ~s(<root><item status="old">value</item></root>)}

      rules = [
        %{
          request_transformations: [
            %{
              "type" => "body",
              "action" => "xml_set_attribute",
              "path" => "root/item",
              "attribute" => "status",
              "value" => "new"
            }
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      assert result.body =~ ~r/status="new"/
      refute result.body =~ ~r/status="old"/
    end

    test "sets attribute on nested element" do
      request = %{body: "<root><container><target>value</target></container></root>"}

      rules = [
        %{
          request_transformations: [
            %{
              "type" => "body",
              "action" => "xml_set_attribute",
              "path" => "root/container/target",
              "attribute" => "class",
              "value" => "highlight"
            }
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      assert result.body =~ ~r/<target[^>]*class="highlight"/
    end
  end

  describe "xml response transformations" do
    test "applies XML transformation to response" do
      response = %{
        status: 200,
        headers: %{"Content-Type" => "application/xml"},
        body: "<response><status>ok</status></response>"
      }

      rules = [
        %{
          response_transformations: [
            %{
              "type" => "body",
              "action" => "xml_add_element",
              "path" => "response",
              "element" => "processed_by",
              "value" => "proxy"
            }
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_response_transformations(response, rules)
      assert result.body =~ "<status>ok</status>"
      assert result.body =~ "<processed_by>proxy</processed_by>"
    end

    test "removes sensitive XML elements from response" do
      response = %{
        status: 200,
        body: "<response><data>public</data><internal_token>secret123</internal_token></response>"
      }

      rules = [
        %{
          response_transformations: [
            %{"type" => "body", "action" => "xml_remove", "path" => "response/internal_token"}
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_response_transformations(response, rules)
      assert result.body =~ "<data>public</data>"
      refute result.body =~ "<internal_token>"
      refute result.body =~ "secret123"
    end
  end

  describe "multiple XML transformations" do
    test "applies multiple XML transformations in sequence" do
      request = %{
        body: "<request><user><name>John</name><secret>password</secret></user></request>"
      }

      rules = [
        %{
          request_transformations: [
            # Remove secret
            %{"type" => "body", "action" => "xml_remove", "path" => "request/user/secret"},
            # Add processed flag
            %{
              "type" => "body",
              "action" => "xml_add_element",
              "path" => "request/user",
              "element" => "processed",
              "value" => "true"
            },
            # Set attribute
            %{
              "type" => "body",
              "action" => "xml_set_attribute",
              "path" => "request",
              "attribute" => "version",
              "value" => "2.0"
            }
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      assert result.body =~ "<name>John</name>"
      refute result.body =~ "<secret>"
      refute result.body =~ "password"
      assert result.body =~ "<processed>true</processed>"
      assert result.body =~ ~r/version="2.0"/
    end
  end

  describe "XML with declaration" do
    test "handles XML with declaration" do
      request = %{body: ~s(<?xml version="1.0" encoding="UTF-8"?><root><item>value</item></root>)}

      rules = [
        %{
          request_transformations: [
            %{
              "type" => "body",
              "action" => "xml_set",
              "path" => "root/item",
              "value" => "updated"
            }
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      assert result.body =~ "<item>updated</item>"
    end
  end
end
