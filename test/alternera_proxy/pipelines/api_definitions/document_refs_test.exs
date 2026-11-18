defmodule AlterneraProxy.Pipelines.ApiDefinitions.DocumentRefsTest do
  @moduledoc """
  `DocumentRefs.references/1` reads a registry reference at every schema
  position of an OpenAPI document, `responses.default` among them, and in
  fields it does not model (extensions), none inside examples or links;
  `misplaced/1` lists one that stands in for an OpenAPI object.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.ApiDefinitions.DocumentRefs

  defp ref(name), do: %{"$ref" => "registry:" <> name}
  defp json(schema), do: %{"application/json" => %{"schema" => schema}}

  test "finds a reference at each schema position" do
    operation = %{
      "parameters" => [%{"name" => "q", "in" => "query", "schema" => ref("a/Param")}],
      "requestBody" => %{"content" => json(ref("a/Body"))},
      "responses" => %{
        "200" => %{
          "headers" => %{"X-Next" => %{"schema" => ref("a/Header")}},
          "content" => json(%{"type" => "object", "properties" => %{"default" => ref("a/Prop")}})
        },
        "default" => %{"content" => json(ref("a/Error"))},
        "x-note" => %{"content" => json(ref("a/Extension"))}
      },
      "x-operation-note" => %{"schema" => ref("a/OperationExtension")},
      "callbacks" => %{
        "done" => %{
          "{$request.body#/url}" => %{
            "post" => %{"requestBody" => %{"content" => json(ref("a/Callback"))}}
          }
        }
      }
    }

    document = %{
      "openapi" => "3.1.0",
      "paths" => %{
        "/x" => %{
          "parameters" => [%{"name" => "p", "in" => "path", "schema" => ref("a/PathParam")}],
          "post" => operation
        },
        "x-extra" => %{"get" => %{"responses" => %{"200" => ref("a/PathsExtension")}}}
      },
      "webhooks" => %{
        "ping" => %{"post" => %{"requestBody" => %{"content" => json(ref("a/Hook"))}}}
      },
      "components" => %{
        "schemas" => %{"Local" => %{"allOf" => [ref("a/Component")]}},
        "responses" => %{"examples" => %{"content" => json(ref("a/NamedExamples"))}},
        "parameters" => %{"p" => %{"content" => json(ref("a/ParamContent"))}},
        "requestBodies" => %{"b" => %{"content" => json(ref("a/RequestBody"))}},
        "headers" => %{"h" => %{"schema" => ref("a/ComponentHeader")}},
        "pathItems" => %{
          "i" => %{"get" => %{"responses" => %{"default" => %{"content" => json(ref("a/Item"))}}}}
        },
        "examples" => %{"e" => %{"value" => ref("a/ComponentExample")}},
        "links" => %{"l" => %{"x-target" => ref("a/ComponentLink")}}
      }
    }

    assert DocumentRefs.references(document) ==
             Enum.sort(~w(a/Body a/Callback a/Component a/ComponentHeader a/Error a/Extension
                          a/Header a/Hook a/Item a/NamedExamples a/OperationExtension a/Param
                          a/ParamContent a/PathParam a/PathsExtension a/Prop a/RequestBody))
  end

  test "leaves a media type's examples and an encoding's headers to their kinds" do
    media = %{
      "schema" => %{"type" => "object"},
      "example" => ref("a/Example"),
      "examples" => %{"one" => %{"value" => ref("a/Examples")}},
      "encoding" => %{"file" => %{"headers" => %{"X-Part" => %{"schema" => ref("a/Part")}}}}
    }

    document = %{
      "paths" => %{"/x" => %{"put" => %{"requestBody" => %{"content" => %{"m/x" => media}}}}}
    }

    assert DocumentRefs.references(document) == ["a/Part"]
  end

  test "lists a registry reference that stands in for an OpenAPI object, apart" do
    document = %{
      "paths" => %{
        "/x" => %{
          "parameters" => [ref("a/Param")],
          "get" => %{
            "requestBody" => ref("a/Body"),
            "responses" => %{
              "default" => ref("a/Error"),
              "200" => %{"headers" => %{"h" => ref("a/H")}}
            }
          }
        },
        "/y" => ref("a/Item"),
        "/z" => %{"$ref" => "#/components/pathItems/z"}
      }
    }

    assert DocumentRefs.references(document) == []

    assert DocumentRefs.misplaced(document) == [
             {"header", "a/H"},
             {"parameter", "a/Param"},
             {"path item", "a/Item"},
             {"request body", "a/Body"},
             {"response", "a/Error"}
           ]
  end

  test "reads nothing from what is not a document" do
    assert DocumentRefs.references(nil) == []
    assert DocumentRefs.misplaced(nil) == []
    assert DocumentRefs.references(%{"paths" => []}) == []
  end
end
