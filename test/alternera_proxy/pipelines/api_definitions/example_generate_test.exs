defmodule AlterneraProxy.Pipelines.ApiDefinitions.ExampleGenerateTest do
  @moduledoc """
  Examples made from schemas (`ApiDefinitions.ExampleGenerate`): what a
  scenario holds, and that what it makes fits (`ExampleFit`).
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.ApiDefinitions.Compile
  alias AlterneraProxy.Pipelines.ApiDefinitions.ExampleFit
  alias AlterneraProxy.Pipelines.ApiDefinitions.ExampleGenerate

  @document %{
    "openapi" => "3.1.0",
    "info" => %{"title" => "Shop", "version" => "1"},
    "paths" => %{
      "/orders/{id}" => %{
        "parameters" => [
          %{
            "name" => "id",
            "in" => "path",
            "required" => true,
            "example" => "ord_1042",
            "schema" => %{"type" => "string"}
          }
        ],
        "put" => %{
          "parameters" => [
            %{
              "name" => "dry_run",
              "in" => "query",
              "required" => true,
              "schema" => %{"type" => "boolean"}
            },
            %{"name" => "page", "in" => "query", "schema" => %{"type" => "integer"}},
            %{
              "name" => "X-Request-Id",
              "in" => "header",
              "required" => true,
              "schema" => %{"type" => "string", "format" => "uuid"}
            }
          ],
          "requestBody" => %{
            "content" => %{
              "application/xml" => %{"schema" => %{"type" => "string"}},
              "application/json" => %{"schema" => %{"$ref" => "#/components/schemas/Order"}}
            }
          },
          "responses" => %{
            "404" => %{"description" => "gone"},
            "default" => %{"description" => "error"},
            "200" => %{
              "description" => "ok",
              "headers" => %{
                "X-Total" => %{"required" => true, "schema" => %{"type" => "integer"}},
                "X-Hint" => %{"schema" => %{"type" => "string"}}
              },
              "content" => %{
                "application/json" => %{"schema" => %{"$ref" => "#/components/schemas/Order"}}
              }
            }
          }
        }
      },
      "/health" => %{"get" => %{"responses" => %{"204" => %{"description" => "up"}}}}
    },
    "components" => %{
      "schemas" => %{
        "Order" => %{
          "type" => "object",
          "required" => ["id", "total", "status"],
          "properties" => %{
            "id" => %{"type" => "string", "minLength" => 10, "maxLength" => 12},
            "total" => %{"type" => "number", "exclusiveMinimum" => 5, "multipleOf" => 0.5},
            "quantity" => %{"type" => "integer", "minimum" => 3, "maximum" => 9},
            "status" => %{"enum" => ["open", "shipped"]},
            "placed" => %{"type" => "string", "format" => "date-time"},
            "note" => %{"type" => ["null", "string"]},
            "lines" => %{
              "type" => "array",
              "minItems" => 2,
              "items" => %{"$ref" => "#/components/schemas/Line"}
            },
            "parent" => %{"$ref" => "#/components/schemas/Order"},
            "owner" => %{
              "allOf" => [
                %{"type" => "object", "properties" => %{"name" => %{"type" => "string"}}},
                %{"properties" => %{"email" => %{"type" => "string", "format" => "email"}}}
              ]
            },
            "payment" => %{
              "oneOf" => [
                %{"type" => "null"},
                %{"type" => "object", "properties" => %{"card" => %{"const" => "visa"}}}
              ]
            }
          }
        },
        "Line" => %{
          "type" => "object",
          "properties" => %{"sku" => %{"type" => "string", "examples" => ["sku-1"]}}
        }
      }
    }
  }

  setup_all do
    {:ok, compiled} =
      Compile.compile(
        %{name: "Shop", revision: 1, base_path: nil, document: @document},
        fn _name -> :error end
      )

    {:ok, compiled: compiled}
  end

  test "a scenario holds the required parameters, a JSON body and the first success",
       %{compiled: compiled} do
    assert {:ok, body} = ExampleGenerate.scenario(compiled, @document, "PUT /orders/{id}")

    assert body["summary"] == ExampleGenerate.summary()
    assert body["request"]["path"] == %{"id" => "ord_1042"}
    assert body["request"]["query"] == %{"dry_run" => true}

    assert body["request"]["headers"] == %{
             "X-Request-Id" => "123e4567-e89b-42d3-a456-426614174000"
           }

    assert %{"mediaType" => "application/json", "value" => order} = body["request"]["body"]

    assert [%{"status" => "200", "mediaType" => "application/json", "headers" => headers}] =
             body["responses"]

    assert headers == %{"X-Total" => 1}

    assert order["id"] == "stringxxxx"
    assert order["total"] == 6.0
    assert order["quantity"] == 3
    assert order["status"] == "open"
    assert order["placed"] == "2026-01-31T12:00:00Z"
    assert order["note"] == "string"
    assert order["lines"] == [%{"sku" => "sku-1"}, %{"sku" => "sku-1"}]
    assert order["owner"] == %{"name" => "string", "email" => "user@example.com"}
    assert order["payment"] == %{"card" => "visa"}

    # The cycle: the second Order keeps only what it requires.
    assert Map.keys(order["parent"]) |> Enum.sort() == ["id", "status", "total"]

    assert ExampleFit.check(compiled, %{operation: "PUT /orders/{id}", body: body}) == []
  end

  test "an operation with no body and an answer with no content", %{compiled: compiled} do
    assert {:ok, body} = ExampleGenerate.scenario(compiled, @document, "GET /health", "Up")
    assert body == %{"summary" => "Up", "responses" => [%{"status" => "204"}]}
  end

  test "an operation the definition does not have", %{compiled: compiled} do
    assert ExampleGenerate.scenario(compiled, @document, "GET /nowhere") == :error
    assert ExampleGenerate.scenario(nil, @document, "GET /health") == :error
  end

  test "a value prefers the schema's own" do
    assert ExampleGenerate.value(%{"type" => "integer", "default" => 7}) == {:ok, 7}
    assert ExampleGenerate.value(%{"type" => "string", "example" => "own"}) == {:ok, "own"}
    assert ExampleGenerate.value(%{"const" => 0, "examples" => [1]}) == {:ok, 0}
    assert ExampleGenerate.value(false) == :none
  end

  test "numbers stay inside their bounds" do
    assert ExampleGenerate.value(%{"type" => "integer", "maximum" => -4}) == {:ok, -4}

    assert ExampleGenerate.value(%{
             "type" => "integer",
             "minimum" => 0,
             "exclusiveMinimum" => true
           }) ==
             {:ok, 1}

    assert ExampleGenerate.value(%{"type" => "integer", "minimum" => 11, "multipleOf" => 5}) ==
             {:ok, 15}

    assert ExampleGenerate.value(%{"type" => "number", "exclusiveMaximum" => 1}) == {:ok, 0}
  end

  test "a registry schema embedded by its $id resolves" do
    schema = %{
      "$ref" => "registry:orders/Line",
      "$defs" => %{
        "registry:orders/Line" => %{
          "$id" => "registry:orders/Line",
          "type" => "object",
          "properties" => %{
            "next" => %{"$ref" => "registry:orders/Line"},
            "n" => %{"type" => "integer"}
          }
        }
      }
    }

    assert {:ok, %{"n" => 1, "next" => %{}}} = ExampleGenerate.value(schema)
    assert ExampleGenerate.value(%{"$ref" => "registry:nowhere"}) == :none
  end

  test "keywords that only annotate are no part of a value" do
    person = %{"type" => "object", "properties" => %{"age" => %{"type" => "integer"}}}

    assert ExampleGenerate.value(%{"description" => "The owner", "allOf" => [person]}) ==
             {:ok, %{"age" => 1}}

    assert ExampleGenerate.value(%{
             "$defs" => %{"P" => person},
             "properties" => %{"owner" => %{"$ref" => "#/$defs/P", "description" => "x"}}
           }) == {:ok, %{"owner" => %{"age" => 1}}}
  end

  test "a oneOf keeps what the schema says beside it" do
    schema = %{
      "type" => "object",
      "required" => ["id"],
      "properties" => %{"id" => %{"type" => "integer"}, "kind" => %{"type" => "string"}},
      "oneOf" => [
        %{"properties" => %{"kind" => %{"const" => "cat"}}, "required" => ["lives"]},
        %{"required" => ["b"]}
      ]
    }

    assert ExampleGenerate.value(schema) ==
             {:ok, %{"id" => 1, "kind" => "cat", "lives" => "string"}}
  end

  test "a pointer reaches into a list, and one that does not resolve gives nothing" do
    assert ExampleGenerate.value(%{
             "$ref" => "#/allOf/1",
             "allOf" => [true, %{"type" => "integer"}]
           }) ==
             {:ok, 1}

    assert ExampleGenerate.value(%{"$ref" => "#/allOf/7", "allOf" => [true]}) == :none
    assert ExampleGenerate.value(%{"$ref" => "#/allOf/x/y", "allOf" => [true]}) == :none
  end

  test "an exclusive range of numbers gives its middle" do
    assert ExampleGenerate.value(%{
             "type" => "number",
             "exclusiveMinimum" => 0,
             "exclusiveMaximum" => 1
           }) == {:ok, 0.5}

    assert ExampleGenerate.value(%{
             "type" => "integer",
             "exclusiveMinimum" => 2,
             "exclusiveMaximum" => 4
           }) == {:ok, 3}

    assert ExampleGenerate.value(%{"type" => "number", "minimum" => 1.55, "multipleOf" => 0.1}) ==
             {:ok, 1.6}
  end

  test "an optional readOnly stays out of a request and writeOnly out of a response" do
    schema = %{
      "type" => "object",
      "required" => ["name"],
      "properties" => %{
        "name" => %{"type" => "string", "readOnly" => true},
        "id" => %{"type" => "string", "readOnly" => true},
        "password" => %{"type" => "string", "writeOnly" => true}
      }
    }

    assert ExampleGenerate.value(schema, :request) ==
             {:ok, %{"name" => "string", "password" => "string"}}

    assert ExampleGenerate.value(schema, :response) ==
             {:ok, %{"name" => "string", "id" => "string"}}

    assert {:ok, %{"id" => _, "name" => _, "password" => _}} = ExampleGenerate.value(schema)
  end

  test "a compiled body leaves out a required readOnly or writeOnly property, and fits" do
    pet = %{
      "type" => "object",
      "required" => ["id", "password", "name"],
      "properties" => %{
        "id" => %{"type" => "string", "readOnly" => true},
        "password" => %{"type" => "string", "writeOnly" => true},
        "name" => %{"type" => "string"}
      }
    }

    content = %{"application/json" => %{"schema" => pet}}

    document = %{
      "openapi" => "3.1.0",
      "info" => %{"title" => "Pets", "version" => "1"},
      "paths" => %{
        "/pets" => %{
          "post" => %{
            "requestBody" => %{"content" => content},
            "responses" => %{"201" => %{"description" => "made", "content" => content}}
          }
        }
      }
    }

    {:ok, compiled} =
      Compile.compile(
        %{name: "Pets", revision: 1, base_path: nil, document: document},
        fn _name -> :error end
      )

    assert {:ok, body} = ExampleGenerate.scenario(compiled, document, "POST /pets")
    assert body["request"]["body"]["value"] == %{"name" => "string", "password" => "string"}
    assert [%{"value" => %{"name" => "string", "id" => "string"}}] = body["responses"]
    assert ExampleFit.check(compiled, %{operation: "POST /pets", body: body}) == []
  end

  test "required cookies are filled and a writable media type is preferred" do
    document = %{
      "openapi" => "3.1.0",
      "info" => %{"title" => "Jar", "version" => "1"},
      "paths" => %{
        "/notes" => %{
          "post" => %{
            "parameters" => [
              %{
                "name" => "session",
                "in" => "cookie",
                "required" => true,
                "schema" => %{"type" => "string"}
              }
            ],
            "requestBody" => %{
              "content" => %{
                "application/xml" => %{"schema" => %{"type" => "string"}},
                "text/plain" => %{"schema" => %{"type" => "string"}}
              }
            },
            "responses" => %{"204" => %{"description" => "ok"}}
          }
        }
      }
    }

    {:ok, compiled} =
      Compile.compile(
        %{name: "Jar", revision: 1, base_path: nil, document: document},
        fn _name -> :error end
      )

    assert {:ok, body} = ExampleGenerate.scenario(compiled, document, "POST /notes")
    assert body["request"]["cookies"] == %{"session" => "string"}
    assert body["request"]["body"] == %{"mediaType" => "text/plain", "value" => "string"}
    assert ExampleFit.check(compiled, %{operation: "POST /notes", body: body}) == []
  end

  test "a cookie's schema from the components is read, and an example's cookie is fitted" do
    document = %{
      "openapi" => "3.1.0",
      "info" => %{"title" => "Jar", "version" => "1"},
      "paths" => %{
        "/notes" => %{
          "get" => %{
            "parameters" => [
              %{
                "name" => "count",
                "in" => "cookie",
                "required" => true,
                "schema" => %{"$ref" => "#/components/schemas/Count"}
              }
            ],
            "responses" => %{"204" => %{"description" => "ok"}}
          }
        }
      },
      "components" => %{"schemas" => %{"Count" => %{"type" => "integer", "minimum" => 3}}}
    }

    {:ok, compiled} =
      Compile.compile(
        %{name: "Jar", revision: 1, base_path: nil, document: document},
        fn _name -> :error end
      )

    assert {:ok, body} = ExampleGenerate.scenario(compiled, document, "GET /notes")
    assert body["request"]["cookies"] == %{"count" => 3}
    assert ExampleFit.check(compiled, %{operation: "GET /notes", body: body}) == []

    bad = put_in(body, ["request", "cookies", "count"], 1)

    assert [%{at: "cookie parameter count"}] =
             ExampleFit.check(compiled, %{operation: "GET /notes", body: bad})
  end
end
