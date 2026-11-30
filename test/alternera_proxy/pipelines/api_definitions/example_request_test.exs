defmodule AlterneraProxy.Pipelines.ApiDefinitions.ExampleRequestTest do
  @moduledoc """
  The request an example sends for Try (`ApiDefinitions.ExampleRequest`)
  and whether its values fit the operation's schemas
  (`ApiDefinitions.ExampleFit`).
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.ApiDefinitions.Compile
  alias AlterneraProxy.Pipelines.ApiDefinitions.ExampleFit
  alias AlterneraProxy.Pipelines.ApiDefinitions.ExampleRequest

  @document %{
    "openapi" => "3.1.0",
    "info" => %{"title" => "Orders", "version" => "1"},
    "paths" => %{
      "/orders/{id}" => %{
        "parameters" => [
          %{"name" => "id", "in" => "path", "required" => true, "schema" => %{"type" => "string"}}
        ],
        "get" => %{
          "parameters" => [
            %{
              "name" => "limit",
              "in" => "query",
              "required" => true,
              "schema" => %{"type" => "integer", "default" => 10}
            },
            %{"name" => "tag", "in" => "query", "schema" => %{"type" => "array"}},
            %{"name" => "X-Trace", "in" => "header", "schema" => %{"type" => "string"}},
            %{"name" => "session", "in" => "cookie", "schema" => %{"type" => "string"}}
          ],
          "responses" => %{
            "200" => %{
              "description" => "An order",
              "content" => %{
                "application/json" => %{
                  "schema" => %{"type" => "object", "required" => ["id"]}
                }
              }
            },
            "4XX" => %{
              "description" => "Refused",
              "content" => %{"application/json" => %{"schema" => %{"type" => "object"}}}
            }
          }
        },
        "put" => %{
          "parameters" => [
            %{"name" => "mode", "in" => "query", "required" => true, "style" => "deepObject"}
          ],
          "requestBody" => %{
            "content" => %{
              "application/json" => %{"schema" => %{"type" => "object", "required" => ["sku"]}},
              "text/plain" => %{"schema" => %{"type" => "string"}}
            }
          },
          "responses" => %{"204" => %{"description" => "Saved"}}
        }
      }
    }
  }

  defp build(operation, body, opts \\ [host: "api.example.com", base_path: "/v1"]),
    do: ExampleRequest.build(@document, %{operation: operation, body: body}, opts)

  describe "build/3" do
    test "fills in the path, query, headers and cookies; a required parameter falls back" do
      body = %{
        "request" => %{
          "path" => %{"id" => "o 1/2"},
          "query" => %{"tag" => ["a", "b"]},
          "headers" => %{"x-trace" => "t-1"},
          "cookies" => %{"session" => "s1"}
        }
      }

      assert {:ok, request} = build("GET /orders/{id}", body)
      assert request.method == "GET"
      assert request.url == "https://api.example.com/v1/orders/o%201%2F2?limit=10&tag=a&tag=b"
      assert request.headers == %{"X-Trace" => "t-1", "Cookie" => "session=s1"}
      assert request.body == nil
      assert request.gaps == []
    end

    test "a GET with nothing to send is its path, a missing host is <host>" do
      assert {:ok, request} = build("GET /orders/{id}", %{}, host: nil)
      assert request.url == "https://<host>/orders/{id}?limit=10"
      assert request.gaps == ["path parameter id has no value"]
    end

    test "an empty path value (a skeleton's blank) or null is a gap, not an empty segment" do
      for value <- ["", nil] do
        body = %{"request" => %{"path" => %{"id" => value}}}
        assert {:ok, request} = build("GET /orders/{id}", body)
        assert request.url == "https://api.example.com/v1/orders/{id}?limit=10"
        assert request.gaps == ["path parameter id is empty"]
      end
    end

    test "a serializedValue goes in as sent, not encoded again" do
      body = %{
        "request" => %{
          "path" => %{"id" => %{"serializedValue" => "a%20b"}},
          "query" => %{"tag" => %{"serializedValue" => "x%2Fy"}}
        }
      }

      assert {:ok, request} = build("GET /orders/{id}", body)
      assert request.url == "https://api.example.com/v1/orders/a%20b?limit=10&tag=x%2Fy"

      # Only a non-ASCII byte is encoded.
      body = put_in(body, ["request", "path", "id"], %{"serializedValue" => "ö%41"})
      assert {:ok, request} = build("GET /orders/{id}", body)
      assert request.url =~ "/orders/%C3%B6%41?"
    end

    test "a value as sent that holds {name} is not filled in again" do
      # `other` is no parameter of the operation, given as an extra value.
      body = %{
        "request" => %{
          "path" => %{"id" => %{"serializedValue" => "{other}"}, "other" => "z"}
        }
      }

      assert {:ok, request} = build("GET /orders/{id}", body)
      assert request.url == "https://api.example.com/v1/orders/{other}?limit=10"
    end

    test "a header name that is not a token, and a dot segment, are gaps" do
      body = %{
        "request" => %{
          "path" => %{"id" => ".."},
          "headers" => %{"X: a\r\nHost: b" => "1", "X-Ok" => "2"}
        }
      }

      assert {:ok, request} = build("GET /orders/{id}", body)
      assert request.url == "https://api.example.com/v1/orders/{id}?limit=10"
      assert request.headers == %{"X-Ok" => "2"}

      assert request.gaps == [
               "path parameter id is ..",
               "header \"X: a\\r\\nHost: b\" is not a header name " <>
                 "(letters, digits and !#$%&'*+-.^_`|~)"
             ]
    end

    test "a path or query value as sent with a line break is a gap, not part of the URL" do
      body = %{
        "request" => %{
          "path" => %{"id" => %{"serializedValue" => "a\r\nb"}},
          "query" => %{"tag" => %{"serializedValue" => "x\ty"}}
        }
      }

      assert {:ok, request} = build("GET /orders/{id}", body)
      assert request.url == "https://api.example.com/v1/orders/{id}?limit=10"

      assert request.gaps == [
               "path parameter id holds a control character, which a URL cannot carry",
               "query parameter tag holds a control character, which a URL cannot carry"
             ]
    end

    test "a media type with a line break is no Content-Type, and a gap" do
      body = %{
        "request" => %{
          "path" => %{"id" => "1"},
          "query" => %{"mode" => "x"},
          "body" => %{"mediaType" => "text/plain\r\nX-Injected: 1", "value" => "hi"}
        }
      }

      assert {:ok, request} = build("PUT /orders/{id}", body)
      refute Map.has_key?(request.headers, "Content-Type")

      assert ("the request body's media type holds a control character, " <>
                "which a header cannot carry") in request.gaps

      body = put_in(body, ["request", "body", "mediaType"], 42)
      assert {:ok, request} = build("PUT /orders/{id}", body)
      refute Map.has_key?(request.headers, "Content-Type")
      assert "the request body's media type is not text" in request.gaps
    end

    test "a declared parameter with no name is left out" do
      document =
        update_in(@document, ["paths", "/orders/{id}", "get", "parameters"], fn parameters ->
          parameters ++
            [%{"in" => "header", "required" => true, "schema" => %{"type" => "string"}}]
        end)

      body = %{"request" => %{"path" => %{"id" => "o-1"}, "headers" => %{"X-Trace" => "t"}}}
      example = %{operation: "GET /orders/{id}", body: body}

      assert {:ok, request} =
               ExampleRequest.build(document, example, host: "api.example.com", base_path: "/v1")

      assert request.headers["X-Trace"] == "t"
      assert request.gaps == []
    end

    test "a path value as sent stays one segment" do
      for raw <- ["../x", "a?b", "a#b", "a b"] do
        body = %{"request" => %{"path" => %{"id" => %{"serializedValue" => raw}}}}
        assert {:ok, request} = build("GET /orders/{id}", body)
        assert request.url == "https://api.example.com/v1/orders/{id}?limit=10"

        assert request.gaps == [
                 "path parameter id holds /, ?, # or a space, which would end its path segment"
               ]
      end
    end

    test "a path value as sent that decodes to a dot segment is a gap" do
      for raw <- ["%2e%2e", "..%2F", "%2E", "a%2F..%2Fb"] do
        body = %{"request" => %{"path" => %{"id" => %{"serializedValue" => raw}}}}
        assert {:ok, request} = build("GET /orders/{id}", body)
        assert request.url == "https://api.example.com/v1/orders/{id}?limit=10"

        assert request.gaps == [
                 "path parameter id decodes to a . or .. segment, which would move up the path"
               ]
      end

      for raw <- ["a%2Fb", "50%", "%zz"] do
        body = %{"request" => %{"path" => %{"id" => %{"serializedValue" => raw}}}}
        assert {:ok, request} = build("GET /orders/{id}", body)
        assert request.url == "https://api.example.com/v1/orders/#{raw}?limit=10"
        assert request.gaps == []
      end
    end

    test "a query value as sent with # or a space is a gap" do
      for raw <- ["a#b", "a b"] do
        body = %{
          "request" => %{
            "path" => %{"id" => "1"},
            "query" => %{"tag" => %{"serializedValue" => raw}}
          }
        }

        assert {:ok, request} = build("GET /orders/{id}", body)
        assert request.url == "https://api.example.com/v1/orders/1?limit=10"

        assert request.gaps == [
                 "query parameter tag holds # or a space, which would end the query"
               ]
      end
    end

    test "a cookie value as sent with ; is a gap" do
      body = %{
        "request" => %{
          "path" => %{"id" => "1"},
          "cookies" => %{"session" => %{"serializedValue" => "s1; admin=1"}}
        }
      }

      assert {:ok, request} = build("GET /orders/{id}", body)
      refute Map.has_key?(request.headers, "Cookie")

      assert request.gaps == [
               "cookie parameter session holds ;, which would start another cookie"
             ]
    end

    test "an object written short is an object, not a missing value" do
      body = %{"request" => %{"path" => %{"id" => %{"a" => 1, "b" => "x y"}}}}
      assert {:ok, request} = build("GET /orders/{id}", body)
      assert request.gaps == []
      assert request.url == "https://api.example.com/v1/orders/a%2C1%2Cb%2Cx%20y?limit=10"
    end

    test "an object inside an object is a gap" do
      body = %{"request" => %{"path" => %{"id" => %{"a" => %{"b" => 1}}}}}
      assert {:ok, request} = build("GET /orders/{id}", body)
      assert request.gaps == ["path parameter id holds an object in a, which Try does not write"]
    end

    test "a header is sent once whatever its case; Try's own Content-Type wins" do
      body = %{
        "request" => %{
          "path" => %{"id" => "1"},
          "query" => %{"mode" => "x"},
          "headers" => %{"content-type" => "text/html", "X-A" => "1", "x-a" => "2"},
          "body" => %{"mediaType" => "text/plain", "value" => "hi"}
        }
      }

      assert {:ok, request} = build("PUT /orders/{id}", body)
      assert request.headers == %{"Content-Type" => "text/plain", "X-A" => "1"}
      assert "header x-a is given twice (names do not differ by case)" in request.gaps
    end

    test "cookies join with '; ', and an & in a cookie as sent stays" do
      body = %{
        "request" => %{
          "path" => %{"id" => "1"},
          "cookies" => %{"session" => %{"serializedValue" => "a=1&b=2"}, "theme" => "dark"}
        }
      }

      assert {:ok, request} =
               ExampleRequest.build(
                 put_in(
                   @document,
                   ["paths", "/orders/{id}", "get", "parameters"],
                   @document["paths"]["/orders/{id}"]["get"]["parameters"] ++
                     [%{"name" => "theme", "in" => "cookie"}]
                 ),
                 %{operation: "GET /orders/{id}", body: body},
                 host: "api.example.com"
               )

      assert request.headers["Cookie"] == "session=a=1&b=2; theme=dark"
    end

    test "a header or a cookie as sent with a line break is a gap, not a header" do
      body = %{
        "request" => %{
          "path" => %{"id" => "1"},
          "headers" => %{"X-Trace" => "a\r\nX-Injected: 1"},
          "cookies" => %{"session" => %{"serializedValue" => "s\n1"}}
        }
      }

      assert {:ok, request} = build("GET /orders/{id}", body)
      refute Map.has_key?(request.headers, "X-Trace")
      refute Map.has_key?(request.headers, "Cookie")

      assert request.gaps == [
               "header X-Trace holds a control character, which a header cannot carry",
               "cookie parameter session holds a control character, which a header cannot carry"
             ]
    end

    test "a JSON body is encoded, its media type the Content-Type; text goes as it is" do
      json = %{
        "request" => %{"body" => %{"mediaType" => "application/json", "value" => %{"sku" => "a"}}}
      }

      assert {:ok, request} =
               build(
                 "PUT /orders/{id}",
                 json
                 |> put_in(["request", "path"], %{"id" => "1"})
                 |> put_in(["request", "query"], %{"mode" => "x"})
               )

      assert Jason.decode!(request.body) == %{"sku" => "a"}
      assert request.headers["Content-Type"] == "application/json"

      assert ["query parameter mode has style deepObject, which Try does not write"] =
               request.gaps

      text = %{"request" => %{"body" => %{"mediaType" => "text/plain", "value" => "hi"}}}
      assert {:ok, %{body: "hi"}} = build("PUT /orders/{id}", text)
    end

    test "an external value, or a structured value under a non-JSON type, is a gap" do
      external = %{
        "request" => %{
          "body" => %{"mediaType" => "application/json", "externalValue" => "https://x"}
        }
      }

      assert {:ok, %{body: nil, gaps: gaps}} = build("PUT /orders/{id}", external)
      assert Enum.any?(gaps, &(&1 =~ "external value"))

      structured = %{
        "request" => %{"body" => %{"mediaType" => "text/plain", "value" => %{"a" => 1}}}
      }

      assert {:ok, %{body: nil, gaps: gaps}} = build("PUT /orders/{id}", structured)
      assert Enum.any?(gaps, &(&1 =~ "not JSON"))
    end

    test "an operation the document lacks" do
      assert {:error, :no_operation} = build("DELETE /orders/{id}", %{})
    end
  end

  describe "ExampleFit.check/2" do
    setup do
      {:ok, compiled} =
        Compile.compile(
          %{name: "Orders", revision: 1, base_path: nil, document: @document},
          fn _name -> :error end
        )

      {:ok, compiled: compiled}
    end

    test "a value that fits has no misfits", %{compiled: compiled} do
      example = %{
        operation: "GET /orders/{id}",
        body: %{
          "request" => %{"query" => %{"limit" => 5}},
          "responses" => [
            %{"status" => "200", "mediaType" => "application/json", "value" => %{"id" => "o-1"}}
          ]
        }
      }

      assert ExampleFit.check(compiled, example) == []
    end

    test "names each value that does not fit, a status range included", %{compiled: compiled} do
      example = %{
        operation: "GET /orders/{id}",
        body: %{
          "request" => %{"query" => %{"limit" => "five"}},
          "responses" => [
            %{"status" => "200", "mediaType" => "application/json", "value" => %{}},
            %{"status" => "404", "mediaType" => "application/json", "value" => []}
          ]
        }
      }

      assert misfits = ExampleFit.check(compiled, example)

      assert Enum.map(misfits, & &1.at) == [
               "query parameter limit",
               "response 200 (application/json)",
               "response 404 (application/json)"
             ]
    end

    test "a range written 4xx matches as 4XX" do
      document =
        update_in(@document, ["paths", "/orders/{id}", "get", "responses"], fn responses ->
          responses |> Map.delete("4XX") |> Map.put("4xx", responses["4XX"])
        end)

      {:ok, compiled} =
        Compile.compile(
          %{name: "Orders", revision: 1, base_path: nil, document: document},
          fn _name -> :error end
        )

      example = %{
        operation: "GET /orders/{id}",
        body: %{
          "responses" => [%{"status" => "404", "mediaType" => "application/json", "value" => []}]
        }
      }

      assert [%{at: "response 404 (application/json)"}] = ExampleFit.check(compiled, example)
    end

    test "an empty status matches only a default response", %{compiled: compiled} do
      example = %{
        operation: "GET /orders/{id}",
        body: %{
          "responses" => [%{"status" => "", "mediaType" => "application/json", "value" => 1}]
        }
      }

      assert ExampleFit.check(compiled, example) == []
    end

    test "a query value written short as an object is checked as one", %{compiled: compiled} do
      example = %{
        operation: "GET /orders/{id}",
        body: %{"request" => %{"query" => %{"limit" => %{"n" => 5}}}}
      }

      assert [%{at: "query parameter limit"}] = ExampleFit.check(compiled, example)
    end

    test "a request body, and an operation the definition lacks", %{compiled: compiled} do
      put = %{
        operation: "PUT /orders/{id}",
        body: %{"request" => %{"body" => %{"mediaType" => "application/json", "value" => %{}}}}
      }

      assert [%{at: "the request body (application/json)"}] = ExampleFit.check(compiled, put)
      assert ExampleFit.check(compiled, %{put | operation: "DELETE /x"}) == []
    end
  end
end
