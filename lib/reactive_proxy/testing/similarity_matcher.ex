defmodule ReactiveProxy.Testing.SimilarityMatcher do
  @moduledoc """
  Matches tests with similar HTTP exchanges to detect potentially stale mocks.

  The similarity matching algorithm compares a test's original request pattern
  with newer HTTP exchanges to find cases where the response may have changed.
  This helps identify when mocks need to be updated.

  ## Matching Strategy

  The algorithm uses weighted scoring across multiple dimensions:

  1. **Required Matches (AND)**:
     - HTTP method (exact match)
     - URL path pattern (with wildcard support)

  2. **Optional Matches (Configurable)**:
     - Domain pattern (environment-agnostic matching)
     - Query parameters (subset or exact match)
     - Specific headers (e.g., Content-Type, Accept)
     - Response status code range

  3. **Always Excluded**:
     - `reactive-proxy-*` headers (system headers)
     - Timestamps
     - Request/Response IDs

  ## Similarity Scoring

  Each dimension contributes to the final score:
  - Method match: 1.0 (required, binary)
  - Path match: 1.0 (required, binary)
  - Domain match: 0.0 (optional, configurable weight)
  - Query params: 0.3 (optional, partial match)
  - Headers: 0.2 (optional, configurable)
  - Status code: 0.5 (optional)

  Default threshold: 0.7 (70%) to create update candidate

  ## URL Pattern Generation

  Patterns can be:
  - Wildcard: `https://*/api/users/*` (matches any domain, any user ID)
  - Regex: `https://(dev|staging|prod)\\.example\\.com/users/\\d+`
  - Domain-agnostic: `/api/users/*` (matches any domain)
  """

  require Logger

  @default_threshold 0.7
  @default_weights %{
    method: 1.0,
    path: 1.0,
    domain: 0.0,
    query_params: 0.3,
    headers: 0.2,
    status_code: 0.5
  }

  # Headers to always exclude from matching
  @excluded_headers [
    "reactive-proxy-",
    "date",
    "set-cookie",
    "etag",
    "x-request-id",
    "x-response-id",
    "server",
    "via"
  ]

  @doc """
  Finds HTTP exchanges that are similar to the given test.

  Returns a list of exchanges sorted by similarity score (highest first),
  along with their similarity scores.

  ## Options

  - `:threshold` - Minimum similarity score (default: 0.7)
  - `:limit` - Maximum number of results (default: 100)
  - `:newer_than` - Only consider exchanges newer than this timestamp
  - `:weights` - Custom weights for similarity dimensions
  - `:tenant_id` - Tenant ID to filter exchanges (required)

  ## Example

      iex> test = %Test{url: "https://api.example.com/users/123", method: "GET"}
      iex> SimilarityMatcher.find_similar_exchanges(test, tenant_id: "tenant-uuid")
      [
        %{exchange: %HttpExchange{...}, score: 0.85},
        %{exchange: %HttpExchange{...}, score: 0.72}
      ]
  """
  def find_similar_exchanges(test, opts \\ []) do
    tenant_id = Keyword.fetch!(opts, :tenant_id)
    threshold = Keyword.get(opts, :threshold, @default_threshold)
    limit = Keyword.get(opts, :limit, 100)
    newer_than = Keyword.get(opts, :newer_than, test.updated_at)
    weights = Keyword.get(opts, :weights, @default_weights)

    # Build base query using Ash filter expressions
    require Ash.Query

    query =
      ReactiveProxy.Proxy.HttpExchange
      |> Ash.Query.for_read(:read, %{}, tenant: tenant_id)
      |> Ash.Query.limit(limit)
      |> Ash.Query.sort(inserted_at: :desc)

    # Add time filter if newer_than is provided
    query =
      if newer_than do
        Ash.Query.filter(query, inserted_at > ^newer_than)
      else
        query
      end

    # Execute query
    case Ash.read(query, tenant: tenant_id) do
      {:ok, exchanges} ->
        exchanges
        |> Enum.map(fn exchange ->
          score = calculate_similarity(test, exchange, weights)
          %{exchange: exchange, score: score}
        end)
        |> Enum.filter(fn %{score: score} -> score >= threshold end)
        |> Enum.sort_by(fn %{score: score} -> score end, :desc)

      {:error, error} ->
        Logger.error("Failed to query exchanges for similarity: #{inspect(error)}")
        []
    end
  end

  @doc """
  Calculates the similarity score between a test and an exchange.

  Returns a float between 0.0 and 1.0, where 1.0 is identical.
  """
  def calculate_similarity(test, exchange, weights \\ @default_weights) do
    scores = %{
      method: score_method_match(test, exchange),
      path: score_path_match(test, exchange),
      domain: score_domain_match(test, exchange),
      query_params: score_query_params_match(test, exchange),
      headers: score_headers_match(test, exchange),
      status_code: score_status_code_match(test, exchange)
    }

    # Calculate weighted average
    # Only include dimensions with non-zero weights
    weighted_sum =
      Enum.reduce(weights, 0.0, fn {dimension, weight}, acc ->
        if weight > 0 do
          acc + scores[dimension] * weight
        else
          acc
        end
      end)

    total_weight =
      weights
      |> Enum.filter(fn {_dim, weight} -> weight > 0 end)
      |> Enum.reduce(0.0, fn {_dim, weight}, acc -> acc + weight end)

    if total_weight > 0 do
      weighted_sum / total_weight
    else
      0.0
    end
  end

  @doc """
  Extracts a URL pattern from a test for matching similar exchanges.

  Generates a pattern that can match across different environments
  (dev, staging, prod) by replacing specific IDs with wildcards.

  ## Examples

      iex> test = %Test{url: "https://api-dev.example.com/users/123/posts/456"}
      iex> SimilarityMatcher.extract_url_pattern(test)
      "https://*/users/*/posts/*"

      iex> test = %Test{url: "https://example.com/api/products?category=books"}
      iex> SimilarityMatcher.extract_url_pattern(test)
      "https://*/api/products"
  """
  def extract_url_pattern(%{url: url} = _test) when is_binary(url) do
    uri = URI.parse(url)

    # Replace numeric IDs in path with wildcards
    path =
      if uri.path do
        uri.path
        |> String.split("/")
        |> Enum.map(fn segment ->
          # Replace numeric segments and UUIDs with wildcards
          cond do
            String.match?(segment, ~r/^\d+$/) -> "*"
            String.match?(segment, ~r/^[0-9a-f-]{36}$/i) -> "*"
            true -> segment
          end
        end)
        |> Enum.join("/")
      else
        ""
      end

    # Use wildcard for domain to match across environments
    "#{uri.scheme}://*/#{String.trim_leading(path, "/")}"
  end

  def extract_url_pattern(_test), do: "*"

  # Private helper functions for scoring

  defp score_method_match(%{method: test_method}, %{method: exchange_method})
       when is_binary(test_method) and is_binary(exchange_method) do
    if String.upcase(test_method) == String.upcase(exchange_method), do: 1.0, else: 0.0
  end

  defp score_method_match(_test, _exchange), do: 0.0

  defp score_path_match(test, exchange) do
    test_pattern = extract_url_pattern(test)
    exchange_url = exchange.url

    if matches_pattern?(exchange_url, test_pattern) do
      1.0
    else
      # Fall back to partial path matching
      test_path = URI.parse(test.url || "").path || ""
      exchange_path = URI.parse(exchange_url || "").path || ""

      if test_path != "" and exchange_path != "" do
        # Calculate path segment overlap
        test_segments = String.split(test_path, "/", trim: true)
        exchange_segments = String.split(exchange_path, "/", trim: true)

        matching_segments =
          Enum.zip(test_segments, exchange_segments)
          |> Enum.count(fn {t, e} -> t == e end)

        max_segments = max(length(test_segments), length(exchange_segments))

        if max_segments > 0 do
          matching_segments / max_segments
        else
          0.0
        end
      else
        0.0
      end
    end
  end

  defp score_domain_match(test, exchange) do
    test_domain = URI.parse(test.url || "").host
    exchange_domain = URI.parse(exchange.url || "").host

    cond do
      is_nil(test_domain) or is_nil(exchange_domain) ->
        0.0

      test_domain == exchange_domain ->
        1.0

      # Check for environment-agnostic domain matching
      # e.g., api-dev.example.com vs api-prod.example.com
      base_domain_match?(test_domain, exchange_domain) ->
        0.8

      true ->
        0.0
    end
  end

  defp score_query_params_match(test, exchange) do
    test_params = test.query_params || %{}
    exchange_params = exchange.query_params || %{}

    if map_size(test_params) == 0 and map_size(exchange_params) == 0 do
      1.0
    else
      # Calculate Jaccard similarity for query parameters
      test_keys = MapSet.new(Map.keys(test_params))
      exchange_keys = MapSet.new(Map.keys(exchange_params))

      intersection = MapSet.intersection(test_keys, exchange_keys)
      union = MapSet.union(test_keys, exchange_keys)

      if MapSet.size(union) > 0 do
        MapSet.size(intersection) / MapSet.size(union)
      else
        0.0
      end
    end
  end

  defp score_headers_match(test, exchange) do
    test_headers = filter_headers(test.request_headers || %{})
    exchange_headers = filter_headers(exchange.request_headers || %{})

    if map_size(test_headers) == 0 and map_size(exchange_headers) == 0 do
      1.0
    else
      # Calculate similarity for important headers
      test_keys = MapSet.new(Map.keys(test_headers))
      exchange_keys = MapSet.new(Map.keys(exchange_headers))

      intersection = MapSet.intersection(test_keys, exchange_keys)
      union = MapSet.union(test_keys, exchange_keys)

      if MapSet.size(union) > 0 do
        MapSet.size(intersection) / MapSet.size(union)
      else
        0.0
      end
    end
  end

  defp score_status_code_match(test, exchange) do
    test_code = test.status_code
    exchange_code = exchange.response_status_code

    cond do
      is_nil(test_code) or is_nil(exchange_code) ->
        0.5

      test_code == exchange_code ->
        1.0

      # Same status code family (2xx, 3xx, 4xx, 5xx)
      div(test_code, 100) == div(exchange_code, 100) ->
        0.7

      true ->
        0.0
    end
  end

  # Helper to check if a URL matches a wildcard pattern
  defp matches_pattern?(url, pattern) do
    # Convert wildcard pattern to regex
    regex_pattern =
      pattern
      |> String.replace("*", ".*")
      |> String.replace(".", "\\.")
      |> then(&("^" <> &1 <> "$"))

    case Regex.compile(regex_pattern) do
      {:ok, regex} -> Regex.match?(regex, url)
      {:error, _} -> false
    end
  end

  # Helper to check if two domains are the same after removing environment prefixes
  defp base_domain_match?(domain1, domain2) do
    base1 = extract_base_domain(domain1)
    base2 = extract_base_domain(domain2)
    base1 == base2 and base1 != ""
  end

  defp extract_base_domain(domain) do
    # Remove common environment prefixes like api-dev, api-staging, etc.
    domain
    |> String.replace(~r/^(api-|www-|)?(dev|staging|stage|prod|production)[.-]/, "")
    |> String.downcase()
  end

  # Filter out headers that should not be included in similarity matching
  defp filter_headers(headers) when is_map(headers) do
    headers
    |> Enum.reject(fn {key, _value} ->
      key_lower = String.downcase(to_string(key))

      Enum.any?(@excluded_headers, fn excluded ->
        String.starts_with?(key_lower, excluded)
      end)
    end)
    |> Map.new()
  end

  defp filter_headers(_), do: %{}
end
