defmodule AlterneraProxy.Search.QueryEncoderTest do
  use ExUnit.Case, async: true
  alias AlterneraProxy.Search.QueryEncoder

  describe "encode/1 and decode/1" do
    test "encodes and decodes simple query" do
      query = %{
        "combinator" => "and",
        "conditions" => [
          %{"field" => "method", "operator" => "eq", "value" => "POST", "not" => false}
        ],
        "groups" => [],
        "not" => false
      }

      encoded = QueryEncoder.encode(query)
      assert {:ok, ^query} = QueryEncoder.decode(encoded)
    end

    test "encodes and decodes complex query with nested groups" do
      query = %{
        "combinator" => "and",
        "conditions" => [
          %{"field" => "url", "operator" => "contains", "value" => "/api/", "not" => false}
        ],
        "groups" => [
          %{
            "combinator" => "or",
            "conditions" => [
              %{"field" => "status_code", "operator" => "eq", "value" => "200", "not" => false},
              %{"field" => "status_code", "operator" => "eq", "value" => "201", "not" => false}
            ],
            "groups" => [],
            "not" => false
          }
        ],
        "not" => false
      }

      encoded = QueryEncoder.encode(query)
      assert {:ok, ^query} = QueryEncoder.decode(encoded)
    end

    test "handles empty query" do
      query = %{
        "combinator" => "and",
        "conditions" => [],
        "groups" => [],
        "not" => false
      }

      encoded = QueryEncoder.encode(query)
      assert {:ok, ^query} = QueryEncoder.decode(encoded)
    end

    test "returns error for invalid base64" do
      assert {:error, :invalid_query} = QueryEncoder.decode("not-valid-base64!!!")
    end

    test "returns error for invalid JSON" do
      invalid = Base.url_encode64("{invalid json")
      assert {:error, :invalid_query} = QueryEncoder.decode(invalid)
    end
  end

  describe "URL size reduction" do
    test "abbreviated keys reduce URL size" do
      query = %{
        "combinator" => "and",
        "conditions" => [
          %{"field" => "method", "operator" => "eq", "value" => "POST", "not" => false}
        ],
        "groups" => [],
        "not" => false
      }

      # Old format (full keys)
      old_encoded = query |> Jason.encode!() |> Base.url_encode64()

      # New format (abbreviated keys)
      new_encoded = QueryEncoder.encode(query)

      # New format should be shorter
      assert byte_size(new_encoded) < byte_size(old_encoded)
    end

    test "complex queries benefit more from abbreviation" do
      query = %{
        "combinator" => "and",
        "conditions" =>
          Enum.map(1..5, fn i ->
            %{"field" => "url", "operator" => "contains", "value" => "test#{i}", "not" => false}
          end),
        "groups" => [],
        "not" => false
      }

      # Old format
      old_encoded = query |> Jason.encode!() |> Base.url_encode64()

      # New format
      new_encoded = QueryEncoder.encode(query)

      # Calculate reduction percentage
      reduction = (1 - byte_size(new_encoded) / byte_size(old_encoded)) * 100

      # Should have at least 25% reduction (realistic threshold)
      assert reduction > 25
    end
  end
end
