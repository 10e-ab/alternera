defmodule Alternera.Plugins.RewriteHeadTest do
  @moduledoc """
  What a Rewrite step does to the head of a request or a response: protocol,
  host, URL, path, query and header rewrites, each step run by the runner
  as a pipeline runs it (`Pipelines.Runner`), its writes applied there.
  """
  use ExUnit.Case, async: true

  alias Alternera.Pipelines.Runner

  # Each map's rewrites as one Rewrite step, the steps in turn in one
  # pipeline; a map with none adds no step.
  defp apply_request_rules(request, rules),
    do: run(request, rules, :request_transformations, "request")

  defp apply_response_rules(response, rules),
    do: run(response, rules, :response_transformations, "response")

  defp run(message, rules, key, direction) do
    steps =
      for rule <- rules, rewrites = Map.get(rule, key), rewrites not in [nil, []] do
        %{"plugin" => "rewrite", "settings" => %{"rewrites" => rewrites}}
      end

    section = if direction == "request", do: :on_receive, else: :on_send

    pipeline =
      Map.merge(%{id: "p", name: "r", tenant_id: nil}, Runner.prepare(%{section => steps}))

    %Runner.Result{status: :cont, message: message} =
      if direction == "request",
        do: Runner.run_request(pipeline, message),
        else: Runner.run_response([pipeline], message, Runner.exchange(%{headers: %{}}))

    # The runner's own bookkeeping is not the rewrite's.
    Map.delete(message, :pipeline_state)
  end

  describe "a request step" do
    test "applies no transformations when pipelines have none" do
      request = %{
        method: "GET",
        url: "http://example.com/test",
        host: "example.com",
        headers: %{"User-Agent" => "Test"}
      }

      pipelines = [
        %{request_transformations: nil},
        %{request_transformations: []}
      ]

      result = apply_request_rules(request, pipelines)
      assert result == request
    end

    test "applies protocol rewrite transformation" do
      request = %{
        url: "http://example.com/test",
        host: "example.com"
      }

      pipelines = [
        %{
          request_transformations: [
            %{"type" => "protocol", "target_protocol" => "https"}
          ]
        }
      ]

      result = apply_request_rules(request, pipelines)
      assert result.url == "https://example.com/test"
    end

    test "applies host rewrite transformation" do
      request = %{
        url: "http://api.example.com/test",
        host: "api.example.com",
        headers: %{"Host" => "api.example.com"}
      }

      pipelines = [
        %{
          request_transformations: [
            %{"type" => "rewrite_host", "target_host" => "backend.internal"}
          ]
        }
      ]

      result = apply_request_rules(request, pipelines)
      assert result.url == "http://backend.internal/test"
      assert result.host == "backend.internal"
      assert result.headers["Host"] == "backend.internal"
    end

    test "a URL rewrite takes scheme, host, port, path and query from the target" do
      request = %{
        url: "http://api.example.com:80/orders?page=2",
        scheme: "http",
        host: "api.example.com",
        port: 80,
        path: "/orders",
        query_string: "page=2",
        headers: %{"host" => "api.example.com", "accept" => "*/*"}
      }

      rewrite = %{
        "type" => "rewrite_url",
        "target_url" => "https://staging.example.com:8443/v2/orders?x=1"
      }

      result =
        apply_request_rules(request, [
          %{request_transformations: [rewrite]}
        ])

      assert result.url == "https://staging.example.com:8443/v2/orders?x=1"
      assert result.scheme == "https"
      assert result.port == 8443
      assert result.path == "/v2/orders"
      assert result.query_string == "x=1"
      # The client's lowercase `host` key is replaced in place, never doubled.
      assert result.headers == %{"host" => "staging.example.com:8443", "accept" => "*/*"}
    end

    test "a URL rewrite to the scheme's default port leaves the port out of Host" do
      request = %{url: "http://a.example/x", host: "a.example", headers: %{"Host" => "a.example"}}
      rewrite = %{"type" => "rewrite_url", "target_url" => "https://b.example"}

      result =
        apply_request_rules(request, [
          %{request_transformations: [rewrite]}
        ])

      assert result.url == "https://b.example/"
      assert result.path == "/"
      assert result.headers == %{"Host" => "b.example"}
    end

    test "host rewrite replaces the existing host header in place, preserving its case" do
      # Real inbound HTTP/1.1 requests carry a lowercase "host" header. The
      # rewrite must replace its VALUE without (a) leaving a duplicate key that
      # coalesces on the wire into `Host: original, target` (RFC 7230 §3.2.2),
      # or (b) rewriting the header-name casing the client sent.
      request = %{
        url: "https://erp.local:443/test",
        host: "erp.local:443",
        headers: %{"host" => "erp.local:443"}
      }

      pipelines = [
        %{
          request_transformations: [
            %{"type" => "rewrite_host", "target_host" => "localhost:8110"}
          ]
        }
      ]

      result = apply_request_rules(request, pipelines)

      host_keys =
        result.headers
        |> Map.keys()
        |> Enum.filter(&(String.downcase(to_string(&1)) == "host"))

      assert host_keys == ["host"],
             "expected exactly one Host header preserving original case, got #{inspect(host_keys)}"

      assert result.headers["host"] == "localhost:8110"
      assert result.host == "localhost"
      assert result.port == 8110
    end

    test "applies host rewrite with port" do
      request = %{
        url: "http://frontend.com:8080/test",
        host: "frontend.com:8080",
        headers: %{"Host" => "frontend.com:8080"}
      }

      pipelines = [
        %{
          request_transformations: [
            %{"type" => "rewrite_host", "target_host" => "backend.internal:9090"}
          ]
        }
      ]

      result = apply_request_rules(request, pipelines)
      assert result.url == "http://backend.internal:9090/test"
      assert result.host == "backend.internal"
      assert result.port == 9090
      assert result.headers["Host"] == "backend.internal:9090"
    end

    test "applies path transformation with rewrite" do
      request = %{
        url: "http://example.com/old/path",
        path: "/old/path"
      }

      pipelines = [
        %{
          request_transformations: [
            %{"type" => "path", "action" => "rewrite", "value" => "/new/path"}
          ]
        }
      ]

      result = apply_request_rules(request, pipelines)
      assert result.url == "http://example.com/new/path"
      assert result.path == "/new/path"
    end

    test "applies path transformation with prefix" do
      request = %{
        url: "http://example.com/users",
        path: "/users"
      }

      pipelines = [
        %{
          request_transformations: [
            %{"type" => "path", "action" => "prefix", "value" => "/api/v2"}
          ]
        }
      ]

      result = apply_request_rules(request, pipelines)
      assert result.url == "http://example.com/api/v2/users"
      assert result.path == "/api/v2/users"
    end

    # F10: a prefix that confines clients to a subtree of the upstream is
    # not escaped with a dot segment, written or percent-encoded.
    test "a path rewrite that leaves a dot segment fails the step" do
      for {rewrite, path} <- [
            {%{"type" => "path", "action" => "prefix", "value" => "/customers/acme"},
             "/../globex/invoices"},
            {%{"type" => "path", "action" => "prefix", "value" => "/customers/acme"},
             "/%2e%2e/globex/invoices"},
            {%{"type" => "path", "action" => "prefix", "value" => "/customers/acme"}, "/./x"},
            {%{"type" => "path", "action" => "prefix", "value" => "/customers/acme"},
             "/..%2F..%2Fglobex/x"},
            {%{"type" => "path", "action" => "prefix", "value" => "/customers/acme"},
             "/..;/globex/x"},
            {%{"type" => "path", "action" => "prefix", "value" => "/customers/acme"},
             "/%2e%2e;jsessionid=1/globex/x"},
            {%{"type" => "path", "action" => "strip_prefix", "value" => "/api"}, "/api/../x"},
            {%{"type" => "path", "action" => "rewrite", "value" => "/a/../b"}, "/x"},
            {%{"type" => "rewrite", "new_path" => "/a/%2E/b"}, "/x"}
          ] do
        pipeline =
          Map.merge(
            %{id: "p", name: "r", tenant_id: nil},
            Runner.prepare(%{
              on_receive: [%{"plugin" => "rewrite", "settings" => %{"rewrites" => [rewrite]}}]
            })
          )

        request = %{url: "http://example.com" <> path, path: path}
        result = Runner.run_request(pipeline, request)

        refute match?(%Runner.Result{status: :cont}, result), inspect({rewrite, path})
        assert inspect(result) =~ "write_refused"
        assert inspect(result) =~ "dot segment"
      end

      # A dot inside a segment is no dot segment.
      result =
        apply_request_rules(%{url: "http://example.com/v1.2/..x", path: "/v1.2/..x"}, [
          %{
            request_transformations: [
              %{"type" => "path", "action" => "prefix", "value" => "/customers/acme"}
            ]
          }
        ])

      assert result.path == "/customers/acme/v1.2/..x"
    end

    test "applies path transformation with strip prefix" do
      request = %{
        url: "http://example.com/api/v1/users",
        path: "/api/v1/users"
      }

      pipelines = [
        %{
          request_transformations: [
            %{"type" => "path", "action" => "strip_prefix", "value" => "/api/v1"}
          ]
        }
      ]

      result = apply_request_rules(request, pipelines)
      assert result.url == "http://example.com/users"
      assert result.path == "/users"
    end

    test "applies header add transformation" do
      request = %{
        headers: %{"Content-Type" => "application/json"}
      }

      pipelines = [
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

      result = apply_request_rules(request, pipelines)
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

      pipelines = [
        %{
          request_transformations: [
            %{
              "type" => "headers",
              "remove" => ["Authorization", "X-Debug"]
            }
          ]
        }
      ]

      result = apply_request_rules(request, pipelines)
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

      pipelines = [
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

      result = apply_request_rules(request, pipelines)
      assert result.url == "https://backend.internal/new/path"
      assert result.host == "backend.internal"
      assert result.path == "/new/path"
      assert result.headers["Host"] == "backend.internal"
      assert result.headers["X-Forwarded-For"] == "original"
    end

    # A step left with nothing usable cannot be prepared: it fails closed
    # (`step_unavailable`) rather than crash or pass the request on as if
    # it had run.
    test "a step of invalid transformation types fails without changing the request" do
      request = %{
        url: "http://example.com/test",
        headers: %{}
      }

      steps = [
        %{
          "plugin" => "rewrite",
          "settings" => %{"rewrites" => [%{"type" => "invalid_type", "value" => "test"}]}
        }
      ]

      pipeline =
        Map.merge(%{id: "p", name: "r", tenant_id: nil}, Runner.prepare(%{on_receive: steps}))

      ExUnit.CaptureLog.capture_log(fn ->
        assert %Runner.Result{
                 status: :error,
                 error: %{type: "step_unavailable"},
                 message: message
               } =
                 Runner.run_request(pipeline, request)

        assert Map.delete(message, :pipeline_state) == request
      end)
    end
  end

  describe "a response step" do
    test "applies no transformations when pipelines have none" do
      response = %{
        status: 200,
        headers: %{"Content-Type" => "application/json"},
        body: "test"
      }

      pipelines = [
        %{response_transformations: nil},
        %{response_transformations: []}
      ]

      result = apply_response_rules(response, pipelines)
      assert result == response
    end

    test "applies response header add transformation" do
      response = %{
        headers: %{"Content-Type" => "application/json"}
      }

      pipelines = [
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

      result = apply_response_rules(response, pipelines)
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

      pipelines = [
        %{
          response_transformations: [
            %{
              "type" => "headers",
              "remove" => ["Server", "X-Powered-By"]
            }
          ]
        }
      ]

      result = apply_response_rules(response, pipelines)
      refute Map.has_key?(result.headers, "Server")
      refute Map.has_key?(result.headers, "X-Powered-By")
      assert result.headers["Content-Type"] == "text/html"
    end

    test "applies multiple response transformations from multiple pipelines" do
      response = %{
        headers: %{
          "Content-Type" => "application/json",
          "Server" => "backend-server"
        }
      }

      pipelines = [
        %{
          response_transformations: [
            %{"type" => "headers", "remove" => ["Server"]},
            %{"type" => "headers", "add" => %{"X-Pipeline-1" => "applied"}}
          ]
        },
        %{
          response_transformations: [
            %{"type" => "headers", "add" => %{"X-Pipeline-2" => "also-applied"}}
          ]
        }
      ]

      result = apply_response_rules(response, pipelines)
      refute Map.has_key?(result.headers, "Server")
      assert result.headers["X-Pipeline-1"] == "applied"
      assert result.headers["X-Pipeline-2"] == "also-applied"
      assert result.headers["Content-Type"] == "application/json"
    end

    test "handles missing response fields gracefully" do
      response = %{}

      pipelines = [
        %{
          response_transformations: [
            %{"type" => "headers", "add" => %{"X-Test" => "value"}}
          ]
        }
      ]

      result = apply_response_rules(response, pipelines)
      assert result.headers["X-Test"] == "value"
    end
  end
end
