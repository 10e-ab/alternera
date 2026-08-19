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
  require Ash.Query
  import Ash.Expr

  alias ReactiveProxy.Testing.ResponseComparability, as: Comparability

  @default_threshold 0.7
  @default_limit 100
  # Max rows fetched per check when a URL narrows the pool DB-side. The final
  # result is a random sample of the whole window, not the newest rows.
  @pool_limit 1000
  # Of the sampled results, this many slots always go to the newest matches so
  # a fresh upstream change is surfaced immediately even on busy tenants.
  @newest_bias_slots 2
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

  When more exchanges match than `:limit` allows, the result is a **random
  sample** across the whole time window (not the newest matches), with
  #{@newest_bias_slots} slots reserved for the newest matches so fresh changes
  are still caught immediately.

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
    analyze(test, opts).matches
  end

  @doc """
  The same search, plus the evidence needed to talk about status drift.

  Returns:

    * `:matches` - scored exchanges that may serve as update sources, i.e. only
      those in the test's own status class (see
      `ReactiveProxy.Testing.ResponseComparability`), sampled down to `:limit`.
    * `:status_counts` - how many matching exchanges came back with each status
      code, across *all* classes. This is the honest denominator for "this mock
      records 200, but 14 of 60 matching exchanges returned 201"; it must not be
      derived from `:matches`, which is a small random sample.
    * `:status_examples` - one representative (newest) exchange per status code.
    * `:examined` - how many exchanges scored above the threshold in total.
  """
  def analyze(test, opts \\ []) do
    tenant_id = Keyword.fetch!(opts, :tenant_id)
    threshold = Keyword.get(opts, :threshold, @default_threshold)
    limit = Keyword.get(opts, :limit, @default_limit)
    newer_than = Keyword.get(opts, :newer_than, test.updated_at)
    weights = Keyword.get(opts, :weights, @default_weights)

    # Extract URL and method from test conditions for filtering
    test_url = get_test_url_from_conditions(test)
    test_method = get_test_method_from_conditions(test)
    test_url_without_query = extract_url_without_query(test_url)

    Logger.info(
      "[SimilarityMatcher] Looking for exchanges matching URL: #{inspect(test_url_without_query)}, Method: #{inspect(test_method || "ANY")}"
    )

    query =
      build_similarity_query(tenant_id, test_url_without_query, test_method, newer_than, limit)

    case Ash.read(query, tenant: tenant_id, actor: ReactiveProxy.SystemActor.new()) do
      {:ok, exchanges} ->
        filter_score_and_sort_exchanges(
          exchanges,
          test_url_without_query,
          test,
          weights,
          threshold,
          limit
        )

      {:error, error} ->
        Logger.error("Failed to query exchanges for similarity: #{inspect(error)}")
        %{matches: [], status_counts: %{}, status_examples: %{}, examined: 0}
    end
  end

  defp extract_url_without_query(nil), do: nil

  defp extract_url_without_query(test_url) do
    uri = URI.parse(test_url)
    URI.to_string(%{uri | query: nil, fragment: nil})
  end

  defp build_similarity_query(tenant_id, test_url_without_query, test_method, newer_than, limit) do
    # With a URL to match, narrow DB-side with a LIKE prefix and fetch a larger
    # pool (capped at @pool_limit) to random-sample from; the exact match
    # happens in Elixir after normalization. Without a URL there is nothing to
    # narrow on, so the caller's limit applies directly (newest first).
    query_limit = if test_url_without_query, do: @pool_limit, else: limit

    # `newer_than` must ALSO go in as the `date_from` argument: the search
    # action's LimitDefaultDateRange preparation runs before the filters below
    # are appended and would otherwise stack its own 24h id-cutoff on top,
    # silently clamping any staleness window wider than 24 hours. The explicit
    # argument both suppresses that default and adds the equivalent
    # partition-pruning id-range filter for the requested window.
    args = %{tenant_id: tenant_id, limit: query_limit}

    args =
      case newer_than do
        %DateTime{} = dt -> Map.put(args, :date_from, DateTime.to_iso8601(dt))
        _ -> args
      end

    query =
      ReactiveProxy.Proxy.HttpExchange
      |> Ash.Query.for_read(:search, args)
      |> Ash.Query.sort(created_at: :desc)

    query = apply_url_prefix_filter(query, test_url_without_query)
    query = apply_time_filter(query, newer_than)
    query = apply_method_filter(query, test_method)

    # Exclude exchanges that were responded to by a test/mock
    Ash.Query.filter(query, test_executed == false or is_nil(test_executed))
  end

  # Narrows the candidate pool in the database with a LIKE prefix on the URL.
  # Deliberately over-inclusive (the prefix also matches longer paths, and the
  # trailing % catches query strings/fragments) — `filter_by_url/2` still does
  # the exact normalized comparison in Elixir afterwards.
  defp apply_url_prefix_filter(query, nil), do: query

  defp apply_url_prefix_filter(query, test_url_without_query) do
    case url_prefix_variants(test_url_without_query) do
      [p1] ->
        Ash.Query.filter(query, expr(like(url, ^p1)))

      [p1, p2] ->
        Ash.Query.filter(query, expr(like(url, ^p1) or like(url, ^p2)))

      [] ->
        query
    end
  end

  # The normalized URL never carries a default port, but stored exchange URLs
  # might ("https://host:443/path"), so match both spellings.
  defp url_prefix_variants(test_url_without_query) do
    normalized = normalize_url_for_comparison(test_url_without_query)
    uri = URI.parse(normalized)

    if is_binary(uri.host) and uri.host != "" do
      default_port = URI.default_port(uri.scheme || "")

      # normalize_url_for_comparison strips default ports, so when the parsed
      # port equals the scheme default (URI.parse back-fills it) the port is
      # implicit in `normalized` and the explicit ":port" spelling needs its
      # own variant. A non-default port survives normalization as-is.
      with_default_port =
        if is_integer(default_port) and uri.port == default_port do
          ["#{uri.scheme}://#{uri.host}:#{default_port}#{uri.path || ""}"]
        else
          []
        end

      Enum.map([normalized | with_default_port], &(escape_like(&1) <> "%"))
    else
      # Relative/unparseable test URLs can't be prefix-narrowed safely;
      # fall back to the unnarrowed pool + Elixir filtering.
      []
    end
  end

  # LIKE metacharacters are legal URL characters (%-encoding, underscores), so
  # escape them; Postgres' default LIKE escape character is backslash.
  defp escape_like(string) do
    string
    |> String.replace("\\", "\\\\")
    |> String.replace("%", "\\%")
    |> String.replace("_", "\\_")
  end

  defp apply_time_filter(query, nil), do: query

  defp apply_time_filter(query, newer_than) do
    newer_than_naive = DateTime.to_naive(newer_than)
    Ash.Query.filter(query, expr(created_at > ^newer_than_naive))
  end

  defp apply_method_filter(query, nil), do: query

  defp apply_method_filter(query, test_method) do
    method_upper = String.upcase(test_method)
    Ash.Query.filter(query, expr(method == ^method_upper))
  end

  defp filter_score_and_sort_exchanges(
         exchanges,
         test_url_without_query,
         test,
         weights,
         threshold,
         limit
       ) do
    Logger.info("[SimilarityMatcher] Query returned #{length(exchanges)} total exchanges")

    matching_exchanges = filter_by_url(exchanges, test_url_without_query)

    Logger.info(
      "[SimilarityMatcher] Found #{length(matching_exchanges)} exchanges matching URL and method"
    )

    scored_exchanges = score_exchanges(matching_exchanges, test, weights)
    above_threshold = Enum.filter(scored_exchanges, fn %{score: score} -> score >= threshold end)

    Logger.info(
      "[SimilarityMatcher] #{length(above_threshold)} exchanges above threshold #{threshold}"
    )

    log_top_scores_if_empty(above_threshold, scored_exchanges, exchanges)

    # The status histogram is taken BEFORE the class gate and before sampling:
    # it is the evidence for the status finding, so it has to see every status
    # this request came back with, not just the usable ones.
    status_counts = Enum.frequencies_by(above_threshold, fn %{exchange: e} -> e.status_code end)

    # One representative (newest) exchange per status, so a caller that wants to
    # raise a finding about a status has something concrete to point at even
    # when the sample below never happened to draw one.
    status_examples =
      above_threshold
      |> Enum.sort_by(fn %{exchange: e} -> e.created_at end, {:desc, DateTime})
      |> Enum.reduce(%{}, fn %{exchange: e}, acc ->
        Map.put_new(acc, e.status_code, e)
      end)

    sourceable =
      Enum.filter(above_threshold, fn %{exchange: exchange} ->
        Comparability.sourceable?(test.status_code, exchange.status_code)
      end)

    dropped = length(above_threshold) - length(sourceable)

    if dropped > 0 do
      Logger.info(
        "[SimilarityMatcher] Dropped #{dropped} exchange(s) outside the test's status class " <>
          "(test status #{inspect(test.status_code)})"
      )
    end

    matches =
      sourceable
      |> sample_with_recency_bias(limit)
      |> Enum.sort_by(fn %{score: score} -> score end, :desc)

    %{
      matches: matches,
      status_counts: status_counts,
      status_examples: status_examples,
      examined: length(above_threshold)
    }
  end

  # Random sample across the whole window instead of taking the newest matches,
  # so busy tenants don't keep resurfacing the same recent traffic. A couple of
  # slots are reserved for the newest matches so a fresh upstream change is
  # still caught immediately.
  defp sample_with_recency_bias(matches, limit) when length(matches) <= limit, do: matches

  defp sample_with_recency_bias(matches, limit) do
    newest_count = min(@newest_bias_slots, limit)

    {newest, rest} =
      matches
      |> Enum.sort_by(fn %{exchange: exchange} -> exchange.created_at end, {:desc, DateTime})
      |> Enum.split(newest_count)

    newest ++ Enum.take_random(rest, limit - newest_count)
  end

  defp filter_by_url(exchanges, nil), do: exchanges

  defp filter_by_url(exchanges, test_url_without_query) do
    normalized_test_url = normalize_url_for_comparison(test_url_without_query)
    Logger.info("[SimilarityMatcher] Normalized test URL: #{inspect(normalized_test_url)}")

    log_first_exchange_comparison(exchanges, normalized_test_url)

    Enum.filter(exchanges, fn exchange ->
      normalize_url_for_comparison(exchange.url) == normalized_test_url
    end)
  end

  defp log_first_exchange_comparison([], _normalized_test_url), do: :ok

  defp log_first_exchange_comparison([first | _], normalized_test_url) do
    normalized_exchange_url = normalize_url_for_comparison(first.url)
    matches = normalized_exchange_url == normalized_test_url

    Logger.info("[SimilarityMatcher] Sample exchange URL: #{inspect(first.url)}")
    Logger.info("[SimilarityMatcher] Normalized: #{inspect(normalized_exchange_url)}")
    Logger.info("[SimilarityMatcher] Matches: #{matches}")
  end

  defp score_exchanges(exchanges, test, weights) do
    Enum.map(exchanges, fn exchange ->
      score = calculate_similarity(test, exchange, weights)
      %{exchange: exchange, score: score}
    end)
  end

  defp log_top_scores_if_empty([], scored_exchanges, exchanges) when exchanges != [] do
    top_scores =
      scored_exchanges
      |> Enum.sort_by(fn %{score: score} -> score end, :desc)
      |> Enum.take(3)
      |> Enum.map(fn %{exchange: ex, score: score} -> "Exchange #{ex.id}: #{score}" end)

    Logger.info("[SimilarityMatcher] Top scores: #{Enum.join(top_scores, ", ")}")
  end

  defp log_top_scores_if_empty(_above_threshold, _scored_exchanges, _exchanges), do: :ok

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

    final_score =
      if total_weight > 0 do
        weighted_sum / total_weight
      else
        0.0
      end

    # Debug logging
    Logger.debug("""
    [SimilarityMatcher] Calculated similarity for test #{test.id} and exchange #{exchange.id}:
      Scores: #{inspect(scores)}
      Weights: #{inspect(weights)}
      Weighted sum: #{weighted_sum}
      Total weight: #{total_weight}
      Final score: #{final_score}
      Test URL pattern: #{inspect(extract_url_pattern(test))}
      Exchange URL: #{inspect(exchange.url)}
    """)

    final_score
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
        |> Enum.map_join("/", fn segment ->
          # Replace numeric segments and UUIDs with wildcards
          cond do
            String.match?(segment, ~r/^\d+$/) -> "*"
            String.match?(segment, ~r/^[0-9a-f-]{36}$/i) -> "*"
            true -> segment
          end
        end)
      else
        ""
      end

    # Use wildcard for domain to match across environments
    "#{uri.scheme}://*/#{String.trim_leading(path, "/")}"
  end

  def extract_url_pattern(test) do
    # Try to extract URL from conditions
    case get_test_url_from_conditions(test) do
      url when is_binary(url) -> extract_url_pattern(%{url: url})
      _ -> "*"
    end
  end

  # Private helper functions for scoring

  defp score_method_match(%{method: test_method}, %{method: exchange_method})
       when is_binary(test_method) and is_binary(exchange_method) do
    if String.upcase(test_method) == String.upcase(exchange_method), do: 1.0, else: 0.0
  end

  # If test doesn't have a method specified (no method condition), treat it as a wildcard match
  defp score_method_match(test, %{method: exchange_method}) do
    # Try to extract method from conditions
    case get_test_method_from_conditions(test) do
      method when is_binary(method) ->
        # Recursively call with the extracted method
        score_method_match(%{method: method}, %{method: exchange_method})

      nil ->
        # No method condition means wildcard - matches any method
        1.0
    end
  end

  defp score_method_match(_test, _exchange), do: 0.0

  # Extract URL from test conditions
  defp get_test_url_from_conditions(%{conditions: conditions}) when is_map(conditions) do
    # Find the first URL condition
    conditions
    |> Enum.find_value(fn {_key, condition} ->
      if is_map(condition) and condition["type"] == "url" do
        condition["pattern"]
      end
    end)
  end

  defp get_test_url_from_conditions(_test), do: nil

  # Extract method from test conditions
  defp get_test_method_from_conditions(%{conditions: conditions}) when is_map(conditions) do
    # Find the first method condition
    conditions
    |> Enum.find_value(fn {_key, condition} ->
      if is_map(condition) and condition["type"] == "method" do
        condition["pattern"] || condition["value"]
      end
    end)
  end

  defp get_test_method_from_conditions(_test), do: nil

  defp score_path_match(test, exchange) do
    test_pattern = extract_url_pattern(test)
    exchange_url = exchange.url

    if matches_pattern?(exchange_url, test_pattern) do
      1.0
    else
      # Fall back to partial path matching
      # Extract URL from conditions if available
      test_url = get_test_url_from_conditions(test)
      test_path = URI.parse(test_url || "").path || ""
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
    test_url = get_test_url_from_conditions(test)
    test_domain = URI.parse(test_url || "").host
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
      # Calculate similarity for important headers. Header NAMES are
      # case-insensitive (RFC 9110 §5.1) and stored keys preserve original
      # casing, so compare on the downcased name.
      test_keys = MapSet.new(Map.keys(test_headers), &String.downcase(to_string(&1)))
      exchange_keys = MapSet.new(Map.keys(exchange_headers), &String.downcase(to_string(&1)))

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
    exchange_code = exchange.status_code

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

  # Normalize URL for comparison by removing query params, fragments, and default ports
  defp normalize_url_for_comparison(url) when is_binary(url) do
    uri = URI.parse(url)

    # Remove default ports (80 for http, 443 for https)
    normalized_port =
      case {uri.scheme, uri.port} do
        {"http", 80} -> nil
        {"https", 443} -> nil
        {_, port} -> port
      end

    %{uri | query: nil, fragment: nil, port: normalized_port}
    |> URI.to_string()
  end

  defp normalize_url_for_comparison(_), do: ""
end
