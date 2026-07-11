defmodule ReactiveProxy.RoutingRules.TransformerTest do
  @moduledoc """
  Unit tests for the RoutingRuleTransformer module.
  Tests request and response transformations.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Proxy.RoutingRuleTransformer

  describe "apply_request_transformations/2" do
    test "applies no transformations when rules have none" do
      request = %{
        method: "GET",
        url: "http://example.com/test",
        host: "example.com",
        headers: %{"User-Agent" => "Test"}
      }

      rules = [
        %{request_transformations: nil},
        %{request_transformations: []}
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      assert result == request
    end

    test "applies protocol rewrite transformation" do
      request = %{
        url: "http://example.com/test",
        host: "example.com"
      }

      rules = [
        %{
          request_transformations: [
            %{"type" => "protocol", "target_protocol" => "https"}
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      assert result.url == "https://example.com/test"
    end

    test "applies host rewrite transformation" do
      request = %{
        url: "http://api.example.com/test",
        host: "api.example.com",
        headers: %{"Host" => "api.example.com"}
      }

      rules = [
        %{
          request_transformations: [
            %{"type" => "rewrite_host", "target_host" => "backend.internal"}
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      assert result.url == "http://backend.internal/test"
      assert result.host == "backend.internal"
      assert result.headers["Host"] == "backend.internal"
    end

    test "host rewrite replaces the existing host header in place, preserving its case" do
      # Real inbound HTTP/1.1 requests carry a lowercase "host" header. The
      # rewrite must replace its VALUE without (a) leaving a duplicate key that
      # coalesces on the wire into `Host: original, target` (RFC 7230 §3.2.2),
      # or (b) rewriting the header-name casing the client sent.
      request = %{
        url: "https://mule.local:443/test",
        host: "mule.local:443",
        headers: %{"host" => "mule.local:443"}
      }

      rules = [
        %{
          request_transformations: [
            %{"type" => "rewrite_host", "target_host" => "localhost:8110"}
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)

      host_keys =
        result.headers
        |> Map.keys()
        |> Enum.filter(&(String.downcase(to_string(&1)) == "host"))

      assert host_keys == ["host"],
             "expected exactly one Host header preserving original case, got #{inspect(host_keys)}"

      assert result.headers["host"] == "localhost:8110"
      assert result.host == "localhost:8110"
    end

    test "applies host rewrite with port" do
      request = %{
        url: "http://frontend.com:8080/test",
        host: "frontend.com:8080",
        headers: %{"Host" => "frontend.com:8080"}
      }

      rules = [
        %{
          request_transformations: [
            %{"type" => "rewrite_host", "target_host" => "backend.internal:9090"}
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      assert result.url == "http://backend.internal:9090/test"
      assert result.host == "backend.internal:9090"
      assert result.headers["Host"] == "backend.internal:9090"
    end

    test "applies path transformation with rewrite" do
      request = %{
        url: "http://example.com/old/path",
        path: "/old/path"
      }

      rules = [
        %{
          request_transformations: [
            %{"type" => "path", "action" => "rewrite", "value" => "/new/path"}
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      assert result.url == "http://example.com/new/path"
      assert result.path == "/new/path"
    end

    test "applies path transformation with prefix" do
      request = %{
        url: "http://example.com/users",
        path: "/users"
      }

      rules = [
        %{
          request_transformations: [
            %{"type" => "path", "action" => "prefix", "value" => "/api/v2"}
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      assert result.url == "http://example.com/api/v2/users"
      assert result.path == "/api/v2/users"
    end

    test "applies path transformation with strip prefix" do
      request = %{
        url: "http://example.com/api/v1/users",
        path: "/api/v1/users"
      }

      rules = [
        %{
          request_transformations: [
            %{"type" => "path", "action" => "strip_prefix", "value" => "/api/v1"}
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      assert result.url == "http://example.com/users"
      assert result.path == "/users"
    end

    test "applies header add transformation" do
      request = %{
        headers: %{"Content-Type" => "application/json"}
      }

      rules = [
        %{
          request_transformations: [
            %{
              "type" => "headers",
              "add" => %{
                "X-Custom-Header" => "custom-value",
                "X-Request-Id" => "123"
              }
            }
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      assert result.headers["X-Custom-Header"] == "custom-value"
      assert result.headers["X-Request-Id"] == "123"
      assert result.headers["Content-Type"] == "application/json"
    end

    test "applies header remove transformation" do
      request = %{
        headers: %{
          "Authorization" => "Bearer token",
          "X-Debug" => "true",
          "Content-Type" => "application/json"
        }
      }

      rules = [
        %{
          request_transformations: [
            %{
              "type" => "headers",
              "remove" => ["Authorization", "X-Debug"]
            }
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      refute Map.has_key?(result.headers, "Authorization")
      refute Map.has_key?(result.headers, "X-Debug")
      assert result.headers["Content-Type"] == "application/json"
    end

    test "applies multiple transformations in order" do
      request = %{
        url: "http://frontend.com/old/path",
        host: "frontend.com",
        path: "/old/path",
        headers: %{"Host" => "frontend.com"}
      }

      rules = [
        %{
          request_transformations: [
            %{"type" => "rewrite_host", "target_host" => "backend.internal"},
            %{"type" => "protocol", "target_protocol" => "https"},
            %{"type" => "path", "action" => "rewrite", "value" => "/new/path"},
            %{
              "type" => "headers",
              "add" => %{"X-Forwarded-For" => "original"}
            }
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      assert result.url == "https://backend.internal/new/path"
      assert result.host == "backend.internal"
      assert result.path == "/new/path"
      assert result.headers["Host"] == "backend.internal"
      assert result.headers["X-Forwarded-For"] == "original"
    end

    test "handles invalid transformation types gracefully" do
      request = %{
        url: "http://example.com/test",
        headers: %{}
      }

      rules = [
        %{
          request_transformations: [
            %{"type" => "invalid_type", "value" => "test"}
          ]
        }
      ]

      # Should not crash, just skip invalid transformation
      result = RoutingRuleTransformer.apply_request_transformations(request, rules)
      assert result == request
    end
  end

  describe "apply_response_transformations/2" do
    test "applies no transformations when rules have none" do
      response = %{
        status: 200,
        headers: %{"Content-Type" => "application/json"},
        body: "test"
      }

      rules = [
        %{response_transformations: nil},
        %{response_transformations: []}
      ]

      result = RoutingRuleTransformer.apply_response_transformations(response, rules)
      assert result == response
    end

    test "applies response header add transformation" do
      response = %{
        headers: %{"Content-Type" => "application/json"}
      }

      rules = [
        %{
          response_transformations: [
            %{
              "type" => "headers",
              "add" => %{
                "X-Cache-Status" => "HIT",
                "X-Server" => "proxy"
              }
            }
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_response_transformations(response, rules)
      assert result.headers["X-Cache-Status"] == "HIT"
      assert result.headers["X-Server"] == "proxy"
      assert result.headers["Content-Type"] == "application/json"
    end

    test "applies response header remove transformation" do
      response = %{
        headers: %{
          "Server" => "nginx",
          "X-Powered-By" => "PHP",
          "Content-Type" => "text/html"
        }
      }

      rules = [
        %{
          response_transformations: [
            %{
              "type" => "headers",
              "remove" => ["Server", "X-Powered-By"]
            }
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_response_transformations(response, rules)
      refute Map.has_key?(result.headers, "Server")
      refute Map.has_key?(result.headers, "X-Powered-By")
      assert result.headers["Content-Type"] == "text/html"
    end

    test "applies multiple response transformations from multiple rules" do
      response = %{
        headers: %{
          "Content-Type" => "application/json",
          "Server" => "backend-server"
        }
      }

      rules = [
        %{
          response_transformations: [
            %{"type" => "headers", "remove" => ["Server"]},
            %{"type" => "headers", "add" => %{"X-Rule-1" => "applied"}}
          ]
        },
        %{
          response_transformations: [
            %{"type" => "headers", "add" => %{"X-Rule-2" => "also-applied"}}
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_response_transformations(response, rules)
      refute Map.has_key?(result.headers, "Server")
      assert result.headers["X-Rule-1"] == "applied"
      assert result.headers["X-Rule-2"] == "also-applied"
      assert result.headers["Content-Type"] == "application/json"
    end

    test "handles missing response fields gracefully" do
      response = %{}

      rules = [
        %{
          response_transformations: [
            %{"type" => "headers", "add" => %{"X-Test" => "value"}}
          ]
        }
      ]

      result = RoutingRuleTransformer.apply_response_transformations(response, rules)
      assert result.headers["X-Test"] == "value"
    end
  end
end
