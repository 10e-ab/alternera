defmodule AlterneraProxy.Pipelines.ApiDefinitions.ReadWriteOnlyTest do
  @moduledoc """
  A body schema as one direction sees it (`ApiDefinitions.ReadWriteOnly`),
  and `Compile` applying it to request bodies and responses.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.ApiDefinitions.Compile
  alias AlterneraProxy.Pipelines.ApiDefinitions.ReadWriteOnly
  alias AlterneraProxy.Plugin.Provisional.JsonSchema

  @pet %{
    "type" => "object",
    "required" => ["id", "password", "name"],
    "properties" => %{
      "id" => %{"type" => "string", "readOnly" => true},
      "password" => %{"type" => "string", "writeOnly" => true},
      "name" => %{"type" => "string"}
    }
  }

  test "a request drops required readOnly names, a response writeOnly ones" do
    assert ReadWriteOnly.for_direction(@pet, :request)["required"] == ["password", "name"]
    assert ReadWriteOnly.for_direction(@pet, :response)["required"] == ["id", "name"]
  end

  test "an emptied required goes, and nested objects and $defs are walked" do
    schema = %{
      "type" => "object",
      "properties" => %{
        "owner" => %{
          "type" => "object",
          "required" => ["id"],
          "properties" => %{"id" => %{"readOnly" => true}}
        },
        "pets" => %{"type" => "array", "items" => %{"$ref" => "#/$defs/Pet"}}
      },
      "$defs" => %{"Pet" => @pet},
      "default" => %{"required" => ["id"], "properties" => %{"id" => %{"readOnly" => true}}}
    }

    request = ReadWriteOnly.for_direction(schema, :request)
    refute Map.has_key?(request["properties"]["owner"], "required")
    assert request["$defs"]["Pet"]["required"] == ["password", "name"]
    # Data under default, const, enum and examples is left as it is.
    assert request["default"] == schema["default"]
  end

  test "a property marked by the schema it refers to" do
    schema = %{
      "type" => "object",
      "required" => ["id", "embedded"],
      "properties" => %{
        "id" => %{"$ref" => "#/$defs/Id"},
        "embedded" => %{"$ref" => "registry:shop/Stamp"}
      },
      "$defs" => %{
        "Id" => %{"type" => "string", "readOnly" => true},
        "registry:shop/Stamp" => %{"$id" => "registry:shop/Stamp", "readOnly" => true}
      }
    }

    refute Map.has_key?(ReadWriteOnly.for_direction(schema, :request), "required")
    assert ReadWriteOnly.for_direction(schema, :response)["required"] == ["id", "embedded"]
  end

  test "Compile makes request bodies and responses each as their direction sees them" do
    document = %{
      "openapi" => "3.1.0",
      "info" => %{"title" => "Pets", "version" => "1"},
      "paths" => %{
        "/pets" => %{
          "post" => %{
            "requestBody" => %{
              "content" => %{
                "application/json" => %{"schema" => %{"$ref" => "#/components/schemas/Pet"}}
              }
            },
            "responses" => %{
              "201" => %{
                "description" => "made",
                "content" => %{
                  "application/json" => %{"schema" => %{"$ref" => "#/components/schemas/Pet"}}
                }
              }
            }
          }
        }
      },
      "components" => %{"schemas" => %{"Pet" => @pet}}
    }

    {:ok, %{"operations" => [operation]}} =
      Compile.compile(
        %{name: "Pets", revision: 1, base_path: nil, document: document},
        fn _name -> :error end
      )

    request = operation["request_body"]["content"]["application/json"]
    response = operation["responses"]["201"]["content"]["application/json"]

    assert JsonSchema.run(request, %{"name" => "Rex", "password" => "p"}) == :ok
    assert {:error, [_]} = JsonSchema.run(request, %{"name" => "Rex"})
    assert JsonSchema.run(response, %{"id" => "p1", "name" => "Rex"}) == :ok
    assert {:error, [_]} = JsonSchema.run(response, %{"name" => "Rex"})
  end

  test "a property named like a data keyword is walked" do
    schema = %{
      "type" => "object",
      "properties" => %{
        "example" => %{
          "type" => "object",
          "required" => ["id", "text"],
          "properties" => %{"id" => %{"readOnly" => true}, "text" => %{}}
        }
      }
    }

    walked = ReadWriteOnly.for_direction(schema, :request)
    assert walked["properties"]["example"]["required"] == ["text"]
  end

  test "a mark behind a $ref chain, an allOf or a nullable anyOf counts" do
    schema = %{
      "type" => "object",
      "required" => ["a", "b", "c", "d", "name"],
      "properties" => %{
        "a" => %{"$ref" => "#/$defs/Alias"},
        "b" => %{"allOf" => [%{"$ref" => "#/$defs/Id"}], "description" => "b"},
        "c" => %{"anyOf" => [%{"$ref" => "#/$defs/Id"}, %{"type" => "null"}]},
        "d" => %{"oneOf" => [%{"$ref" => "#/$defs/Id"}, %{"type" => "string"}]},
        "name" => %{"type" => "string"}
      },
      "$defs" => %{
        "Id" => %{"type" => "string", "readOnly" => true},
        "Alias" => %{"$ref" => "#/$defs/Id"}
      }
    }

    assert ReadWriteOnly.for_direction(schema, :request)["required"] == ["d", "name"]
  end

  test "a required in one allOf part loses names another part marks" do
    schema = %{
      "allOf" => [%{"$ref" => "#/$defs/NewPet"}, %{"required" => ["id", "name"]}],
      "required" => ["id"],
      "$defs" => %{
        "NewPet" => %{
          "type" => "object",
          "properties" => %{"id" => %{"readOnly" => true}, "name" => %{}}
        }
      }
    }

    walked = ReadWriteOnly.for_direction(schema, :request)
    refute Map.has_key?(walked, "required")
    assert [_ref, %{"required" => ["name"]}] = walked["allOf"]
    assert JsonSchema.run(walked, %{"name" => "Rex"}) == :ok
    assert {:error, [_]} = JsonSchema.run(walked, %{})
  end

  test "a $ref cycle ends" do
    schema = %{
      "type" => "object",
      "required" => ["a"],
      "properties" => %{"a" => %{"$ref" => "#/$defs/Loop"}},
      "$defs" => %{"Loop" => %{"$ref" => "#/$defs/Loop"}}
    }

    assert ReadWriteOnly.for_direction(schema, :request)["required"] == ["a"]
  end
end
