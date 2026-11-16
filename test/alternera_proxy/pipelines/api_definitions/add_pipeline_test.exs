defmodule AlterneraProxy.Pipelines.ApiDefinitions.AddPipelineTest do
  @moduledoc """
  A pipeline's operations added to a definition's document: what it adds
  (the methods the document lacks, the template without the base path, the
  pipeline's own facts), why it adds nothing, and the text it gives.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.ApiDefinitions.AddPipeline
  alias AlterneraProxy.Pipelines.ApiDefinitions.Contract
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.YamlSource

  @host "shop.example.com"
  @scope {[@host], "/v1"}

  @source """
  openapi: 3.1.0
  info:
    title: Shop
    version: "1"
  paths:
    /orders/{id}:
      get:
        operationId: Get order
        responses: {}
  """

  defp document, do: YamlSource.read(@source) |> elem(1)

  defp pipeline(conditions, attrs \\ %{}) do
    struct(
      Pipeline,
      Map.merge(
        %{
          id: Ecto.UUID.generate(),
          name: "Change order",
          description: "Changes an order.",
          host_pattern: @host,
          enabled: true,
          conditions: conditions,
          before: [],
          implementation: [%{"id" => "upstream", "type" => "upstream"}],
          after: [],
          on_error: []
        },
        attrs
      )
    )
  end

  defp methods(ms), do: %{"type" => "method", "operator" => "in", "value" => ms}
  defp template(t), do: %{"type" => "path", "operator" => "template", "pattern" => t}

  defp check(pipeline, scope \\ @scope),
    do: AddPipeline.check(document(), pipeline, Contract.of(pipeline), scope)

  test "adds the methods the document lacks at the template without the base path" do
    pipeline = pipeline([methods(["GET", "PUT", "DELETE"]), template("/v1/orders/{id}")])

    assert {:ok, additions} = check(pipeline)

    assert Enum.map(additions, fn {path, method, _op} -> {path, method} end) ==
             [{"/orders/{id}", "put"}, {"/orders/{id}", "delete"}]

    {_path, _method, operation} = hd(additions)
    assert operation["operationId"] == "Change order"
    assert operation["summary"] == "Changes an order."
    assert [%{"name" => "id", "in" => "path"}] = operation["parameters"]
  end

  test "says why it adds nothing" do
    all_there = pipeline([methods(["GET"]), template("/v1/orders/{id}")])
    assert {:skip, "the document already has GET /orders/{id}"} = check(all_there)

    assert {:skip, "it has no path template or exact path"} =
             check(
               pipeline([
                 methods(["GET"]),
                 %{"type" => "path", "operator" => "starts_with", "pattern" => "/v1"}
               ])
             )

    assert {:skip, "its path is not under /v1"} =
             check(pipeline([methods(["GET"]), template("/v2/orders")]))

    assert {:skip, "it does not answer the definition's hosts"} =
             check(pipeline([methods(["GET"]), template("/v1/x")], %{host_pattern: "other.test"}))

    assert {:skip, "it is private"} =
             check(pipeline([methods(["GET"]), template("/v1/x")], %{private: true}))
  end

  test "a path the document writes with other parameter names is the same path" do
    pipeline = pipeline([methods(["DELETE"]), template("/v1/orders/{orderId}")])

    assert {:ok, [{"/orders/{id}", "delete", operation}]} = check(pipeline)
    assert [%{"name" => "id", "in" => "path"}] = operation["parameters"]

    get = pipeline([methods(["GET"]), template("/v1/orders/{orderId}")])
    assert {:skip, "the document already has GET /orders/{id}"} = check(get)
  end

  test "a document whose paths is not a map is not added to" do
    pipeline = pipeline([methods(["GET"]), template("/v1/x")])

    assert {:skip, "the document's paths is not a map; fix it first"} =
             AddPipeline.check(%{"paths" => []}, pipeline, Contract.of(pipeline), @scope)

    assert {:ok, [{"/x", "get", _op}]} =
             AddPipeline.check(%{"openapi" => "3.1.0"}, pipeline, Contract.of(pipeline), @scope)
  end

  test "source/3 gives the text with the operations added, as written" do
    definition = %{
      id: Ecto.UUID.generate(),
      source: @source,
      document: document(),
      hosts: [@host],
      reverse_site_id: nil,
      base_path: "/v1"
    }

    pipeline = pipeline([methods(["POST"]), template("/v1/orders")], %{name: "Create order"})

    assert {:ok, text, ["POST /orders"]} = AddPipeline.source(definition, pipeline, @source)
    assert String.starts_with?(text, @source)

    assert {:ok, %{"paths" => %{"/orders" => %{"post" => %{"operationId" => "Create order"}}}}, _} =
             YamlSource.read(text)

    # The editor's text, not the saved one, when they differ.
    edited = String.replace(@source, "title: Shop", "title: Shop  # edited")
    assert {:ok, text, _keys} = AddPipeline.source(definition, pipeline, edited)
    assert text =~ "# edited"

    assert {:error, "the document does not read" <> _} =
             AddPipeline.source(definition, pipeline, "paths: [")

    assert {:error, "the document's paths is not a map" <> _} =
             AddPipeline.source(definition, pipeline, "openapi: 3.1.0\npaths: []\n")
  end
end
