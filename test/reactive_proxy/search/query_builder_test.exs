defmodule ReactiveProxy.Search.QueryBuilderTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxy.Search.QueryBuilder
  alias ReactiveProxy.Search.QueryHelper, as: QueryHelperDefault

  describe "validate_query/1" do
    test "validates a simple valid query" do
      query = %{
        "combinator" => "and",
        "conditions" => [
          %{"field" => "url", "operator" => "contains", "value" => "google.com"}
        ]
      }

      assert {:ok, :valid} = QueryBuilder.validate_query(query)
    end

    test "validates a query with multiple conditions" do
      query = %{
        "combinator" => "and",
        "conditions" => [
          %{"field" => "url", "operator" => "contains", "value" => "google.com"},
          %{"field" => "method", "operator" => "eq", "value" => "POST"},
          %{"field" => "status_code", "operator" => "gte", "value" => "400"}
        ]
      }

      assert {:ok, :valid} = QueryBuilder.validate_query(query)
    end

    test "validates a query with nested groups" do
      query = %{
        "combinator" => "and",
        "conditions" => [
          %{"field" => "url", "operator" => "contains", "value" => "google.com"}
        ],
        "groups" => [
          %{
            "combinator" => "or",
            "conditions" => [
              %{"field" => "method", "operator" => "eq", "value" => "POST"},
              %{"field" => "method", "operator" => "eq", "value" => "PUT"}
            ]
          }
        ]
      }

      assert {:ok, :valid} = QueryBuilder.validate_query(query)
    end

    test "rejects query with invalid combinator" do
      query = %{
        "combinator" => "invalid",
        "conditions" => []
      }

      assert {:error, errors} = QueryBuilder.validate_query(query)
      assert "Invalid combinator: invalid. Must be 'and' or 'or'" in errors
    end

    test "rejects query with missing field" do
      query = %{
        "combinator" => "and",
        "conditions" => [
          %{"operator" => "contains", "value" => "test"}
        ]
      }

      assert {:error, errors} = QueryBuilder.validate_query(query)
      assert "Condition must have a field" in errors
    end

    test "rejects query with invalid field" do
      query = %{
        "combinator" => "and",
        "conditions" => [
          %{"field" => "invalid_field", "operator" => "eq", "value" => "test"}
        ]
      }

      assert {:error, errors} = QueryBuilder.validate_query(query)
      assert "Invalid field: invalid_field" in errors
    end

    test "rejects query with missing operator" do
      query = %{
        "combinator" => "and",
        "conditions" => [
          %{"field" => "url", "value" => "test"}
        ]
      }

      assert {:error, errors} = QueryBuilder.validate_query(query)
      assert "Condition must have an operator" in errors
    end
  end

  describe "build_query/2" do
    test "builds query with simple URL contains condition" do
      query_structure = %{
        "combinator" => "and",
        "conditions" => [
          %{"field" => "url", "operator" => "contains", "value" => "google.com"}
        ]
      }

      assert {:ok, query} = QueryBuilder.build_query(HttpExchange, query_structure)
      assert %Ash.Query{} = query
    end

    test "builds query with method equals condition" do
      query_structure = %{
        "combinator" => "and",
        "conditions" => [
          %{"field" => "method", "operator" => "eq", "value" => "POST"}
        ]
      }

      assert {:ok, query} = QueryBuilder.build_query(HttpExchange, query_structure)
      assert %Ash.Query{} = query
    end

    test "response time conditions are entered in milliseconds and compared in microseconds" do
      query_structure = %{
        "combinator" => "and",
        "conditions" => [
          %{"field" => "response_time_us", "operator" => "gt", "value" => "500"}
        ]
      }

      assert {:ok, query} = QueryBuilder.build_query(HttpExchange, query_structure)
      filter = query.filter |> inspect() |> String.replace(~r/\e\[[\d;]*m/, "")
      assert filter =~ "response_time_us > 500000"
      refute filter =~ "response_time_us > 500)"
    end

    test "builds query with status code greater than condition" do
      query_structure = %{
        "combinator" => "and",
        "conditions" => [
          %{"field" => "status_code", "operator" => "gte", "value" => "400"}
        ]
      }

      assert {:ok, query} = QueryBuilder.build_query(HttpExchange, query_structure)
      assert %Ash.Query{} = query
    end

    test "builds query with multiple AND conditions" do
      query_structure = %{
        "combinator" => "and",
        "conditions" => [
          %{"field" => "method", "operator" => "eq", "value" => "POST"},
          %{"field" => "status_code", "operator" => "gte", "value" => "400"},
          %{"field" => "url", "operator" => "contains", "value" => "api"}
        ]
      }

      assert {:ok, query} = QueryBuilder.build_query(HttpExchange, query_structure)
      assert %Ash.Query{} = query
    end

    test "builds query with OR combinator" do
      query_structure = %{
        "combinator" => "or",
        "conditions" => [
          %{"field" => "method", "operator" => "eq", "value" => "POST"},
          %{"field" => "method", "operator" => "eq", "value" => "PUT"}
        ]
      }

      assert {:ok, query} = QueryBuilder.build_query(HttpExchange, query_structure)
      assert %Ash.Query{} = query
    end

    test "builds query with NOT on condition" do
      query_structure = %{
        "combinator" => "and",
        "conditions" => [
          %{"field" => "url", "operator" => "contains", "value" => "google.com", "not" => true}
        ]
      }

      assert {:ok, query} = QueryBuilder.build_query(HttpExchange, query_structure)
      assert %Ash.Query{} = query
    end

    test "builds query with NOT on group" do
      query_structure = %{
        "combinator" => "and",
        "not" => true,
        "conditions" => [
          %{"field" => "method", "operator" => "eq", "value" => "POST"},
          %{"field" => "status_code", "operator" => "eq", "value" => "401"}
        ]
      }

      assert {:ok, query} = QueryBuilder.build_query(HttpExchange, query_structure)
      assert %Ash.Query{} = query
    end

    test "builds query with nested groups" do
      query_structure = %{
        "combinator" => "and",
        "conditions" => [
          %{"field" => "url", "operator" => "contains", "value" => "api"}
        ],
        "groups" => [
          %{
            "combinator" => "or",
            "conditions" => [
              %{"field" => "method", "operator" => "eq", "value" => "POST"},
              %{"field" => "method", "operator" => "eq", "value" => "PUT"}
            ]
          }
        ]
      }

      assert {:ok, query} = QueryBuilder.build_query(HttpExchange, query_structure)
      assert %Ash.Query{} = query
    end

    test "builds complex nested query" do
      # (url contains "api" AND status >= 400) OR (method = POST AND status = 401)
      query_structure = %{
        "combinator" => "or",
        "groups" => [
          %{
            "combinator" => "and",
            "conditions" => [
              %{"field" => "url", "operator" => "contains", "value" => "api"},
              %{"field" => "status_code", "operator" => "gte", "value" => "400"}
            ]
          },
          %{
            "combinator" => "and",
            "conditions" => [
              %{"field" => "method", "operator" => "eq", "value" => "POST"},
              %{"field" => "status_code", "operator" => "eq", "value" => "401"}
            ]
          }
        ]
      }

      assert {:ok, query} = QueryBuilder.build_query(HttpExchange, query_structure)
      assert %Ash.Query{} = query
    end

    test "builds query with headers contains" do
      query_structure = %{
        "combinator" => "and",
        "conditions" => [
          %{"field" => "headers", "operator" => "contains", "value" => "Authorization"}
        ]
      }

      assert {:ok, query} = QueryBuilder.build_query(HttpExchange, query_structure)
      assert %Ash.Query{} = query
    end

    test "builds query with query_params contains" do
      query_structure = %{
        "combinator" => "and",
        "conditions" => [
          %{"field" => "query_params", "operator" => "contains", "value" => "user_id"}
        ]
      }

      assert {:ok, query} = QueryBuilder.build_query(HttpExchange, query_structure)
      assert %Ash.Query{} = query
    end

    test "builds query with response_time_us greater than" do
      query_structure = %{
        "combinator" => "and",
        "conditions" => [
          %{"field" => "response_time_us", "operator" => "gt", "value" => "1000"}
        ]
      }

      assert {:ok, query} = QueryBuilder.build_query(HttpExchange, query_structure)
      assert %Ash.Query{} = query
    end

    test "builds query with method in list" do
      query_structure = %{
        "combinator" => "and",
        "conditions" => [
          %{"field" => "method", "operator" => "in", "value" => "POST,PUT,PATCH"}
        ]
      }

      assert {:ok, query} = QueryBuilder.build_query(HttpExchange, query_structure)
      assert %Ash.Query{} = query
    end

    test "builds query with status_code in list" do
      query_structure = %{
        "combinator" => "and",
        "conditions" => [
          %{"field" => "status_code", "operator" => "in", "value" => "400,401,403,404"}
        ]
      }

      assert {:ok, query} = QueryBuilder.build_query(HttpExchange, query_structure)
      assert %Ash.Query{} = query
    end

    test "returns query for nil query structure" do
      assert {:ok, query} = QueryBuilder.build_query(HttpExchange, nil)
      assert %Ash.Query{} = query
      assert query.resource == HttpExchange
    end

    test "returns query for empty map" do
      assert {:ok, query} = QueryBuilder.build_query(HttpExchange, %{})
      assert %Ash.Query{} = query
      assert query.resource == HttpExchange
    end
  end

  describe "text_scan?/1" do
    test "true for an enabled contains condition on a text field, at any depth" do
      inner = %{
        "combinator" => "or",
        "enabled" => true,
        "conditions" => [%{"field" => "headers", "operator" => "contains", "value" => "token"}],
        "groups" => []
      }

      assert QueryBuilder.text_scan?(%{
               "combinator" => "and",
               "conditions" => [],
               "groups" => [inner]
             })

      assert QueryBuilder.text_scan?(%{
               "conditions" => [
                 %{"field" => "response_body", "operator" => "not_contains", "value" => "x"}
               ]
             })
    end

    test "false for indexed fields, equality on a text field, and disabled conditions or groups" do
      refute QueryBuilder.text_scan?(%{
               "conditions" => [
                 %{"field" => "status_code", "operator" => "gte", "value" => "500"}
               ]
             })

      refute QueryBuilder.text_scan?(%{
               "conditions" => [%{"field" => "url", "operator" => "eq", "value" => "http://x/"}]
             })

      refute QueryBuilder.text_scan?(%{
               "conditions" => [
                 %{"field" => "url", "operator" => "contains", "value" => "x", "enabled" => false}
               ]
             })

      refute QueryBuilder.text_scan?(%{
               "conditions" => [],
               "groups" => [
                 %{
                   "enabled" => false,
                   "conditions" => [%{"field" => "url", "operator" => "contains", "value" => "x"}]
                 }
               ]
             })

      refute QueryBuilder.text_scan?(QueryHelperDefault.default_query())
    end

    test "reads a non-boolean enabled flag the way the query does, instead of raising" do
      # A saved search written over the API can carry `"enabled": null` or a
      # string; `apply_conditions` reads the flag for truthiness.
      condition = fn enabled ->
        %{"field" => "url", "operator" => "contains", "value" => "x", "enabled" => enabled}
      end

      refute QueryBuilder.text_scan?(%{"conditions" => [condition.(nil)]})
      assert QueryBuilder.text_scan?(%{"conditions" => [condition.("true")]})
    end
  end

  describe "supported_fields/0" do
    test "every field label is unique, so the dropdown never lists one twice" do
      labels = QueryBuilder.supported_fields() |> Map.values() |> Enum.map(& &1.label)
      assert labels == Enum.uniq(labels)
      refute Map.has_key?(QueryBuilder.supported_fields(), "exchange_id")
    end

    test "returns map of supported fields with configurations" do
      fields = QueryBuilder.supported_fields()

      assert is_map(fields)
      assert Map.has_key?(fields, "url")
      assert Map.has_key?(fields, "method")
      assert Map.has_key?(fields, "status_code")
      assert Map.has_key?(fields, "headers")

      # Check URL field structure
      url_field = fields["url"]
      assert url_field.type == :string
      assert :contains in url_field.operators
      assert url_field.label == "URL"

      # Check method field has enum values
      method_field = fields["method"]
      assert method_field.type == :enum
      assert is_list(method_field.values)
      assert "GET" in method_field.values
    end
  end

  describe "operator_label/1" do
    test "returns human-readable labels for operators" do
      assert QueryBuilder.operator_label("eq") == "equals"
      assert QueryBuilder.operator_label("not_eq") == "not equals"
      assert QueryBuilder.operator_label("contains") == "contains"
      assert QueryBuilder.operator_label("not_contains") == "does not contain"
      assert QueryBuilder.operator_label("gt") == "greater than"
      assert QueryBuilder.operator_label("gte") == "greater than or equal"
      assert QueryBuilder.operator_label("lt") == "less than"
      assert QueryBuilder.operator_label("lte") == "less than or equal"
      assert QueryBuilder.operator_label("in") == "in"
      assert QueryBuilder.operator_label("not_in") == "not in"
    end

    test "returns operator as-is for unknown operators" do
      assert QueryBuilder.operator_label("unknown") == "unknown"
    end
  end
end
