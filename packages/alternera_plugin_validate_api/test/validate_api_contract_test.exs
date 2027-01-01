defmodule Alternera.Plugins.ValidateApiContractTest do
  @moduledoc """
  The Validate API definition step keeps the plugin contract, checked with
  the SDK's own kit and no proxy around
  (`cd packages/alternera_plugin_validate_api && mix test`). The proxy's
  suite runs the step through the runner, with the definition the host
  compiles.
  """
  use ExUnit.Case, async: true
  use Alternera.Plugin.Test.Contract

  alias Alternera.Plugin.Location
  alias Alternera.Plugin.Test, as: PluginTest
  alias Alternera.Plugins.ValidateApi
  alias Alternera.Plugins.ValidateApi.Check

  @order %{
    "$schema" => "https://json-schema.org/draft/2020-12/schema",
    "type" => "object",
    "required" => ["sku"],
    "properties" => %{"sku" => %{"type" => "string"}}
  }

  @definition %{
    "name" => "Orders",
    "revision" => 3,
    "base_path" => "/v1",
    "operations" => [
      %{
        "method" => "GET",
        "path" => "/orders/{id}",
        "parameters" => [
          %{
            "name" => "id",
            "in" => "path",
            "required" => true,
            "schema" => %{"type" => "integer"},
            "style" => "simple",
            "explode" => false
          },
          %{
            "name" => "expand",
            "in" => "query",
            "required" => false,
            "schema" => %{"type" => "array", "items" => %{"type" => "string", "enum" => ["lines"]}},
            "style" => "form",
            "explode" => true
          },
          %{
            "name" => "ids",
            "in" => "query",
            "schema" => %{"type" => "array", "items" => %{"type" => "integer"}},
            "style" => "spaceDelimited",
            "explode" => false
          },
          %{
            "name" => "tags",
            "in" => "query",
            "schema" => %{"type" => "array", "items" => %{"type" => "string", "enum" => ["a", "b"]}},
            "style" => "pipeDelimited",
            "explode" => false
          }
        ],
        "request_body" => nil,
        "responses" => %{
          "200" => %{"content" => %{"application/json" => @order}, "headers" => []},
          "4XX" => %{"content" => %{}, "headers" => []}
        }
      },
      %{
        "method" => "GET",
        "path" => "/orders/latest",
        "parameters" => [],
        "request_body" => nil,
        "responses" => %{}
      },
      %{
        "method" => "POST",
        "path" => "/orders",
        "parameters" => [
          %{
            "name" => "X-Request-Id",
            "in" => "header",
            "required" => true,
            "schema" => %{"type" => "string"},
            "style" => "simple",
            "explode" => false
          }
        ],
        "request_body" => %{"required" => true, "content" => %{"application/json" => @order}},
        "responses" => %{}
      },
      %{
        "method" => "GET",
        "path" => "/baskets",
        "parameters" => [
          %{
            "name" => "session",
            "in" => "cookie",
            "required" => true,
            "schema" => %{"type" => "string", "enum" => ["abc", "a b"]},
            "style" => "form",
            "explode" => true
          },
          %{
            "name" => "count",
            "in" => "cookie",
            "required" => false,
            "schema" => %{"type" => "integer"},
            "style" => "form",
            "explode" => true
          },
          %{
            "name" => "prefs",
            "in" => "cookie",
            "required" => false,
            "schema" => %{"type" => "object", "properties" => %{"dark" => %{"type" => "boolean"}}},
            "style" => "form",
            "explode" => true
          },
          %{
            "name" => "lines",
            "in" => "cookie",
            "required" => false,
            "schema" => %{"type" => "array", "items" => %{"type" => "integer"}},
            "style" => "form",
            "explode" => false
          }
        ],
        "request_body" => nil,
        "responses" => %{}
      },
      %{
        "method" => "GET",
        "path" => "/products",
        "parameters" => [
          %{
            "name" => "filter",
            "in" => "query",
            "required" => true,
            "schema" => %{
              "type" => "object",
              "properties" => %{
                "size" => %{"type" => "integer"},
                "tags" => %{"type" => "array", "items" => %{"type" => "string"}}
              },
              "additionalProperties" => %{"type" => "string", "enum" => ["red", "blue"]}
            },
            "style" => "deepObject",
            "explode" => true
          },
          %{
            "name" => "color",
            "in" => "query",
            "required" => false,
            "schema" => %{
              "$ref" => "#/$defs/rgb",
              "$defs" => %{
                "rgb" => %{
                  "type" => "object",
                  "properties" => %{"r" => %{"type" => "integer"}, "g" => %{"type" => "integer"}}
                }
              }
            },
            "style" => "form",
            "explode" => true
          },
          %{
            "name" => "point",
            "in" => "query",
            "required" => false,
            "schema" => %{
              "type" => "object",
              "properties" => %{"x" => %{"type" => "number"}, "y" => %{"type" => "number"}},
              "required" => ["x", "y"]
            },
            "style" => "form",
            "explode" => false
          },
          %{
            "name" => "range",
            "in" => "query",
            "required" => false,
            "schema" => %{
              "properties" => %{"min" => %{"type" => "integer"}},
              "additionalProperties" => false
            },
            "style" => "deepObject",
            "explode" => true
          },
          %{
            "name" => "extra",
            "in" => "query",
            "required" => true,
            "schema" => %{"type" => "object", "additionalProperties" => %{"type" => "string"}},
            "style" => "form",
            "explode" => true
          },
          %{
            "name" => "where",
            "in" => "query",
            "required" => false,
            "schema" => %{"type" => "object", "required" => ["sku"]},
            "style" => "form",
            "explode" => true,
            "content" => "application/json"
          },
          %{
            "name" => "X-Dims",
            "in" => "header",
            "required" => false,
            "schema" => %{"type" => "object", "properties" => %{"w" => %{"type" => "integer"}}},
            "style" => "simple",
            "explode" => true
          },
          %{
            "name" => "X-Box",
            "in" => "header",
            "required" => false,
            "schema" => %{"type" => "object", "properties" => %{"w" => %{"type" => "integer"}}},
            "style" => "simple",
            "explode" => false
          }
        ],
        "request_body" => nil,
        "responses" => %{
          "200" => %{
            "content" => %{},
            "headers" => [
              %{
                "name" => "X-Dims",
                "required" => true,
                "schema" => %{"type" => "object", "properties" => %{"w" => %{"type" => "integer"}}},
                "explode" => true
              }
            ]
          }
        }
      },
      %{
        "method" => "GET",
        "path" => "/tiles/{pos}",
        "parameters" => [
          %{
            "name" => "pos",
            "in" => "path",
            "required" => true,
            "schema" => %{
              "type" => "object",
              "properties" => %{"x" => %{"type" => "integer"}, "y" => %{"type" => "integer"}}
            },
            "style" => "simple",
            "explode" => false
          }
        ],
        "request_body" => nil,
        "responses" => %{}
      },
      %{
        "method" => "POST",
        "path" => "/notes",
        "parameters" => [],
        "request_body" => %{"required" => false, "content" => %{}},
        "responses" => %{}
      }
    ]
  }

  plugin_contract(ValidateApi,
    settings: [
      %{"direction" => "request", "api_definition" => @definition},
      %{"direction" => "response", "api_definition" => @definition, "on_invalid" => "continue"},
      %{"direction" => "request", "api_definition" => "Orders", "body" => false}
    ]
  )

  # `host` is what the host adds to the step's context (`unheld`,
  # `body_absent?`, for a body it did not hold).
  defp run(settings, request, extra \\ %{}, host \\ %{}) do
    opts = PluginTest.prepare!(ValidateApi, Map.put(settings, "api_definition", @definition))
    side = if settings["direction"] == "response", do: :response, else: :request
    phase = if Map.get(settings, "body", true), do: :"#{side}_body", else: side

    view =
      Location.empty_view()
      |> Map.put(:request, request)
      |> Map.merge(extra)

    body = if side == :request, do: view.request_body || "", else: view.response_body || ""
    context = PluginTest.context(%{view: view, phase: phase, side: side}) |> Map.merge(host)
    message = if phase in [:request_body, :response_body], do: body, else: Map.get(view, side)

    PluginTest.run(ValidateApi, phase, message, opts, context_with_signature(context, settings))
  end

  defp context_with_signature(context, settings) do
    step = PluginTest.step!(ValidateApi, Map.put(settings, "api_definition", @definition))
    Map.put(context, :adapter, step.adapter)
  end

  defp request(method, path, opts \\ []) do
    %{
      method: method,
      path: path,
      url: "http://api.test" <> path,
      query_string: Keyword.get(opts, :query),
      headers: Map.new(Keyword.get(opts, :headers, []))
    }
  end

  test "it is shown as Validate API definition, with its own id" do
    meta = ValidateApi.__plugin__()
    assert meta.id == "validate_api"
    assert meta.name == "Validate API definition"
  end

  test "a request the operation allows passes; a bad path parameter fails with 400" do
    settings = %{"direction" => "request", "body" => false}

    assert %{validated: true, operation: "GET /orders/{id}"} =
             summary(run(settings, request("GET", "/v1/orders/42", query: "expand=lines")))

    assert {:error, "validation", message, %{status: 400}} =
             run(settings, request("GET", "/v1/orders/abc"))

    assert message =~ "API definition Orders (GET /orders/{id}): path id:"
  end

  test "a query value the schema does not allow fails, a repeated one is an array" do
    settings = %{"direction" => "request", "body" => false}

    assert {:error, "validation", message, %{status: 400}} =
             run(settings, request("GET", "/v1/orders/1", query: "expand=lines&expand=nope"))

    assert message =~ "query expand[1]: is not one of the allowed values"
  end

  test "a query name and value are decoded as a form, an empty piece is none" do
    settings = %{"direction" => "request", "body" => false}

    assert %{validated: true} =
             summary(run(settings, request("GET", "/v1/orders/1", query: "ex%70and=li%6Ees&&")))

    assert {:error, "validation", message, _} =
             run(settings, request("GET", "/v1/orders/1", query: "expand=lines+x"))

    assert message =~ "query expand[0]:"
  end

  test "a delimited list splits at its separator as sent, encoded or not" do
    settings = %{"direction" => "request", "body" => false}

    for query <- ["ids=1%202+3&tags=a|b", "ids=1 2&tags=a%7Cb", "tags=a%7cb"] do
      assert %{validated: true} =
               summary(run(settings, request("GET", "/v1/orders/1", query: query))),
             query
    end

    assert {:error, "validation", message, _} =
             run(settings, request("GET", "/v1/orders/1", query: "ids=1%202x&tags=a%7Cc"))

    assert message =~ "query ids[1]:"
    assert message =~ "query tags[1]:"
  end

  test "a concrete path wins over a templated one" do
    settings = %{"direction" => "request", "body" => false}

    assert %{operation: "GET /orders/latest"} =
             summary(run(settings, request("GET", "/v1/orders/latest")))
  end

  describe "a path with several parameters in one segment" do
    test "gives each parameter the shortest text that lets the rest match" do
      assert found("/f/{a}-{b}", "/f/1-2-3") == %{"a" => "1", "b" => "2-3"}
      assert found("/f/{a}-{b}-{c}", "/f/1-2-3-4") == %{"a" => "1", "b" => "2", "c" => "3-4"}
      assert found("/f/{a}-{b}.json", "/f/1-2.json.json") == %{"a" => "1", "b" => "2.json"}
      assert found("/f/{a}{b}", "/f/123") == %{"a" => "1", "b" => "23"}
      assert found("/f/v{a}-{b}/{c}", "/f/v1-2/3") == %{"a" => "1", "b" => "2", "c" => "3"}

      # A parameter takes one character at least, so the first dash is its text.
      assert found("/f/{a}-{b}", "/f/--2") == %{"a" => "-", "b" => "2"}
    end

    test "refuses a path that leaves a parameter empty or crosses a segment" do
      for path <- ["/f/1", "/f/-2", "/f/1-", "/f/1/2-3", "/f/1-2/3", "/f/"] do
        assert {:error, 404, _message} = find("/f/{a}-{b}", path)
      end

      assert {:error, 404, _message} = find("/f/{a}-{b}.json", "/f/1-.json")
      assert {:error, 404, _message} = find("/f/{a}{b}", "/f/1")
    end

    # Trying every way to share the segment took 1 s at 512 bytes and grew
    # with the cube of the length; these take well under a millisecond.
    test "is refused in time that grows with the path, not with the ways to split it" do
      dashes = String.duplicate("-", 32_000)

      for {template, path} <- [
            {"/f/{a}-{b}-{c}", "/f/" <> dashes <> "/y"},
            {"/f/{a}-{b}-{c}/x", "/f/" <> dashes <> "/y"},
            {"/f/{a}-{b}-{c}.json", "/f/" <> dashes}
          ] do
        {:ok, definition} = prepare(template)
        check = Task.async(fn -> Check.find(definition, "GET", path) end)
        result = Task.yield(check, 2_000) || Task.shutdown(check, :brutal_kill)

        assert {:ok, {:error, 404, _message}} = result
      end
    end

    defp found(template, path) do
      assert {:ok, _operation, params} = find(template, path)
      params
    end

    defp find(template, path) do
      {:ok, definition} = prepare(template)
      Check.find(definition, "GET", path)
    end

    defp prepare(template),
      do: Check.prepare(%{"operations" => [%{"method" => "GET", "path" => template}]})
  end

  # Each repeat copied the values before it: 64 KB took 1.5 s and four times
  # the length sixteen times that.
  test "a query or cookie name sent many times is read in order and in time that grows with it" do
    parameter = fn place ->
      %{
        "name" => "a",
        "in" => place,
        "style" => "form",
        "explode" => true,
        "schema" => %{"type" => "array", "items" => %{"enum" => ["1"]}}
      }
    end

    {:ok, definition} =
      Check.prepare(%{
        "operations" => [
          %{
            "method" => "GET",
            "path" => "/f",
            "parameters" => [parameter.("query"), parameter.("cookie")]
          }
        ]
      })

    {:ok, operation, %{}} = Check.find(definition, "GET", "/f")

    read = fn query, cookie ->
      request = %{query: query, headers: %{"cookie" => cookie}, path_params: %{}, body: nil}
      checks = MapSet.new(["query", "cookies"])
      task = Task.async(fn -> Check.request_errors(operation, checks, request) end)
      Task.yield(task, 5_000) || Task.shutdown(task, :brutal_kill)
    end

    assert {:ok, errors} = read.("a=1&a=2&a=1", "a=1; a=1; a=2")
    assert [in_query, in_cookie] = Enum.map(errors, &inspect/1)
    assert in_query =~ "[1]"
    assert in_cookie =~ "[2]"

    assert {:ok, []} =
             read.(
               Enum.map_join(1..100_000, "&", fn _ -> "a=1" end),
               Enum.map_join(1..100_000, ";", fn _ -> "a=1" end)
             )
  end

  test "no path is 404, no method at the path is 405, outside the base path is 404" do
    settings = %{"direction" => "request", "body" => false}

    assert {:error, "validation", _, %{status: 404}} = run(settings, request("GET", "/v1/nope"))

    assert {:error, "validation", message, %{status: 405}} =
             run(settings, request("DELETE", "/v1/orders/1"))

    assert message =~ "no DELETE for /orders/{id}, only GET"
    assert {:error, "validation", _, %{status: 404}} = run(settings, request("GET", "/v2/orders/1"))
  end

  test "the request body and a required header are checked" do
    settings = %{"direction" => "request"}
    headers = [{"content-type", "application/json"}, {"x-request-id", "r1"}]

    assert %{validated: true} =
             summary(
               run(settings, request("POST", "/v1/orders", headers: headers), %{
                 request_body: ~s({"sku": "a"})
               })
             )

    assert {:error, "validation", message, %{status: 400}} =
             run(
               settings,
               request("POST", "/v1/orders", headers: [{"content-type", "application/json"}]),
               %{request_body: ~s({"sku": 1})}
             )

    assert message =~ "header x-request-id: is required and missing"
    assert message =~ "body.sku: type must be string"
  end

  test "a request with no body passes an operation that takes none, fails one that needs one" do
    absent = %{unheld: "request has no body", body_absent?: true}
    settings = %{"direction" => "request"}

    assert %{validated: true, operation: "GET /orders/{id}"} =
             summary(run(settings, request("GET", "/v1/orders/42"), %{}, absent))

    assert {:error, "validation", message, %{status: 400}} =
             run(
               settings,
               request("POST", "/v1/orders", headers: [{"x-request-id", "r1"}]),
               %{},
               absent
             )

    assert message =~ "body: the request body is required and empty"
  end

  test "a body sent to a request body that lists no media type is a mismatch" do
    request = request("POST", "/v1/notes", headers: [{"content-type", "application/json"}])

    assert {:error, "validation", message, %{status: 400}} =
             run(%{"direction" => "request"}, request, %{request_body: ~s({"a": 1})})

    assert message =~ "body: the definition gives this request no body"
  end

  test "a body the host did not hold is an error beside the others, not instead of them" do
    assert {:error, "validation", message, %{status: 400}} =
             run(%{"direction" => "request"}, request("GET", "/v1/orders/abc"), %{}, %{
               unheld: "body over the cap"
             })

    assert message =~ "body: the request body could not be checked: body over the cap"
    assert message =~ "path id:"
  end

  test "a response status the definition lacks fails with 502, Continue reports it" do
    response = %{status: 500, headers: %{}}
    view = %{response: response, response_body: ""}

    assert {:error, "validation", message, %{status: 502}} =
             run(%{"direction" => "response"}, request("GET", "/v1/orders/1"), view)

    assert message =~ "status: the definition gives no response for status 500"

    assert %{validated: false, errors: 1} =
             summary(
               run(
                 %{"direction" => "response", "on_invalid" => "continue"},
                 request("GET", "/v1/orders/1"),
                 view
               )
             )
  end

  test "a response body is checked against its status's content" do
    response = %{status: 200, headers: %{"content-type" => "application/json"}}

    assert %{validated: true} =
             summary(
               run(%{"direction" => "response"}, request("GET", "/v1/orders/1"), %{
                 response: response,
                 response_body: ~s({"sku": "a"})
               })
             )

    assert {:error, "validation", message, %{status: 502}} =
             run(%{"direction" => "response"}, request("GET", "/v1/orders/1"), %{
               response: response,
               response_body: ~s({})
             })

    assert message =~ "body: "
  end

  test "a response body the definition gives no content passes, and the execution says so" do
    response = %{status: 404, headers: %{"content-type" => "application/json"}}

    assert %{validated: true, body_unchecked: reason} =
             summary(
               run(%{"direction" => "response"}, request("GET", "/v1/orders/1"), %{
                 response: response,
                 response_body: ~s({"error": "not found"})
               })
             )

    assert reason == "the definition describes no body for status 404"
  end

  test "a response to a path the definition lacks is not checked; a stripped base path is" do
    response = %{status: 500, headers: %{}}
    view = %{response: response, response_body: ""}

    assert %{validated: false, unchecked: reason} =
             summary(run(%{"direction" => "response"}, request("GET", "/v1/carts"), view))

    assert reason =~ "no path that matches /carts"

    # A rewrite took /v1 off the forwarded request: the operation is found.
    assert {:error, "validation", message, %{status: 502}} =
             run(%{"direction" => "response"}, request("GET", "/orders/1"), view)

    assert message =~ "(GET /orders/{id})"
  end

  test "escapes in the path are read, a trailing slash is dropped, %2F stays in a segment" do
    settings = %{"direction" => "request", "body" => false}

    assert %{operation: "GET /orders/latest"} =
             summary(run(settings, request("GET", "/v1/orders/l%61test")))

    assert %{operation: "GET /orders/{id}"} =
             summary(run(settings, request("GET", "/v1/orders/42/")))

    assert {:error, "validation", message, %{status: 400}} =
             run(settings, request("GET", "/v1/orders/4%2F2"))

    assert message =~ "path id:"
  end

  test "a header sent twice keeps both values" do
    settings = %{"direction" => "request", "body" => false}

    request =
      request("POST", "/v1/orders")
      |> Map.put(:headers, [{"X-Request-Id", "r1"}, {"x-request-id", "r2"}])

    assert %{validated: true} = summary(run(settings, request))
  end

  test "a path-only check reads no headers" do
    reads =
      PluginTest.step!(ValidateApi, %{
        "direction" => "request",
        "api_definition" => @definition,
        "query" => false,
        "headers" => false,
        "cookies" => false,
        "body" => false
      }).adapter.signature.reads

    refute Enum.any?(reads, &(&1.location.in == :request_headers))
  end

  describe "cookie parameters" do
    defp baskets(cookies), do: request("GET", "/v1/baskets") |> Map.put(:headers, cookies)

    @head_only %{"direction" => "request", "body" => false}

    test "are read from the Cookie header, each typed as its schema says" do
      assert %{validated: true} =
               summary(run(@head_only, baskets([{"Cookie", "session=abc; count=3; lines=1,2"}])))

      assert {:error, "validation", message, %{status: 400}} =
               run(@head_only, baskets([{"Cookie", "session=abc; count=x; lines=1,y"}]))

      assert message =~ "cookie count:"
      assert message =~ "cookie lines[1]:"
    end

    test "a required cookie that is missing fails, whatever other cookies are sent" do
      assert {:error, "validation", message, %{status: 400}} =
               run(@head_only, baskets([{"Cookie", "other=1; count=2"}]))

      assert message =~ "cookie session: is required and missing"
      assert {:error, "validation", _, _} = run(@head_only, baskets([]))
    end

    test "a value is percent-decoded, and every Cookie header is read" do
      assert %{validated: true} = summary(run(@head_only, baskets([{"Cookie", "session=a%20b"}])))

      assert {:error, "validation", message, _} =
               run(@head_only, baskets([{"cookie", "session=abc"}, {"cookie", "count=x"}]))

      assert message =~ "cookie count:"
    end

    test "a quoted value is read without its quotes" do
      assert %{validated: true} =
               summary(run(@head_only, baskets([{"Cookie", ~s(session="abc"; count="3")}])))

      assert {:error, "validation", message, _} =
               run(@head_only, baskets([{"Cookie", ~s(session="abc; count=")}]))

      assert message =~ "cookie session:"
    end

    test "a list splits before its items are decoded, so an encoded comma stays in its item" do
      assert {:error, "validation", message, _} =
               run(@head_only, baskets([{"Cookie", "session=abc; lines=1%2C2,3"}]))

      assert message =~ "cookie lines[0]:"
      refute message =~ "cookie lines[1]:"
    end

    test "cookies false leaves them unchecked; alone, the check still reads the headers" do
      assert %{validated: true} =
               summary(run(Map.put(@head_only, "cookies", false), baskets([])))

      reads =
        PluginTest.step!(ValidateApi, %{
          "direction" => "request",
          "api_definition" => @definition,
          "query" => false,
          "headers" => false,
          "body" => false
        }).adapter.signature.reads

      assert Enum.any?(reads, &(&1.location.in == :request_headers))
    end
  end

  describe "object parameters" do
    defp products(query, headers \\ []),
      do: request("GET", "/v1/products", query: query, headers: headers)

    @head_only %{"direction" => "request", "body" => false}

    test "a deepObject is read from its name[property] pairs, each typed by its property" do
      assert %{validated: true} =
               summary(
                 run(@head_only, products("filter%5Bsize%5D=3&filter[tags]=a&filter[tags]=b&filter[shade]=red"))
               )

      assert {:error, "validation", message, %{status: 400}} =
               run(@head_only, products("filter[size]=big&filter[shade]=green"))

      assert message =~ "query filter.size:"
      assert message =~ "query filter.shade:"
    end

    test "a required deepObject sent as pairs is there; one not sent is missing" do
      assert %{validated: true} = summary(run(@head_only, products("filter[size]=1")))

      assert {:error, "validation", message, _} =
               run(@head_only, products("filters[size]=1&filter=1&filter[]=2"))

      assert message =~ "query filter: is required and missing"
    end

    test "a deepObject property sent twice that is no array is refused" do
      assert {:error, "validation", message, _} =
               run(@head_only, products("filter[size]=1&filter[size]=2"))

      assert message =~ "query filter.size:"
    end

    test "an exploded form object is read from a pair for each property its schema names" do
      assert %{validated: true} = summary(run(@head_only, products("filter[size]=1&r=10&g=20")))

      assert {:error, "validation", message, _} =
               run(@head_only, products("filter[size]=1&r=10&g=x"))

      assert message =~ "query color.g:"
    end

    test "a form object without explode alternates names and values" do
      assert %{validated: true} =
               summary(run(@head_only, products("filter[size]=1&point=x,1.5,y,2")))

      assert {:error, "validation", message, _} =
               run(@head_only, products("filter[size]=1&point=x,1,y,z"))

      assert message =~ "query point.y:"

      assert {:error, "validation", message, _} =
               run(@head_only, products("filter[size]=1&point=x,1,y"))

      assert message =~ "query point:"
    end

    test "a JSON content parameter is decoded and checked" do
      assert %{validated: true} =
               summary(run(@head_only, products(~s(filter[size]=1&where={"sku":"a"}))))

      assert {:error, "validation", message, _} =
               run(@head_only, products("filter[size]=1&where=%7B%7D"))

      assert message =~ "query where:"
    end

    test "a simple header object reads name=value pairs exploded, alternating ones not" do
      ok = [{"x-dims", "w=3"}, {"x-box", "w,4"}]
      assert %{validated: true} = summary(run(@head_only, products("filter[size]=1", ok)))

      assert {:error, "validation", message, _} =
               run(@head_only, products("filter[size]=1", [{"x-dims", "w=a"}, {"x-box", "w,b"}]))

      assert message =~ "header x-dims.w:"
      assert message =~ "header x-box.w:"
    end
  end

  describe "object parameters, edge cases" do
    test "a deepObject is read as one whatever its schema's type says" do
      assert %{validated: true} =
               summary(run(@head_only, products("filter[size]=1&range[min]=2")))

      assert {:error, "validation", message, _} =
               run(@head_only, products("filter[size]=1&range[min]=x&range[max]=3"))

      assert message =~ "query range.min:"
      assert message =~ "max"
    end

    test "a nested deepObject key is the property a[b], which the schema names" do
      assert {:error, "validation", message, _} =
               run(@head_only, products("filter[size]=1&range[a][b]=1"))

      assert message =~ "a[b]"
    end

    test "an empty value is the empty object" do
      assert %{validated: true} =
               summary(run(@head_only, products("filter[size]=1", [{"x-box", ""}])))
    end

    test "a required exploded form object naming no properties is not checked" do
      assert %{validated: true} = summary(run(@head_only, products("filter[size]=1")))
    end

    test "a cookie object is read from a cookie for each property" do
      cookies = fn value -> [{"Cookie", "session=abc; " <> value}] end

      assert %{validated: true} =
               summary(run(@head_only, request("GET", "/v1/baskets", headers: cookies.("dark=true"))))

      assert {:error, "validation", message, _} =
               run(@head_only, request("GET", "/v1/baskets", headers: cookies.("dark=maybe")))

      assert message =~ "cookie prefs.dark:"
    end

    test "a simple path object alternates names and values" do
      assert %{validated: true} = summary(run(@head_only, request("GET", "/v1/tiles/x,1,y,2")))

      assert {:error, "validation", message, %{status: 400}} =
               run(@head_only, request("GET", "/v1/tiles/x,1,y,b"))

      assert message =~ "path pos.y:"
    end

    test "a response header is read with its own explode" do
      response = fn dims -> %{status: 200, headers: %{"x-dims" => dims}} end
      products = products("filter[size]=1")

      assert %{validated: true} =
               summary(run(%{"direction" => "response"}, products, %{response: response.("w=3")}))

      assert {:error, "validation", message, %{status: 502}} =
               run(%{"direction" => "response"}, products, %{response: response.("w=x")})

      assert message =~ "header x-dims.w:"
    end
  end

  test "init/1 refuses a check of the other side and a definition that is not one" do
    assert {:error, ["query is only for a request or answer step"]} =
             ValidateApi.init(%{"direction" => "response", "api_definition" => "x", "query" => false})

    assert {:error, ["api_definition is required"]} =
             ValidateApi.init(%{"direction" => "request"})

    assert {:error, ["nope is not a setting"]} =
             ValidateApi.init(%{"direction" => "request", "api_definition" => "x", "nope" => 1})
  end

  # What the step recorded: a head phase answers `{:cont, head, %{summary:
  # …}}`, a body phase `{:ok, body, summary, extras}`.
  defp summary({:cont, _head, %{summary: summary}}), do: summary
  defp summary({:ok, _body, summary, _extras}), do: summary

  describe "a step that runs where nothing can stop it" do
    defp slow_definition(parameters, request, response) do
      json = &%{"content" => %{"application/json" => &1}}

      %{
        "name" => "Slow",
        "base_path" => "/",
        "operations" => [
          %{
            "method" => "POST",
            "path" => "/a",
            "parameters" =>
              for({place, schema} <- parameters, do: %{"name" => "p", "in" => place, "schema" => schema}),
            "request_body" => json.(request),
            "responses" => %{"200" => json.(response)}
          }
        ]
      }
    end

    defp inline?(definition, settings) do
      settings = Map.merge(%{"direction" => "request", "api_definition" => definition}, settings)
      Alternera.Plugin.inline?(ValidateApi, PluginTest.prepare!(ValidateApi, settings))
    end

    test "promises to return in time unless a check it makes has a slow pattern" do
      fast = %{"type" => "string"}
      slow = %{"type" => "string", "pattern" => "a+$"}
      response = %{"direction" => "response"}

      assert inline?(slow_definition([{"query", fast}], fast, fast), %{})

      in_response = slow_definition([], fast, slow)
      assert inline?(in_response, %{})
      refute inline?(in_response, response)
      assert inline?(in_response, Map.put(response, "body", false))

      in_request = slow_definition([], slow, fast)
      refute inline?(in_request, %{})
      assert inline?(in_request, %{"body" => false})
      assert inline?(in_request, response)

      for {place, check} <- [{"query", "query"}, {"header", "headers"}, {"cookie", "cookies"}] do
        in_parameter = slow_definition([{place, slow}], fast, fast)
        refute inline?(in_parameter, %{}), place
        assert inline?(in_parameter, %{check => false}), place
      end
    end

    test "fails with timeout when its time is up" do
      texts = %{"type" => "array", "items" => %{"pattern" => "^(a+)+$"}}
      definition = slow_definition([], texts, %{})
      settings = %{"direction" => "request", "api_definition" => definition}
      opts = PluginTest.prepare!(ValidateApi, settings)
      body = Jason.encode!(List.duplicate("aaaaaaaaaaaa!", 50_000))

      context =
        PluginTest.context(%{
          phase: :request_body,
          side: :request,
          time_left_ms: 30,
          view: %{
            request: request("POST", "/a", headers: [{"content-type", "application/json"}]),
            request_body: body
          }
        })

      assert {:error, "timeout", message, _extra} =
               PluginTest.run(ValidateApi, :request_body, body, opts, context)

      assert message == "the check of the request was stopped after 30 ms"
    end
  end
end
