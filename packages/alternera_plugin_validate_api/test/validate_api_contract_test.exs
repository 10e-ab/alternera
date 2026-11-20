defmodule AlterneraProxy.Plugins.ValidateApiContractTest do
  @moduledoc """
  The Validate API definition step keeps the plugin contract, checked with
  the SDK's own kit and no proxy around
  (`cd packages/alternera_plugin_validate_api && mix test`). The proxy's
  suite runs the step through the runner, with the definition the host
  compiles.
  """
  use ExUnit.Case, async: true
  use AlterneraProxy.Plugin.Test.Contract

  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugin.Test, as: PluginTest
  alias AlterneraProxy.Plugins.ValidateApi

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

  test "init/1 refuses a check of the other side and a definition that is not one" do
    assert {:error, ["query is checked on a request, not on a response"]} =
             ValidateApi.init(%{"direction" => "response", "api_definition" => "x", "query" => false})

    assert {:error, ["a Validate API definition step needs an API definition"]} =
             ValidateApi.init(%{"direction" => "request"})

    assert {:error, ["unknown Validate API definition setting(s): nope"]} =
             ValidateApi.init(%{"direction" => "request", "api_definition" => "x", "nope" => 1})
  end

  # What the step recorded: a head phase answers `{:cont, head, %{summary:
  # …}}`, a body phase `{:ok, body, summary, extras}`.
  defp summary({:cont, _head, %{summary: summary}}), do: summary
  defp summary({:ok, _body, summary, _extras}), do: summary
end
