defmodule AlterneraProxy.Pipelines.ApiDefinitions.ExampleExpectTest do
  @moduledoc """
  The Expected panel's checks (`ApiDefinitions.ExampleExpect`): a Try's
  response held against what its example lists and its operation's schemas.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.ApiDefinitions.Compile
  alias AlterneraProxy.Pipelines.ApiDefinitions.ExampleExpect

  @document %{
    "openapi" => "3.1.0",
    "info" => %{"title" => "Orders", "version" => "1"},
    "paths" => %{
      "/orders/{id}" => %{
        "get" => %{
          "responses" => %{
            "200" => %{
              "description" => "An order",
              "content" => %{
                "application/json" => %{
                  "schema" => %{
                    "type" => "object",
                    "required" => ["id"],
                    "properties" => %{"id" => %{"type" => "string"}}
                  }
                }
              }
            },
            "4XX" => %{
              "description" => "Refused",
              "content" => %{"application/problem+json" => %{"schema" => %{"type" => "object"}}}
            }
          }
        }
      }
    }
  }

  setup do
    {:ok, compiled} =
      Compile.compile(
        %{name: "Orders", revision: 1, base_path: nil, document: @document},
        fn _name -> :error end
      )

    {:ok, compiled: compiled}
  end

  defp expected(compiled, responses),
    do:
      ExampleExpect.expected(compiled, %{
        operation: "GET /orders/{id}",
        body: %{"responses" => responses}
      })

  defp response(status, content_type, body),
    do: %{status: status, content_type: content_type, body: body}

  defp by_check(checks), do: Map.new(checks, &{&1.check, &1})

  test "a response like the example's passes every check", %{compiled: compiled} do
    expected =
      expected(compiled, [
        %{"status" => 200, "mediaType" => "application/json", "value" => %{"id" => "o-1"}}
      ])

    checks =
      ExampleExpect.compare(
        expected,
        response(200, "application/json; charset=utf-8", ~s({"id":"o-1"}))
      )

    assert Enum.map(checks, & &1.check) == [:status, :content_type, :schema, :value]
    assert Enum.map(checks, & &1.outcome) == [:pass, :pass, :pass, :info]
    assert by_check(checks).value.text == "The body is the example's value"
  end

  test "another status, content type, shape and value each say so", %{compiled: compiled} do
    expected =
      expected(compiled, [
        %{"status" => "200", "mediaType" => "application/json", "value" => %{"id" => "o-1"}},
        %{"status" => "4XX", "mediaType" => "application/problem+json"}
      ])

    checks = by_check(ExampleExpect.compare(expected, response(500, "text/plain", "boom")))
    assert checks.status.outcome == :fail
    assert checks.status.text == "Status 500 is not one the example lists (200, 4XX)"
    assert Map.keys(checks) == [:status]

    checks = by_check(ExampleExpect.compare(expected, response(404, "text/html", "<p>")))
    assert checks.status.text == "Status 404 is expected (as 4XX)"
    assert checks.content_type.outcome == :fail
    assert checks.content_type.text =~ "not one listed (application/problem+json)"

    checks =
      by_check(
        ExampleExpect.compare(
          expected,
          response(200, "application/json", ~s({"id":7,"extra":true}))
        )
      )

    assert checks.schema.outcome == :fail
    assert checks.schema.text =~ "does not fit the operation's schema (1 place; $.id"
    assert checks.value.outcome == :info

    assert checks.value.text ==
             "The body differs from the example's value at 2 places ($.extra, $.id)"
  end

  test "a body that is not JSON under a JSON type fails the schema", %{compiled: compiled} do
    expected = expected(compiled, [%{"status" => "200", "mediaType" => "application/json"}])
    checks = by_check(ExampleExpect.compare(expected, response(200, "application/json", "{")))
    assert checks.schema == %{check: :schema, outcome: :fail, text: "The body is not valid JSON"}
    refute Map.has_key?(checks, :value)
  end

  test "lists compare by place; a text value compares as written", %{compiled: compiled} do
    expected =
      expected(compiled, [
        %{"status" => "200", "mediaType" => "application/json", "value" => [1, 2, 3, 4, 5]}
      ])

    checks = by_check(ExampleExpect.compare(expected, response(200, "application/json", "[1.0]")))

    assert checks.value.text ==
             "The body differs from the example's value at 4 places ($[1], $[2], $[3], …)"

    expected =
      expected(compiled, [
        %{"status" => "200", "mediaType" => "text/plain", "serializedValue" => "ok"}
      ])

    checks = by_check(ExampleExpect.compare(expected, response(200, "text/plain", "ok")))
    assert checks.value.text == "The body is the example's, as written"
    refute Map.has_key?(checks, :schema)
  end

  test "an example with no responses, or no definition, checks what it can" do
    assert ExampleExpect.compare(expected(nil, []), response(200, nil, "")) == []

    expected = expected(nil, [%{"status" => "default", "mediaType" => "application/json"}])
    checks = by_check(ExampleExpect.compare(expected, response(503, nil, "")))
    assert checks.status.text == "Status 503 is expected (as default)"
    assert checks.content_type.text == "No content type, where one of application/json is listed"
    refute Map.has_key?(checks, :schema)
  end
end
