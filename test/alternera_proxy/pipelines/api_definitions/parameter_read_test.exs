defmodule AlterneraProxy.Pipelines.ApiDefinitions.ParameterReadTest do
  @moduledoc """
  A parameter's value read from the text a request sent
  (`ApiDefinitions.ParameterRead`), and what that gives an example made
  from traffic: values that fit their schemas (`ExampleFit`) and that Try
  (`ExampleRequest`) sends again as they were sent.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.ApiDefinitions.Compile
  alias AlterneraProxy.Pipelines.ApiDefinitions.ExampleFit
  alias AlterneraProxy.Pipelines.ApiDefinitions.ExampleRequest
  alias AlterneraProxy.Pipelines.ApiDefinitions.ParameterRead
  alias AlterneraProxy.Pipelines.ApiExamples.FromExchange

  @document %{
    "openapi" => "3.1.0",
    "info" => %{"title" => "Shop", "version" => "1"},
    "paths" => %{
      "/items/{id}" => %{
        "get" => %{
          "parameters" => [
            %{
              "name" => "id",
              "in" => "path",
              "required" => true,
              "schema" => %{"type" => "integer"}
            },
            %{
              "name" => "filter",
              "in" => "query",
              "style" => "deepObject",
              "schema" => %{
                "type" => "object",
                "properties" => %{
                  "size" => %{"type" => "integer"},
                  "tags" => %{"type" => "array", "items" => %{"type" => "string"}}
                }
              }
            },
            %{
              "name" => "page",
              "in" => "query",
              "explode" => false,
              "schema" => %{
                "type" => "object",
                "properties" => %{"n" => %{"type" => "integer"}, "per" => %{"type" => "integer"}}
              }
            },
            %{
              "name" => "ids",
              "in" => "query",
              "explode" => false,
              "schema" => %{"type" => "array", "items" => %{"type" => "integer"}}
            },
            %{
              "name" => "sizes",
              "in" => "query",
              "style" => "pipeDelimited",
              "explode" => false,
              "schema" => %{"type" => "array", "items" => %{"type" => "number"}}
            },
            %{"name" => "fresh", "in" => "query", "schema" => %{"type" => "boolean"}},
            %{"name" => "X-Count", "in" => "header", "schema" => %{"type" => "integer"}}
          ],
          "responses" => %{"200" => %{"description" => "An item"}}
        }
      }
    }
  }

  @query [
    {"filter[size]", "3"},
    {"filter[tags]", "a"},
    {"filter[tags]", "b"},
    {"page", "n,2,per,10"},
    {"ids", "1,2"},
    {"sizes", "1.5|2"},
    {"fresh", "true"}
  ]

  setup do
    {:ok, compiled} =
      Compile.compile(
        %{name: "Shop", revision: 1, base_path: "/v1", document: @document},
        fn _name -> :error end
      )

    {:ok, compiled: compiled}
  end

  defp exchange do
    %{
      method: "GET",
      path: "/v1/items/2",
      query: @query,
      headers: [{"X-Count", "7"}],
      body: nil,
      response: nil
    }
  end

  test "a recorded request's values are typed by their schemas and styles", %{compiled: compiled} do
    assert {:ok, %{body: body, left_out: []}} = FromExchange.scenario(compiled, exchange())

    assert body["request"] == %{
             "path" => %{"id" => 2},
             "query" => %{
               "filter" => %{"size" => 3, "tags" => ["a", "b"]},
               "page" => %{"n" => 2, "per" => 10},
               "ids" => [1, 2],
               "sizes" => [1.5, 2],
               "fresh" => true
             },
             "headers" => %{"X-Count" => 7}
           }
  end

  test "the example made fits its schemas and Try sends it as it came", %{compiled: compiled} do
    assert {:ok, %{operation: operation, body: body}} =
             FromExchange.scenario(compiled, exchange())

    example = %{operation: operation, body: body}

    assert ExampleFit.check(compiled, example) == []

    assert {:ok, request} =
             ExampleRequest.build(@document, example, host: "shop.example", base_path: "/v1")

    assert request.gaps == []
    assert request.headers == %{"X-Count" => "7"}
    %URI{path: path, query: query} = URI.parse(request.url)
    assert path == "/v1/items/2"

    assert query |> URI.query_decoder() |> Enum.sort() == Enum.sort(@query)
    # Joined by a comma, the comma is sent as it is: the step splits on it.
    assert query =~ "page=n,2,per,10"
    assert query =~ "ids=1,2"
  end

  test "text that does not parse stays text, so the fit says why", %{compiled: compiled} do
    query = [{"filter[size]", "big"}, {"page", "n,2,per"}]

    assert {:ok, %{operation: operation, body: body}} =
             FromExchange.scenario(compiled, %{exchange() | path: "/v1/items/x", query: query})

    assert body["request"]["path"] == %{"id" => "x"}
    assert body["request"]["query"] == %{"filter" => %{"size" => "big"}, "page" => "n,2,per"}

    messages =
      compiled
      |> ExampleFit.check(%{operation: operation, body: body})
      |> Enum.map(&{&1.at, &1.message})

    assert {"path parameter id", "type must be integer"} in messages
    assert {"query parameter page", "type must be object"} in messages
  end

  test "Try writes a deepObject in a query only" do
    document =
      put_in(@document, ["paths", "/items/{id}", "get", "parameters"], [
        %{"name" => "id", "in" => "path", "required" => true, "schema" => %{"type" => "integer"}},
        %{"name" => "pref", "in" => "cookie", "style" => "deepObject"}
      ])

    body = %{"request" => %{"path" => %{"id" => 1}, "cookies" => %{"pref" => %{"a" => 1}}}}

    assert {:ok, request} =
             ExampleRequest.build(document, %{operation: "GET /items/{id}", body: body})

    assert request.gaps == [
             "cookie parameter pref is an object in style deepObject, which Try does not write"
           ]
  end

  describe "read/2" do
    test "simple objects, with and without explode" do
      schema = %{"type" => "object", "properties" => %{"r" => %{"type" => "integer"}}}
      base = %{"in" => "path", "style" => "simple", "schema" => schema}

      assert ParameterRead.read(Map.put(base, "explode", false), ["r,1,g,x"]) ==
               %{"r" => 1, "g" => "x"}

      assert ParameterRead.read(Map.put(base, "explode", true), ["r=1,g=x"]) ==
               %{"r" => 1, "g" => "x"}

      assert ParameterRead.read(Map.put(base, "explode", false), [""]) == %{}
    end

    test "a JSON content parameter is decoded; a schema of no type stays text" do
      assert ParameterRead.read(%{"in" => "query", "content" => "application/json"}, [~s({"a":1})]) ==
               %{"a" => 1}

      assert ParameterRead.read(%{"in" => "query", "schema" => %{"oneOf" => []}}, ["7"]) == "7"
    end

    test "a $defs reference gives the type" do
      schema = %{"$ref" => "#/$defs/Id", "$defs" => %{"Id" => %{"type" => "integer"}}}

      assert ParameterRead.read(%{"in" => "path", "style" => "simple", "schema" => schema}, ["4"]) ==
               4
    end
  end
end
