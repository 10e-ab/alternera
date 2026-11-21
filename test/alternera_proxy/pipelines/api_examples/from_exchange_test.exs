defmodule AlterneraProxy.Pipelines.ApiExamples.FromExchangeTest do
  @moduledoc """
  Save as example's scenario (`ApiExamples.FromExchange`): what of a
  request and its response an example takes, and what it leaves out.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.DataMasker
  alias AlterneraProxy.Pipelines.ApiDefinitions.Compile
  alias AlterneraProxy.Pipelines.ApiExamples.FromExchange

  @document %{
    "openapi" => "3.1.0",
    "info" => %{"title" => "Orders", "version" => "1"},
    "paths" => %{
      "/orders/{id}" => %{
        "parameters" => [
          %{"name" => "id", "in" => "path", "required" => true, "schema" => %{"type" => "string"}}
        ],
        "put" => %{
          "parameters" => [
            %{"name" => "dry", "in" => "query", "schema" => %{"type" => "boolean"}},
            %{"name" => "X-Trace", "in" => "header", "schema" => %{"type" => "string"}},
            %{"name" => "Authorization", "in" => "header", "schema" => %{"type" => "string"}},
            %{"name" => "session", "in" => "cookie", "schema" => %{"type" => "string"}}
          ],
          "requestBody" => %{
            "content" => %{
              "application/json" => %{"schema" => %{"type" => "object"}},
              "application/octet-stream" => %{}
            }
          },
          "responses" => %{
            "200" => %{
              "description" => "Saved",
              "headers" => %{"X-Rate" => %{"schema" => %{"type" => "integer"}}},
              "content" => %{"application/json" => %{"schema" => %{"type" => "object"}}}
            }
          }
        }
      }
    }
  }

  setup do
    {:ok, compiled} =
      Compile.compile(
        %{name: "Orders", revision: 1, base_path: "/v1", document: @document},
        fn _name -> :error end
      )

    {:ok, compiled: compiled}
  end

  defp exchange(overrides \\ %{}) do
    Map.merge(
      %{
        method: "PUT",
        path: "/v1/orders/o%201",
        query: [{"dry", "true"}, {"utm", "x"}],
        headers: [
          {"Content-Type", "application/json"},
          {"x-trace", "t-1"},
          {"Authorization", "Bearer secret"},
          {"Cookie", "session=s1"},
          {"User-Agent", "curl"}
        ],
        body: ~s({"sku":"a-1","card":"#{DataMasker.mask_value()}","lines":[1,"masked:0123abcd"]}),
        response: %{
          status: 200,
          headers: [{"content-type", "application/json"}, {"X-Rate", "9"}, {"Set-Cookie", "a=b"}],
          body: ~s({"id":"o 1"})
        }
      },
      overrides
    )
  end

  test "takes what the operation declares and lists the rest", %{compiled: compiled} do
    assert {:ok, %{operation: "PUT /orders/{id}", body: body, left_out: left_out}} =
             FromExchange.scenario(compiled, exchange())

    assert body["summary"] == "Recorded PUT /v1/orders/o%201 (200)"

    assert body["request"] == %{
             "path" => %{"id" => "o 1"},
             "query" => %{"dry" => "true"},
             "headers" => %{"X-Trace" => "t-1"},
             "body" => %{
               "mediaType" => "application/json",
               "value" => %{"sku" => "a-1", "lines" => [1]}
             }
           }

    assert body["responses"] == [
             %{
               "status" => "200",
               "mediaType" => "application/json",
               "value" => %{"id" => "o 1"},
               "headers" => %{"X-Rate" => "9"}
             }
           ]

    assert left_out == [
             "header Authorization (never taken)",
             "header Cookie (never taken)",
             "query parameter utm (the operation does not declare it)",
             "the request body at $.card (masked)",
             "the request body at $.lines[1] (masked)"
           ]
  end

  test "a masked header the tenant names, and a masked query value, are left out",
       %{compiled: compiled} do
    exchange = exchange(%{query: [{"dry", DataMasker.mask_value()}]})

    assert {:ok, %{body: body, left_out: left_out}} =
             FromExchange.scenario(compiled, exchange, ["X-TRACE"])

    refute Map.has_key?(body["request"], "headers")
    refute Map.has_key?(body["request"], "query")
    assert "query parameter dry (masked)" in left_out
  end

  test "outside the base path, or no operation, is refused", %{compiled: compiled} do
    assert {:error, "/orders/o-1 is outside the definition's base path /v1"} =
             FromExchange.scenario(compiled, exchange(%{path: "/orders/o-1"}))

    assert {:error, "DELETE /orders/o-1 is no operation of the definition"} =
             FromExchange.scenario(
               compiled,
               exchange(%{method: "delete", path: "/v1/orders/o-1"})
             )
  end

  test "a body that is not text, or JSON that does not parse, is left out",
       %{compiled: compiled} do
    exchange =
      exchange(%{
        body: <<0xFF, 0xFE>>,
        headers: [{"content-type", "application/octet-stream"}],
        response: %{status: 200, headers: [{"content-type", "application/json"}], body: "{"}
      })

    assert {:ok, %{body: body, left_out: left_out}} = FromExchange.scenario(compiled, exchange)
    refute Map.has_key?(body["request"], "body")
    assert body["responses"] == [%{"status" => "200"}]
    assert "the request body (not text)" in left_out
    assert "the response body (not valid JSON under application/json)" in left_out
  end

  test "a body of a type the operation does not list is left out, and named",
       %{compiled: compiled} do
    exchange =
      exchange(%{
        headers: [{"content-type", "text/plain"}],
        body: "hello",
        response: %{status: 200, headers: [{"content-type", "text/html"}], body: "<p>ok</p>"}
      })

    assert {:ok, %{body: body, left_out: left_out}} = FromExchange.scenario(compiled, exchange)
    refute Map.has_key?(body["request"], "body")
    assert body["responses"] == [%{"status" => "200"}]
    assert "the request body (the operation takes none as text/plain)" in left_out
    assert "the response body (response 200 has no content as text/html)" in left_out
  end

  test "a status is written as the document keys the response that describes it",
       %{compiled: compiled} do
    compiled =
      update_in(compiled, ["operations", Access.at(0), "responses"], fn responses ->
        Map.put(responses, "4XX", %{"description" => "Refused"})
      end)

    exchange = exchange(%{response: %{status: 409, headers: [], body: nil}})

    assert {:ok, %{body: %{"responses" => [%{"status" => "4XX"}]}}} =
             FromExchange.scenario(compiled, exchange)
  end

  test "a body sent without a content type is named so", %{compiled: compiled} do
    exchange =
      exchange(%{
        headers: [],
        body: ~s({"note": "x"}),
        response: %{status: 200, headers: [], body: "{}"}
      })

    assert {:ok, %{left_out: left_out}} = FromExchange.scenario(compiled, exchange)
    assert "the request body (the request names no content type)" in left_out
    assert "the response body (the response names no content type)" in left_out
  end
end
