defmodule AlterneraProxy.Pipelines.ApiDefinitions.InferTest do
  @moduledoc """
  An OpenAPI document inferred from traffic samples: an operation per
  method and inferred path, its parameters, bodies and statuses, the
  schemas under components, cut bodies marked.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.ApiDefinitions.Infer

  defp sample(method, path, attrs \\ %{}) do
    Map.merge(
      %{
        method: method,
        path: path,
        query_names: [],
        status: 200,
        request: :none,
        response: :none
      },
      attrs
    )
  end

  test "groups by method and template, with parameters, bodies and statuses" do
    samples = [
      sample("GET", "/v1/orders/1", %{response: {:json, %{"id" => 1}}, query_names: ["expand"]}),
      sample("GET", "/v1/orders/2", %{status: 404, response: {:json, %{"error" => "no"}}}),
      sample("POST", "/v1/orders", %{
        status: 201,
        request: {:json, %{"sku" => "a"}},
        response: {:json, %{"id" => 3}}
      }),
      sample("GET", "/elsewhere")
    ]

    {document, summary} = Infer.document("Shop", samples, "/v1")

    assert summary == %{requests: 3, outside_base: 1, operations: 2, schemas: 4, cut: 0}
    assert document["openapi"] == "3.1.0"
    assert document["info"]["title"] == "Shop"

    get = document["paths"]["/orders/{orderId}"]["get"]

    assert [
             %{
               "name" => "orderId",
               "in" => "path",
               "required" => true,
               "schema" => %{"type" => "integer"}
             },
             %{"name" => "expand", "in" => "query", "schema" => %{"type" => "string"}}
           ] = get["parameters"]

    assert get["responses"]["200"]["content"]["application/json"]["schema"] ==
             %{"$ref" => "#/components/schemas/GetOrdersByOrderIdResponse200"}

    assert Map.has_key?(get["responses"], "404")

    post = document["paths"]["/orders"]["post"]
    assert post["requestBody"]["required"] == true

    assert document["components"]["schemas"]["PostOrdersRequest"] == %{
             "type" => "object",
             "properties" => %{"sku" => %{"type" => "string"}},
             "required" => ["sku"]
           }
  end

  test "operations whose words agree get schemas of their own" do
    samples = [
      sample("GET", "/", %{response: {:json, %{"a" => 1}}}),
      sample("GET", "/root", %{response: {:json, %{"b" => "x"}}})
    ]

    {document, summary} = Infer.document("Shop", samples)

    assert summary.schemas == 2
    schemas = document["components"]["schemas"]
    assert Map.keys(schemas) |> Enum.sort() == ["GetRoot2Response200", "GetRootResponse200"]

    refs =
      for path <- ["/", "/root"] do
        get_in(document, [
          "paths",
          path,
          "get",
          "responses",
          "200",
          "content",
          "application/json",
          "schema",
          "$ref"
        ])
      end

    assert Enum.uniq(refs) == refs
  end

  test "a schema from cut bodies says so; only cut bodies give an empty one" do
    samples = [
      sample("GET", "/a", %{response: {:json, %{"x" => 1}}}),
      sample("GET", "/a", %{response: :cut}),
      sample("GET", "/b", %{response: :cut})
    ]

    {document, summary} = Infer.document("T", samples)
    assert summary.cut == 2

    schemas = document["components"]["schemas"]
    assert schemas["GetAResponse200"]["description"] =~ "1 body was recorded only in part"

    assert schemas["GetBResponse200"] == %{
             "description" => schemas["GetBResponse200"]["description"]
           }
  end

  test "a body that is not JSON gives a status without content" do
    {document, _summary} = Infer.document("T", [sample("GET", "/page", %{response: :not_json})])

    assert document["paths"]["/page"]["get"]["responses"]["200"] == %{
             "description" => "Status 200 seen in traffic"
           }

    refute Map.has_key?(document, "components")
  end

  test "one request is counted in the singular" do
    {document, _summary} = Infer.document("T", [sample("GET", "/page", %{response: :not_json})])

    assert document["paths"]["/page"]["get"]["summary"] == "Inferred from 1 request"
    assert document["info"]["description"] =~ "Inferred from 1 request recorded in the last"
  end
end
