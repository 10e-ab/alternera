defmodule AlterneraProxy.Pipelines.ApiDefinitions.CompileTest do
  @moduledoc """
  An API definition compiled for a Validate API definition step
  (`ApiDefinitions.Compile`): parameters merged and defaulted, bodies and
  responses by media type, and every schema self-contained.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.ApiDefinitions.Compile
  alias AlterneraProxy.Plugin.Provisional.JsonSchema

  @no_registry &__MODULE__.no_registry/1
  def no_registry(_name), do: :error

  defp compile!(paths, components, lookup \\ @no_registry) do
    document = %{
      "openapi" => "3.1.0",
      "info" => %{"title" => "Shop", "version" => "1"},
      "paths" => paths,
      "components" => components
    }

    {:ok, compiled} =
      Compile.compile(%{name: "Shop", revision: 2, base_path: "/v1", document: document}, lookup)

    compiled
  end

  test "an operation's parameters: the operation's win, defaults filled, ignored ones dropped" do
    compiled =
      compile!(
        %{
          "/orders/{id}" => %{
            "parameters" => [
              %{"name" => "id", "in" => "path", "schema" => %{"type" => "string"}},
              %{"name" => "trace", "in" => "header", "schema" => %{"type" => "string"}}
            ],
            "get" => %{
              "parameters" => [
                %{
                  "name" => "id",
                  "in" => "path",
                  "required" => true,
                  "schema" => %{"type" => "integer"}
                },
                %{"name" => "Accept", "in" => "header", "schema" => %{"type" => "string"}},
                %{"name" => "session", "in" => "cookie", "schema" => %{"type" => "string"}},
                %{"$ref" => "#/components/parameters/Page"}
              ],
              "responses" => %{"200" => %{"description" => "ok"}}
            }
          }
        },
        %{
          "parameters" => %{
            "Page" => %{"name" => "page", "in" => "query", "schema" => %{"type" => "integer"}}
          }
        }
      )

    assert %{"name" => "Shop", "revision" => 2, "base_path" => "/v1", "operations" => [operation]} =
             compiled

    assert operation["method"] == "GET"
    assert operation["path"] == "/orders/{id}"

    by_name = Map.new(operation["parameters"], &{&1["name"], &1})
    assert Map.keys(by_name) |> Enum.sort() == ["id", "page", "session", "trace"]
    assert by_name["id"]["schema"]["type"] == "integer"
    assert by_name["id"]["required"] == true
    assert %{"style" => "form", "explode" => true, "required" => false} = by_name["page"]
    assert %{"style" => "simple", "explode" => false} = by_name["trace"]
    assert %{"in" => "cookie", "style" => "form", "explode" => true} = by_name["session"]
  end

  test "a parameter or header given by content names its media type; one by schema does not" do
    json = %{"application/json" => %{"schema" => %{"type" => "object"}}}

    %{"operations" => [operation]} =
      compile!(
        %{
          "/orders" => %{
            "get" => %{
              "parameters" => [
                %{"name" => "where", "in" => "query", "content" => json},
                %{"name" => "page", "in" => "query", "schema" => %{"type" => "integer"}}
              ],
              "responses" => %{
                "200" => %{
                  "description" => "ok",
                  "headers" => %{
                    "X-Dims" => %{"schema" => %{"type" => "object"}, "explode" => true},
                    "X-Meta" => %{"content" => json}
                  }
                }
              }
            }
          }
        },
        %{}
      )

    by_name = Map.new(operation["parameters"], &{&1["name"], &1})
    assert by_name["where"]["content"] == "application/json"
    refute Map.has_key?(by_name["page"], "content")

    headers = Map.new(operation["responses"]["200"]["headers"], &{&1["name"], &1})
    assert %{"explode" => true} = headers["X-Dims"]
    refute Map.has_key?(headers["X-Dims"], "content")
    assert %{"explode" => false, "content" => "application/json"} = headers["X-Meta"]
  end

  test "component schemas are embedded and referred to inside the schema" do
    compiled =
      compile!(
        %{
          "/orders" => %{
            "post" => %{
              "requestBody" => %{
                "required" => true,
                "content" => %{
                  "application/json" => %{"schema" => %{"$ref" => "#/components/schemas/Order"}}
                }
              },
              "responses" => %{
                "201" => %{
                  "description" => "created",
                  "headers" => %{
                    "Location" => %{"required" => true, "schema" => %{"type" => "string"}},
                    "Content-Type" => %{"schema" => %{"type" => "string"}}
                  },
                  "content" => %{"application/json" => %{"schema" => %{"type" => "object"}}}
                }
              }
            }
          }
        },
        %{
          "schemas" => %{
            "Order" => %{
              "type" => "object",
              "required" => ["lines"],
              "properties" => %{
                "lines" => %{
                  "type" => "array",
                  "items" => %{"$ref" => "#/components/schemas/Line"}
                }
              }
            },
            "Line" => %{"type" => "object", "required" => ["sku"]},
            "Unused" => %{"type" => "string"}
          }
        }
      )

    [operation] = compiled["operations"]

    assert %{"required" => true, "content" => %{"application/json" => schema}} =
             operation["request_body"]

    assert schema["$ref"] == "#/$defs/openapi:Order"
    assert schema["$schema"] == "https://json-schema.org/draft/2020-12/schema"
    assert Map.keys(schema["$defs"]) |> Enum.sort() == ["openapi:Line", "openapi:Order"]

    assert :ok = JsonSchema.validate(schema, %{"lines" => [%{"sku" => "a"}]})
    assert {:error, [_ | _]} = JsonSchema.validate(schema, %{"lines" => [%{}]})

    assert [%{"name" => "Location", "required" => true}] =
             operation["responses"]["201"]["headers"]
  end

  test "a registry reference resolves through the lookup, a missing one names the operation" do
    lookup = fn
      "shop/Order" -> {:ok, %{"type" => "object", "required" => ["id"]}}
      _other -> :error
    end

    paths = fn ref ->
      %{
        "/orders" => %{
          "get" => %{
            "responses" => %{
              "200" => %{
                "description" => "ok",
                "content" => %{"application/json" => %{"schema" => %{"$ref" => ref}}}
              }
            }
          }
        }
      }
    end

    [operation] = compile!(paths.("registry:shop/Order"), %{}, lookup)["operations"]
    schema = operation["responses"]["200"]["content"]["application/json"]
    assert {:error, _} = JsonSchema.validate(schema, %{})
    assert :ok = JsonSchema.validate(schema, %{"id" => 1})

    document = %{"openapi" => "3.1.0", "paths" => paths.("registry:shop/Nope")}

    assert {:error, "GET /orders: no schema named shop/Nope in the registry"} =
             Compile.compile(
               %{name: "Shop", revision: 1, base_path: nil, document: document},
               lookup
             )

    document = %{"openapi" => "3.1.0", "paths" => paths.("#/components/schemas/Gone")}

    assert {:error, "GET /orders: a schema refers to #/components/schemas/Gone" <> _} =
             Compile.compile(
               %{name: "Shop", revision: 1, base_path: nil, document: document},
               lookup
             )
  end
end
