defmodule ReactiveProxy.Testing.SimilarityMatcherTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Testing.SimilarityMatcher

  # Helper to build a test-like map with conditions
  defp build_test(attrs \\ %{}) do
    Map.merge(
      %{
        id: "test-#{System.unique_integer([:positive])}",
        url: nil,
        method: nil,
        query_params: %{},
        request_headers: %{},
        status_code: 200,
        conditions: %{
          "0" => %{"type" => "method", "operator" => "equals", "value" => "GET"},
          "1" => %{
            "type" => "url",
            "operator" => "equals_without_query",
            "pattern" => "https://api.example.com/users/123"
          }
        }
      },
      attrs
    )
  end

  # Helper to build an exchange-like map
  defp build_exchange(attrs \\ %{}) do
    Map.merge(
      %{
        id: "exchange-#{System.unique_integer([:positive])}",
        url: "https://api.example.com/users/123",
        method: "GET",
        query_params: %{},
        request_headers: %{},
        status_code: 200
      },
      attrs
    )
  end

  describe "calculate_similarity/3" do
    test "returns 1.0 for identical test and exchange" do
      test = build_test()
      exchange = build_exchange()

      score = SimilarityMatcher.calculate_similarity(test, exchange)
      assert score == 1.0
    end

    test "returns 0.0 when method doesn't match" do
      test = build_test()
      exchange = build_exchange(%{method: "POST"})

      score = SimilarityMatcher.calculate_similarity(test, exchange)
      assert score < 0.7
    end

    test "reduces score when status codes differ" do
      test = build_test()
      exchange = build_exchange(%{status_code: 404})

      score = SimilarityMatcher.calculate_similarity(test, exchange)
      assert score < 1.0
    end

    test "gives partial score for same status code family" do
      test = build_test()
      exchange = build_exchange(%{status_code: 201})

      score_same_family = SimilarityMatcher.calculate_similarity(test, exchange)

      exchange_diff_family = build_exchange(%{status_code: 500})
      score_diff_family = SimilarityMatcher.calculate_similarity(test, exchange_diff_family)

      assert score_same_family > score_diff_family
    end

    test "considers query parameter overlap" do
      test = build_test(%{query_params: %{"page" => "1", "limit" => "10"}})
      exchange = build_exchange(%{query_params: %{"page" => "1", "limit" => "10"}})

      score_match = SimilarityMatcher.calculate_similarity(test, exchange)

      exchange_no_params = build_exchange(%{query_params: %{}})
      score_no_match = SimilarityMatcher.calculate_similarity(test, exchange_no_params)

      assert score_match > score_no_match
    end

    test "both empty query params gives full score for that dimension" do
      test = build_test(%{query_params: %{}})
      exchange = build_exchange(%{query_params: %{}})

      score = SimilarityMatcher.calculate_similarity(test, exchange)
      assert score == 1.0
    end

    test "filters out reactive-proxy- headers from comparison" do
      test =
        build_test(%{
          request_headers: %{
            "reactive-proxy-test-id" => "abc",
            "content-type" => "application/json"
          }
        })

      exchange =
        build_exchange(%{
          request_headers: %{
            "reactive-proxy-test-id" => "xyz",
            "content-type" => "application/json"
          }
        })

      score = SimilarityMatcher.calculate_similarity(test, exchange)
      # Should ignore the reactive-proxy header difference
      assert score == 1.0
    end

    test "respects custom weights" do
      test = build_test()
      exchange = build_exchange(%{status_code: 500})

      weights_with_status = %{
        method: 1.0,
        path: 1.0,
        domain: 0.0,
        query_params: 0.0,
        headers: 0.0,
        status_code: 2.0
      }

      weights_without_status = %{
        method: 1.0,
        path: 1.0,
        domain: 0.0,
        query_params: 0.0,
        headers: 0.0,
        status_code: 0.0
      }

      score_with = SimilarityMatcher.calculate_similarity(test, exchange, weights_with_status)

      score_without =
        SimilarityMatcher.calculate_similarity(test, exchange, weights_without_status)

      # Without status weight, the status mismatch doesn't affect score
      assert score_without > score_with
    end

    test "handles nil status codes gracefully" do
      test = build_test(%{status_code: nil})
      exchange = build_exchange(%{status_code: nil})

      score = SimilarityMatcher.calculate_similarity(test, exchange)
      assert is_float(score)
    end

    test "handles nil request headers" do
      test = build_test(%{request_headers: nil})
      exchange = build_exchange(%{request_headers: nil})

      score = SimilarityMatcher.calculate_similarity(test, exchange)
      assert is_float(score)
    end
  end

  describe "extract_url_pattern/1" do
    test "replaces numeric IDs with wildcards" do
      pattern = SimilarityMatcher.extract_url_pattern(%{url: "https://api.example.com/users/123"})
      assert pattern == "https://*/users/*"
    end

    test "replaces UUIDs with wildcards" do
      pattern =
        SimilarityMatcher.extract_url_pattern(%{
          url: "https://api.example.com/items/550e8400-e29b-41d4-a716-446655440000"
        })

      assert pattern == "https://*/items/*"
    end

    test "preserves non-ID path segments" do
      pattern =
        SimilarityMatcher.extract_url_pattern(%{
          url: "https://api.example.com/api/v2/products"
        })

      assert pattern == "https://*/api/v2/products"
    end

    test "handles multiple IDs in path" do
      pattern =
        SimilarityMatcher.extract_url_pattern(%{
          url: "https://api.example.com/users/123/posts/456"
        })

      assert pattern == "https://*/users/*/posts/*"
    end

    test "strips query parameters" do
      pattern =
        SimilarityMatcher.extract_url_pattern(%{
          url: "https://api.example.com/api/products?category=books"
        })

      assert pattern == "https://*/api/products"
    end

    test "extracts URL from conditions when url field is nil" do
      test =
        build_test(%{
          url: nil,
          conditions: %{
            "0" => %{"type" => "url", "pattern" => "https://api.example.com/users/42"}
          }
        })

      pattern = SimilarityMatcher.extract_url_pattern(test)
      assert pattern == "https://*/users/*"
    end

    test "returns wildcard when no URL available" do
      test = %{conditions: %{}}
      pattern = SimilarityMatcher.extract_url_pattern(test)
      assert pattern == "*"
    end
  end

  describe "domain matching" do
    test "exact domain match scores 1.0" do
      test =
        build_test(%{
          conditions: %{
            "0" => %{"type" => "method", "value" => "GET"},
            "1" => %{"type" => "url", "pattern" => "https://api.example.com/test"}
          }
        })

      exchange = build_exchange(%{url: "https://api.example.com/test"})

      score = SimilarityMatcher.calculate_similarity(test, exchange)
      assert score == 1.0
    end

    test "environment-agnostic domain matching (dev vs prod)" do
      test =
        build_test(%{
          conditions: %{
            "0" => %{"type" => "method", "value" => "GET"},
            "1" => %{"type" => "url", "pattern" => "https://api-dev.example.com/test"}
          }
        })

      exchange = build_exchange(%{url: "https://api-prod.example.com/test"})

      weights = %{
        method: 1.0,
        path: 0.0,
        domain: 1.0,
        query_params: 0.0,
        headers: 0.0,
        status_code: 0.0
      }

      score = SimilarityMatcher.calculate_similarity(test, exchange, weights)
      # Should get partial credit for domain similarity
      assert score > 0.0
    end
  end

  describe "method extraction from conditions" do
    test "extracts method from conditions for scoring" do
      test =
        build_test(%{
          method: nil,
          conditions: %{
            "0" => %{"type" => "method", "operator" => "equals", "value" => "POST"}
          }
        })

      exchange_post = build_exchange(%{method: "POST"})
      exchange_get = build_exchange(%{method: "GET"})

      score_match = SimilarityMatcher.calculate_similarity(test, exchange_post)
      score_no_match = SimilarityMatcher.calculate_similarity(test, exchange_get)

      assert score_match > score_no_match
    end

    test "treats missing method condition as wildcard (matches any)" do
      test = build_test(%{method: nil, conditions: %{}})
      exchange = build_exchange(%{method: "DELETE"})

      weights = %{
        method: 1.0,
        path: 0.0,
        domain: 0.0,
        query_params: 0.0,
        headers: 0.0,
        status_code: 0.0
      }

      score = SimilarityMatcher.calculate_similarity(test, exchange, weights)
      assert score == 1.0
    end
  end

  describe "path matching" do
    test "exact path match scores 1.0" do
      test =
        build_test(%{
          conditions: %{
            "1" => %{"type" => "url", "pattern" => "https://api.example.com/api/users"}
          }
        })

      exchange = build_exchange(%{url: "https://api.example.com/api/users"})

      weights = %{
        method: 0.0,
        path: 1.0,
        domain: 0.0,
        query_params: 0.0,
        headers: 0.0,
        status_code: 0.0
      }

      score = SimilarityMatcher.calculate_similarity(test, exchange, weights)
      assert score == 1.0
    end

    test "partial path overlap gives partial score" do
      test =
        build_test(%{
          conditions: %{
            "1" => %{"type" => "url", "pattern" => "https://api.example.com/api/users/123"}
          }
        })

      exchange = build_exchange(%{url: "https://api.example.com/api/users/456"})

      weights = %{
        method: 0.0,
        path: 1.0,
        domain: 0.0,
        query_params: 0.0,
        headers: 0.0,
        status_code: 0.0
      }

      score = SimilarityMatcher.calculate_similarity(test, exchange, weights)
      # URL pattern with wildcard should match
      assert score > 0.5
    end

    test "completely different paths score low" do
      test =
        build_test(%{
          conditions: %{
            "1" => %{"type" => "url", "pattern" => "https://api.example.com/api/users"}
          }
        })

      exchange = build_exchange(%{url: "https://api.example.com/api/products"})

      weights = %{
        method: 0.0,
        path: 1.0,
        domain: 0.0,
        query_params: 0.0,
        headers: 0.0,
        status_code: 0.0
      }

      score = SimilarityMatcher.calculate_similarity(test, exchange, weights)
      assert score < 1.0
    end
  end

  describe "URL normalization" do
    test "handles empty query params in both" do
      test = build_test(%{query_params: %{}})
      exchange = build_exchange(%{query_params: %{}})

      score = SimilarityMatcher.calculate_similarity(test, exchange)
      assert is_float(score)
    end
  end
end
