defmodule AlterneraProxy.Pipelines.ApiDefinitions.ExamplesTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.ApiDefinitions.Examples
  alias AlterneraProxy.Pipelines.ApiDefinitions.OpenApi

  @yaml """
  openapi: 3.1.0
  info: {title: Orders, version: "1"}
  paths:
    /orders:
      get:
        parameters:
          - name: status
            in: query
            schema: {type: string}
            examples:
              open-orders: {value: open}
          - name: customer
            in: query
            schema: {type: string}
            examples:
              open-orders: {value: c_17}
        responses:
          "200":
            description: The orders
            headers:
              X-Total-Count:
                schema: {type: integer}
                examples:
                  open-orders: {value: 1}
            content:
              application/json:
                schema: {type: array}
                examples:
                  open-orders:
                    summary: A customer's open orders
                    description: Only orders not yet shipped.
                    value: [{id: ord_1042, status: open}]
      post:
        requestBody:
          $ref: '#/components/requestBodies/NewOrder'
        responses:
          "201":
            description: Created
            content:
              application/json:
                examples:
                  premium:
                    $ref: '#/components/examples/PremiumCreated'
          "422":
            description: Refused
            content:
              application/json:
                examples:
                  no-lines: {value: {error: no lines}}
    /orders/{id}:
      parameters:
        - $ref: '#/components/parameters/OrderId'
      get:
        responses:
          "200":
            description: One order
            content:
              application/json:
                example: {id: ord_1}
          "404":
            description: Not found
            content:
              application/json:
                examples:
                  not-found:
                    summary: No such order
                    value: {error: not found}
  components:
    parameters:
      OrderId:
        name: id
        in: path
        required: true
        schema: {type: string}
        examples:
          not-found: {value: ord_missing}
    requestBodies:
      NewOrder:
        content:
          application/json:
            schema: {type: object}
            examples:
              premium:
                summary: Premium customer orders
                value: {customer: c_17, lines: [{sku: A1}]}
              no-lines:
                value: {customer: c_17, lines: []}
          application/xml:
            examples:
              premium: {value: "<order/>"}
    examples:
      PremiumCreated:
        value: {id: ord_2001, discount: 10}
  """

  defp document do
    {:ok, document} = OpenApi.parse(@yaml)
    document
  end

  test "groups each operation's named examples by key into scenarios" do
    {_stripped, examples, notes} = Examples.extract(document())

    assert Enum.map(examples, &{&1.operation, &1.key}) == [
             {"GET /orders", "open-orders"},
             {"GET /orders/{id}", "not-found"},
             {"POST /orders", "no-lines"},
             {"POST /orders", "premium"}
           ]

    open = Enum.find(examples, &(&1.key == "open-orders")).body

    assert open["summary"] == "A customer's open orders"
    assert open["description"] == "Only orders not yet shipped."
    assert open["request"]["query"] == %{"status" => "open", "customer" => "c_17"}
    refute Map.has_key?(open["request"], "body")

    assert [
             %{
               "status" => "200",
               "mediaType" => "application/json",
               "value" => [%{"id" => "ord_1042", "status" => "open"}],
               "headers" => %{"X-Total-Count" => 1}
             } = response
           ] = open["responses"]

    refute Map.has_key?(response, "summary")

    premium = Enum.find(examples, &(&1.key == "premium")).body
    assert premium["summary"] == "Premium customer orders"
    assert premium["request"]["body"]["mediaType"] == "application/json"
    assert premium["request"]["body"]["value"]["customer"] == "c_17"

    assert [%{"status" => "201", "value" => %{"id" => "ord_2001", "discount" => 10}}] =
             premium["responses"]

    # The path item's shared parameter and a response-only key.
    not_found = Enum.find(examples, &(&1.key == "not-found")).body
    assert not_found["request"]["path"] == %{"id" => "ord_missing"}
    assert not_found["summary"] == "No such order"

    assert [message] = notes
    assert message =~ "application/xml is left out"
  end

  test "the stored document keeps no named example, but keeps the singular one" do
    {stripped, _examples, _notes} = Examples.extract(document())

    refute Examples.named_examples?(stripped)
    assert Examples.named_examples?(document())
    refute Map.has_key?(stripped["components"], "examples")

    assert get_in(stripped, [
             "paths",
             "/orders/{id}",
             "get",
             "responses",
             "200",
             "content",
             "application/json",
             "example"
           ]) == %{"id" => "ord_1"}

    refute Map.has_key?(stripped["components"]["parameters"]["OrderId"], "examples")
  end

  test "expand writes the scenarios back where extract read them" do
    {stripped, examples, _notes} = Examples.extract(document())
    {expanded, []} = Examples.expand(stripped, examples)
    {again, examples_again, _notes} = Examples.extract(expanded)

    # The examples come back as they went out. The document does not quite:
    # an operation keeps the copies of the components it carried them on.
    assert examples_again == examples
    refute Examples.named_examples?(again)

    # A shared component carries no per-operation example: the operation
    # gets its own copy.
    post = expanded["paths"]["/orders"]["post"]
    refute Map.has_key?(post["requestBody"], "$ref")

    assert post["requestBody"]["content"]["application/json"]["examples"]["premium"] ==
             %{
               "summary" => "Premium customer orders",
               "value" => %{"customer" => "c_17", "lines" => [%{"sku" => "A1"}]}
             }

    # The use case goes on each response too.
    assert post["responses"]["201"]["content"]["application/json"]["examples"]["premium"][
             "summary"
           ] == "Premium customer orders"

    [override] = expanded["paths"]["/orders/{id}"]["get"]["parameters"]
    assert override["name"] == "id" and override["in"] == "path"
    assert override["examples"] == %{"not-found" => %{"value" => "ord_missing"}}
  end

  test "missing names what the document no longer has" do
    {stripped, _examples, _notes} = Examples.extract(document())

    example = %{
      operation: "GET /orders",
      body: %{
        "request" => %{"query" => %{"status" => "open", "page" => 2}},
        "responses" => [%{"status" => "200", "mediaType" => "text/csv"}, %{"status" => "500"}]
      }
    }

    assert Examples.missing(stripped, example) == [
             "query parameter page",
             "text/csv of response 200",
             "response 500"
           ]

    assert Examples.missing(stripped, %{example | operation: "DELETE /orders"}) ==
             ["operation DELETE /orders"]
  end

  describe "check_body/1" do
    test "takes a scenario" do
      assert :ok =
               Examples.check_body(%{
                 "summary" => "s",
                 "request" => %{
                   "query" => %{"q" => "x", "filter" => %{"value" => %{"a" => 1}}},
                   "body" => %{
                     "mediaType" => "application/json",
                     "dataValue" => 1,
                     "serializedValue" => "1"
                   }
                 },
                 "responses" => [%{"status" => "2XX"}, %{"status" => 404, "value" => nil}],
                 "x-note" => "kept"
               })
    end

    test "refuses what is not one" do
      assert {:error, errors} =
               Examples.check_body(%{
                 "title" => "t",
                 "request" => %{
                   "body" => %{"value" => 1, "externalValue" => "http://x"},
                   "query" => %{"q" => %{"$ref" => "#/components/examples/Q"}}
                 },
                 "responses" => [%{"status" => "OK"}, %{}]
               })

      assert "the example has title, which an example does not take" in errors
      assert "request.body needs a mediaType" in errors
      assert "request.body has value and externalValue: give one" in errors
      assert "query q is a $ref: write the value in" in errors
      assert "responses[1].status must be a status such as 200, 4XX or default" in errors
      assert "responses[2] needs a status" in errors
    end
  end

  test "a component a webhook or a callback reaches keeps its examples" do
    event = %{
      "content" => %{
        "application/json" => %{"examples" => %{"placed" => %{"value" => %{"id" => 1}}}}
      }
    }

    document = %{
      "openapi" => "3.1.0",
      "paths" => %{
        "/orders" => %{
          "post" => %{
            "requestBody" => %{"$ref" => "#/components/requestBodies/Event"},
            "responses" => %{"201" => %{"description" => "made"}},
            "callbacks" => %{
              "done" => %{
                "{$url}" => %{
                  "post" => %{"requestBody" => %{"$ref" => "#/components/requestBodies/Done"}}
                }
              }
            }
          }
        }
      },
      "webhooks" => %{
        "placed" => %{
          "post" => %{"requestBody" => %{"$ref" => "#/components/requestBodies/Event"}}
        }
      },
      "components" => %{"requestBodies" => %{"Event" => event, "Done" => event}}
    }

    {stripped, [%{key: "placed"}], []} = Examples.extract(document)
    assert stripped["components"] == document["components"]
    refute Examples.named_examples?(stripped)
  end

  test "an example the document lacks a part of is left out whole" do
    document = %{
      "openapi" => "3.1.0",
      "paths" => %{
        "/orders/{id}" => %{
          "get" => %{
            "parameters" => [%{"name" => "id", "in" => "path", "required" => true}],
            "responses" => %{"200" => %{"description" => "ok"}}
          }
        }
      }
    }

    example = %{
      operation: "GET /orders/{id}",
      key: "missing",
      body: %{"request" => %{"path" => %{"id" => "o-404"}}, "responses" => [%{"status" => "404"}]}
    }

    assert {^document, [{^example, ["response 404"]}]} = Examples.expand(document, [example])
  end

  test "a component that is itself a $ref is followed through the chain" do
    document = %{
      "openapi" => "3.1.0",
      "paths" => %{
        "/orders/{id}" => %{
          "get" => %{
            "parameters" => [%{"$ref" => "#/components/parameters/Id"}],
            "responses" => %{"200" => %{"description" => "ok"}}
          }
        }
      },
      "components" => %{
        "parameters" => %{
          "Id" => %{"$ref" => "#/components/parameters/OrderId"},
          "OrderId" => %{
            "name" => "id",
            "in" => "path",
            "examples" => %{"found" => %{"value" => "o-1"}}
          },
          "Loop" => %{"$ref" => "#/components/parameters/Loop"}
        }
      }
    }

    assert {_stripped, [%{key: "found", body: body}], []} = Examples.extract(document)
    assert body["request"]["path"] == %{"id" => "o-1"}

    looping =
      put_in(document, ["paths", "/orders/{id}", "get", "parameters"], [
        %{"$ref" => "#/components/parameters/Loop"}
      ])

    assert {_stripped, [], []} = Examples.extract(looping)
  end

  test "a $ref that crosses a list or a scalar is followed or names nothing, never raises" do
    document = %{
      "openapi" => "3.1.0",
      "paths" => %{
        "/a" => %{
          "get" => %{
            "parameters" => [
              %{"name" => "q", "in" => "query", "examples" => %{"one" => %{"value" => 1}}}
            ],
            "responses" => %{"200" => %{"description" => "ok"}}
          }
        },
        "/b" => %{
          "get" => %{
            "parameters" => [
              %{"$ref" => "#/paths/~1a/get/parameters/0"},
              %{"$ref" => "#/paths/~1a/get/responses/200/description/x"}
            ],
            "responses" => %{
              "200" => %{
                "description" => "ok",
                "content" => %{
                  "application/json" => %{
                    "examples" => %{
                      "one" => %{"$ref" => "#/components/examples/One"},
                      "bad" => %{"$ref" => "#/components/examples/One/value/0"}
                    }
                  }
                }
              }
            }
          }
        }
      },
      "components" => %{
        "examples" => %{
          "One" => %{"$ref" => "#/components/examples/Two"},
          "Two" => %{"value" => %{"id" => 1}}
        }
      }
    }

    assert {_stripped, examples, notes} = Examples.extract(document)
    b_one = Enum.find(examples, &(&1.operation == "GET /b" and &1.key == "one"))
    assert b_one.body["request"]["query"] == %{"q" => 1}
    assert [%{"value" => %{"id" => 1}}] = b_one.body["responses"]
    assert Enum.any?(notes, &(&1 =~ "GET /b bad"))
  end

  test "a $ref with percent-encoded segments is followed" do
    document = %{
      "openapi" => "3.1.0",
      "paths" => %{
        "/orders/{id}" => %{
          "get" => %{
            "parameters" => [
              %{"name" => "id", "in" => "path", "examples" => %{"one" => %{"value" => "o-1"}}}
            ],
            "responses" => %{"200" => %{"description" => "ok"}}
          }
        },
        "/copy" => %{
          "get" => %{
            "parameters" => [%{"$ref" => "#/paths/~1orders~1%7Bid%7D/get/parameters/0"}],
            "responses" => %{"200" => %{"description" => "ok"}}
          }
        }
      }
    }

    assert {_stripped, examples, []} = Examples.extract(document)
    assert Enum.any?(examples, &(&1.operation == "GET /copy" and &1.key == "one"))

    malformed =
      put_in(document, ["paths", "/copy", "get", "parameters"], [
        %{"$ref" => "#/paths/~1orders~1%zz/get/parameters/0"}
      ])

    assert {_stripped, examples, []} = Examples.extract(malformed)
    refute Enum.any?(examples, &(&1.operation == "GET /copy"))
  end

  test "a path item referring to another path's is read there, and comes back" do
    item = %{
      "get" => %{
        "parameters" => [
          %{"name" => "q", "in" => "query", "examples" => %{"one" => %{"value" => 1}}}
        ],
        "responses" => %{"200" => %{"description" => "ok"}}
      }
    }

    document = %{
      "openapi" => "3.1.0",
      "paths" => %{"/b" => item, "/a" => %{"$ref" => "#/paths/~1b"}}
    }

    assert {stripped, [%{operation: "GET /b", key: "one"} = example], []} =
             Examples.extract(document)

    assert {^document, []} = Examples.expand(stripped, [example])
  end
end
