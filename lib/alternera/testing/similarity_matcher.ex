defmodule Alternera.Testing.SimilarityMatcher do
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
     - `alternera-*` headers (system headers)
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

  alias Alternera.HostPattern
  alias Alternera.Proxy.ControlHeaders
  alias Alternera.RegexCache
  alias Alternera.Testing.ResponseComparability, as: Comparability

  alias Alternera.Testing.{
    ConditionEvaluator,
    EndpointTemplate,
    RequestIdentity,
    ResponseDiffer,
    TestMatcher
  }

  @default_threshold 0.7
  @default_limit 100
  # Max rows fetched per check when a URL narrows the pool DB-side. The final
  # result is a random sample of the whole window, not the newest rows.
  @pool_limit 1000
  # Of the sampled results, this many slots always go to the newest matches so
  # a fresh upstream change is surfaced immediately even on busy tenants.
  @newest_bias_slots 2
  # Relevance-gate cost ceiling: at most this many identity-pool exchanges get
  # their conditions evaluated per test per run (contract §3.2).
  @gate_cap 100
  # url-condition operators whose pattern is not a literal URL; per-exchange
  # matching for these delegates to ConditionEvaluator (contract §1.2).
  @pattern_operators ~w(wildcard regex contains starts_with)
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
  The same search, plus the evidence needed to talk about status and body
  drift.

  Returns:

    * `:matches` - scored exchanges that may serve as update sources: in the
      test's own status class (see
      `Alternera.Testing.ResponseComparability`) AND past the relevance
      gate (`Alternera.Testing.RequestIdentity`), sampled down to
      `:limit`. Each match carries an `:explanation` — the pairing
      explanation stored on created candidates (`diff_summary["match"]`).
    * `:drift_pool` - exchanges that are evidence of endpoint drift but never
      update sources: template-only matches (sibling ids, reason
      `:template_only`) and relevance-gate failures (reasons `:conditions`,
      `:query_values`, `:body`, `:unknown_body`). Each entry's `:via` says why
      it is this endpoint's traffic: `:url` (the mock's literal URL),
      `:url_template` (a sibling of it), `:url_condition` (the mock's url
      pattern) or `:host_path` (the mock's host and path conditions). A mock
      with none of those has no endpoint and an empty drift pool.
    * `:status_counts` - how many identity-matching exchanges came back with
      each status code, across *all* classes. This is the honest denominator
      for "this mock records 200, but 14 of 60 matching exchanges returned
      201"; it must not be derived from `:matches`, which is a small random
      sample.
    * `:status_examples` - one representative (newest) exchange per status code.
    * `:examined` - how many exchanges scored above the threshold in total.
  """
  def analyze(test, opts \\ []) do
    tenant_id = Keyword.fetch!(opts, :tenant_id)
    threshold = Keyword.get(opts, :threshold, @default_threshold)
    limit = Keyword.get(opts, :limit, @default_limit)
    newer_than = Keyword.get(opts, :newer_than, test.updated_at)
    weights = Keyword.get(opts, :weights, @default_weights)

    test_method = get_test_method_from_conditions(test)
    strategy = matching_strategy(get_test_url_condition(test), endpoint_definition(test))
    like_variants = pool_like_variants(strategy)

    Logger.info(
      "[SimilarityMatcher] Looking for exchanges via #{strategy_label(strategy)}, " <>
        "Method: #{inspect(test_method || "ANY")}"
    )

    query =
      build_similarity_query(tenant_id, strategy, like_variants, test_method, newer_than, limit)

    case Ash.read(query, tenant: tenant_id, actor: Alternera.SystemActor.new()) do
      {:ok, exchanges} ->
        classify_score_and_gate(exchanges, strategy, test, weights, threshold, limit)

      {:error, error} ->
        Logger.error("Failed to query exchanges for similarity: #{inspect(error)}")
        %{matches: [], drift_pool: [], status_counts: %{}, status_examples: %{}, examined: 0}
    end
  end

  # -- Matching strategy -------------------------------------------------------

  # How the mock's own URL definition classifies pool exchanges:
  #   :none                            - no url, host or path condition: the
  #                                      score is the filter, and there is no
  #                                      endpoint to call drift evidence from.
  #   {:literal, normalized, template} - literal URL; exact match = identity,
  #                                      template match = drift evidence.
  #   {:condition, condition}          - wildcard/regex/... url condition;
  #                                      matching delegates to ConditionEvaluator.
  #   {:endpoint, endpoint}            - no url condition, but a Host field
  #                                      (`host_pattern`) and/or path and port
  #                                      conditions (the editor's split form):
  #                                      they define the endpoint, matched as
  #                                      serving matches them. Without this such
  #                                      a mock fell to `:none`, scored every
  #                                      exchange 1.0 on path (its URL pattern
  #                                      is "*"), and took any unrelated traffic
  #                                      as drift.
  defp matching_strategy(nil, %{host_pattern: nil, conditions: []}), do: :none
  defp matching_strategy(nil, endpoint), do: {:endpoint, endpoint}

  defp matching_strategy(condition, endpoint) do
    pattern = String.trim(condition["pattern"] || "")
    operator = Map.get(condition, "operator", "equals")

    cond do
      pattern == "" ->
        matching_strategy(nil, endpoint)

      operator in @pattern_operators ->
        {:condition, condition}

      true ->
        normalized = pattern |> extract_url_without_query() |> normalize_url_for_comparison()
        {:literal, normalized, EndpointTemplate.derive(normalized)}
    end
  end

  defp strategy_label(:none), do: "score only (no url, host or path condition)"

  defp strategy_label({:endpoint, %{host_pattern: host_pattern, conditions: conditions}}),
    do:
      "host #{inspect(host_pattern || "any")}, " <>
        Enum.map_join(
          conditions,
          ", ",
          &"#{&1["type"]} #{&1["operator"]} #{inspect(&1["pattern"])}"
        )

  defp strategy_label({:literal, normalized, _template}), do: "URL #{inspect(normalized)}"

  defp strategy_label({:condition, condition}),
    do: "url condition #{inspect(condition["operator"])} #{inspect(condition["pattern"])}"

  defp pool_like_variants(:none), do: []

  defp pool_like_variants({:endpoint, endpoint}), do: endpoint_like_variants(endpoint)

  defp pool_like_variants({:literal, normalized, template}) do
    prefix = if template, do: EndpointTemplate.db_prefix(template), else: normalized
    url_prefix_variants(prefix)
  end

  defp pool_like_variants({:condition, condition}) do
    condition |> condition_literal_prefix() |> condition_like_variants()
  end

  # The literal prefix of a non-literal url pattern, up to the first
  # metacharacter of its operator — used only for DB-side LIKE narrowing
  # (over-inclusive is fine, matching happens in Elixir).
  defp condition_literal_prefix(%{"operator" => "wildcard", "pattern" => pattern}) do
    pattern |> String.split("*", parts: 2) |> hd()
  end

  defp condition_literal_prefix(%{"operator" => "starts_with", "pattern" => pattern}) do
    pattern
  end

  # `ConditionEvaluator` matches regex url patterns with an UNANCHORED
  # `Regex.match?/2`, so only a `^`-anchored pattern's literal head is a URL
  # PREFIX. Narrowing on the head of an unanchored pattern (`users/\d+`, which
  # legitimately matches `https://host/users/7`) produces
  # `LIKE 'users/%'` — a filter no stored URL can satisfy, silently emptying
  # the pool for exactly the mocks this strategy exists to cover. Unanchored
  # patterns therefore get no DB-side narrowing at all.
  defp condition_literal_prefix(%{"operator" => "regex", "pattern" => "^" <> pattern}) do
    regex_meta = [".", "^", "$", "*", "+", "?", "(", ")", "[", "]", "{", "}", "|", "\\"]

    pattern
    |> String.graphemes()
    |> Enum.take_while(&(&1 not in regex_meta))
    |> Enum.join()
  end

  defp condition_literal_prefix(%{"operator" => "regex"}), do: ""

  # "contains" (and anything unknown) can match mid-URL — no safe prefix.
  defp condition_literal_prefix(_condition), do: ""

  defp condition_like_variants(prefix) when prefix in [nil, ""], do: []

  defp condition_like_variants(prefix) do
    uri = URI.parse(prefix)
    base = "#{uri.scheme}://#{uri.host}"

    variants =
      if is_binary(uri.scheme) and is_binary(uri.host) and uri.host != "" and
           String.starts_with?(prefix, base <> "/") do
        default_port = URI.default_port(uri.scheme)
        rest = String.replace_prefix(prefix, base, "")

        # Same both-spellings trick as url_prefix_variants/1: stored URLs may
        # carry an explicit default port.
        if is_integer(default_port) and uri.port == default_port do
          [prefix, "#{base}:#{default_port}#{rest}"]
        else
          [prefix]
        end
      else
        # Prefix cut mid-host (or scheme only): a single raw prefix is still a
        # valid narrowing.
        [prefix]
      end

    Enum.map(variants, &(escape_like(&1) <> "%"))
  end

  defp extract_url_without_query(nil), do: nil

  defp extract_url_without_query(test_url) do
    uri = URI.parse(test_url)
    URI.to_string(%{uri | query: nil, fragment: nil})
  end

  defp build_similarity_query(tenant_id, strategy, like_variants, test_method, newer_than, limit) do
    # With a url condition to match, narrow DB-side with a LIKE prefix and
    # fetch a larger pool (capped at @pool_limit) to random-sample from; the
    # real matching happens in Elixir. Without one there is nothing to narrow
    # on, so the caller's limit applies directly (newest first).
    query_limit = if strategy == :none, do: limit, else: @pool_limit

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
      Alternera.Proxy.HttpExchange
      |> Ash.Query.for_read(:search, args)
      |> Ash.Query.sort(created_at: :desc)

    query = apply_url_prefix_filter(query, like_variants)
    query = apply_time_filter(query, newer_than)
    query = apply_method_filter(query, test_method)

    # Exclude exchanges that were responded to by a test/mock, and exchanges
    # that were never delivered (feature 038) — an aborted 200 with 0 bytes is
    # not what the endpoint serves. NULL termination = pre-feature row.
    #
    # Only an answer the upstream really gave is a sample: the upstream was
    # called (and perhaps a pipeline replaced its answer afterwards, the
    # upstream's kept as `OriginalResponse`), the same rule
    # `PipelineTestFromExchange` saves an upstream stub by. An exchange a
    # pipeline answered itself (a Respond, an On error), a response cache or
    # a mock answered, or whose upstream failed, shows no upstream answer: as
    # a sample it took a pipeline's own `{"status":"UP"}` for a change in the
    # upstream's `{}`. A row from before the `upstream` column falls back on
    # `answered_by`.
    Ash.Query.filter(
      query,
      (test_executed == false or is_nil(test_executed)) and
        is_nil(termination) and
        (upstream in ["called", "replaced"] or
           (is_nil(upstream) and
              (is_nil(answered_by) or answered_by not in ["pipeline", "cache", "mock"])))
    )
  end

  # Narrows the candidate pool in the database with a LIKE prefix on the URL.
  # Deliberately over-inclusive (the prefix also matches longer paths, and the
  # trailing % catches query strings/fragments) — `classify_exchanges/2` still
  # does the real matching in Elixir afterwards.
  defp apply_url_prefix_filter(query, []), do: query

  defp apply_url_prefix_filter(query, [p1]) do
    Ash.Query.filter(query, expr(like(url, ^p1)))
  end

  defp apply_url_prefix_filter(query, [p1, p2]) do
    Ash.Query.filter(query, expr(like(url, ^p1) or like(url, ^p2)))
  end

  defp apply_url_prefix_filter(query, patterns) do
    Ash.Query.filter(query, expr(fragment("? LIKE ANY(?)", url, ^patterns)))
  end

  # DB-side narrowing for a host/path mock, over-inclusive like the rest: an
  # exact host gives every scheme and port spelling of that host, a
  # `*.example.com` host every host below it; without a host, a literal path
  # gives a contains-match on it; anything else (a regex host, a pattern
  # path) leaves the pool unnarrowed for Elixir to filter.
  defp endpoint_like_variants(%{host_pattern: host_pattern, conditions: conditions}) do
    path =
      Enum.find_value(conditions, fn condition ->
        if condition["type"] == "path" and literal_endpoint_pattern?(condition),
          do: endpoint_pattern(condition)
      end)

    case host_like_heads(host_pattern || legacy_host(conditions)) do
      [_ | _] = heads ->
        for head <- heads, sep <- ["/", ":", "?"], do: head <> escape_like(sep) <> "%"

      [] when is_binary(path) ->
        ["%" <> escape_like(path) <> "%"]

      [] ->
        []
    end
  end

  defp host_like_heads(nil), do: []

  defp host_like_heads(pattern) do
    case HostPattern.parse(pattern) do
      {:ok, {:exact, host, _port}} ->
        for scheme <- ["http", "https"], do: escape_like("#{scheme}://#{host}")

      {:ok, {:suffix, suffix, _port}} ->
        for scheme <- ["http", "https"],
            do: escape_like("#{scheme}://") <> "%" <> escape_like(".#{suffix}")

      _ ->
        []
    end
  end

  # A host condition from before the Host field (`NoHostConditions` refuses
  # new ones), read as an exact host when its operator allows.
  defp legacy_host(conditions) do
    Enum.find_value(conditions, fn condition ->
      if condition["type"] == "host" and literal_endpoint_pattern?(condition),
        do: endpoint_pattern(condition)
    end)
  end

  defp literal_endpoint_pattern?(condition) do
    pattern = endpoint_pattern(condition)
    operator = Map.get(condition, "operator", "equals")

    pattern != "" and operator in ["equals", "starts_with", "equals_with_query"] and
      not String.contains?(pattern, ["*", "{", "?"])
  end

  # The condition's pattern as text. A port condition stores its value as an
  # integer (`%{"type" => "port", "value" => 8091}`), and an empty "pattern"
  # must not hide a filled "value".
  defp endpoint_pattern(condition) do
    Enum.find_value([condition["pattern"], condition["value"]], "", fn
      value when is_binary(value) -> if String.trim(value) != "", do: String.trim(value)
      value when is_integer(value) -> Integer.to_string(value)
      _ -> nil
    end)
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

  defp classify_score_and_gate(exchanges, strategy, test, weights, threshold, limit) do
    Logger.info("[SimilarityMatcher] Query returned #{length(exchanges)} total exchanges")

    {matching_exchanges, template_drift} = classify_exchanges(exchanges, strategy)

    Logger.info(
      "[SimilarityMatcher] Found #{length(matching_exchanges)} identity exchanges and " <>
        "#{length(template_drift)} template-only (drift) exchanges"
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

    {adoptable, gate_failures} = gate_identity_matches(sourceable, test)

    matches =
      adoptable
      |> sample_with_recency_bias(limit)
      |> Enum.sort_by(fn %{score: score} -> score end, :desc)

    # Every drift entry says how it joined this endpoint's traffic (`via`), so
    # the review can show why the sample is evidence. A score-only mock has no
    # endpoint at all: a gate failure there is just other traffic, never drift.
    drift_pool =
      case strategy do
        :none ->
          []

        _ ->
          Enum.map(template_drift, &%{exchange: &1, reason: :template_only, via: :url_template}) ++
            Enum.map(gate_failures, &Map.put(&1, :via, pool_via(strategy)))
      end

    %{
      matches: matches,
      drift_pool: drift_pool,
      status_counts: status_counts,
      status_examples: status_examples,
      examined: length(above_threshold)
    }
  end

  # -- Classification ----------------------------------------------------------

  defp classify_exchanges(exchanges, :none), do: {exchanges, []}

  defp classify_exchanges(exchanges, {:literal, normalized_url, template}) do
    log_first_exchange_comparison(exchanges, normalized_url)

    {identity, drift} =
      Enum.reduce(exchanges, {[], []}, fn exchange, {identity, drift} ->
        cond do
          normalize_url_for_comparison(exchange.url) == normalized_url ->
            {[exchange | identity], drift}

          template != nil and EndpointTemplate.match?(template, exchange.url) ->
            {identity, [exchange | drift]}

          true ->
            {identity, drift}
        end
      end)

    {Enum.reverse(identity), Enum.reverse(drift)}
  end

  defp classify_exchanges(exchanges, {:condition, condition}) do
    {Enum.filter(exchanges, &url_condition_matches?(condition, &1)), []}
  end

  defp classify_exchanges(
         exchanges,
         {:endpoint, %{host_pattern: host_pattern, conditions: conditions}}
       ) do
    {Enum.filter(exchanges, fn exchange ->
       request = RequestIdentity.build_request(exchange, fn -> nil end)

       TestMatcher.host_pattern_matches?(host_pattern, request) and
         Enum.all?(conditions, &ConditionEvaluator.condition_matches?(&1, request))
     end), []}
  end

  # Per-exchange matching for wildcard/regex url conditions (and the host and
  # path conditions of an `{:endpoint, _}` mock) delegates to the
  # serving-time evaluator — literal equality on a pattern can never match
  # (the historical zero-coverage defect for such mocks).
  defp url_condition_matches?(condition, exchange) do
    request = RequestIdentity.build_request(exchange, fn -> nil end)
    ConditionEvaluator.condition_matches?(condition, request)
  end

  # -- Relevance gate (contract §3) ---------------------------------------------

  # Splits the scored identity pool into adoptable matches (the mock's own
  # conditions match AND query/body identity holds) and drift evidence with a
  # classified reason. Evaluation is capped at @gate_cap exchanges per run,
  # newest-biased, with bodies loaded lazily by RequestIdentity.
  defp gate_identity_matches(scored, test) do
    sampled = sample_with_recency_bias(scored, @gate_cap)
    truncated = length(scored) - length(sampled)

    if truncated > 0 do
      Logger.info(
        "[SimilarityMatcher] Condition-eval cap: gating #{length(sampled)} of " <>
          "#{length(scored)} identity exchanges for test #{test.id}"
      )
    end

    test_body_loader = memoized_test_body_loader(test, sampled)

    {matches, drift} =
      Enum.reduce(sampled, {[], []}, fn %{exchange: exchange, score: score}, {matches, drift} ->
        request =
          RequestIdentity.build_request(exchange, fn -> ResponseDiffer.request_body(exchange) end)

        case RequestIdentity.evaluate(test, request,
               test_body_loader: test_body_loader,
               body: body_rule(test)
             ) do
          {:adoptable, explanation} ->
            explanation = Map.put(explanation, "dimensions", dimension_scores_for(test, exchange))
            {[%{exchange: exchange, score: score, explanation: explanation} | matches], drift}

          {:drift, reason} ->
            Logger.debug(
              "[SimilarityMatcher] Exchange #{exchange.id} fails the relevance gate for " <>
                "test #{test.id}: #{reason}"
            )

            {matches, [%{exchange: exchange, reason: reason} | drift]}
        end
      end)

    {Enum.reverse(matches), Enum.reverse(drift)}
  end

  # A pipeline test's stub is one recorded request: only an equal body is
  # that request (FR-042). A mock answers every body of its shape, so one of
  # the same key paths is its request too.
  defp body_rule(%Alternera.Testing.StubView{}), do: :equal
  defp body_rule(_mock), do: :structural

  # The mock's recorded request body is the SAME bytes for every exchange in
  # the batch, so it is read at most once per run instead of once per gated
  # exchange (up to @gate_cap storage reads for a file-backed body).
  #
  # Laziness is preserved where it matters: `RequestIdentity` only asks for the
  # body on body-carrying methods, so the read is skipped entirely unless some
  # sampled exchange actually carries one.
  defp memoized_test_body_loader(test, sampled) do
    if Enum.any?(sampled, fn %{exchange: exchange} ->
         RequestIdentity.body_method?(exchange.method)
       end) do
      body = ResponseDiffer.request_body(test)
      fn -> body end
    else
      fn -> nil end
    end
  end

  # Display-only score breakdown for the pairing explanation (string keys —
  # the payload rides JSONB).
  defp dimension_scores_for(test, exchange) do
    Map.new(dimension_scores(test, exchange), fn {dimension, score} ->
      {to_string(dimension), score}
    end)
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
    scores = dimension_scores(test, exchange)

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

  defp dimension_scores(test, exchange) do
    %{
      method: score_method_match(test, exchange),
      path: score_path_match(test, exchange),
      domain: score_domain_match(test, exchange),
      query_params: score_query_params_match(test, exchange),
      headers: score_headers_match(test, exchange),
      status_code: score_status_code_match(test, exchange)
    }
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

  # The first enabled url condition itself (not just its pattern) — the
  # matching strategy needs the operator too.
  defp get_test_url_condition(%{conditions: conditions}) when is_map(conditions) do
    conditions
    |> Enum.find_value(fn {_key, condition} ->
      if is_map(condition) and condition["type"] == "url" and
           Map.get(condition, "enabled", true) do
        condition
      end
    end)
  end

  defp get_test_url_condition(_test), do: nil

  # What defines the endpoint of a mock that has no url condition: its Host
  # field and its enabled path and port conditions (and a legacy host
  # condition, from before the Host field), and an equality condition on a
  # header that names the endpoint (`RequestIdentity.endpoint_header?/1`:
  # a plugin host call's route, every route of a host sharing its path).
  defp endpoint_definition(test) do
    conditions =
      case Map.get(test, :conditions) do
        conditions when is_map(conditions) ->
          conditions
          |> Map.values()
          |> Enum.filter(fn condition ->
            is_map(condition) and endpoint_condition?(condition) and
              Map.get(condition, "enabled", true) and endpoint_pattern(condition) != ""
          end)

        _ ->
          []
      end

    host_pattern =
      case Map.get(test, :host_pattern) do
        pattern when is_binary(pattern) and pattern != "" -> pattern
        _ -> nil
      end

    %{host_pattern: host_pattern, conditions: conditions}
  end

  defp endpoint_condition?(%{"type" => type}) when type in ["host", "path", "port"], do: true

  defp endpoint_condition?(%{"type" => "header"} = condition) do
    Map.get(condition, "operator", "equals") == "equals" and
      RequestIdentity.endpoint_header?(condition["field"] || condition["name"])
  end

  defp endpoint_condition?(_condition), do: false

  # How an identity-pool exchange came to be this endpoint's traffic.
  defp pool_via({:literal, _normalized, _template}), do: :url
  defp pool_via({:condition, _condition}), do: :url_condition
  defp pool_via({:endpoint, _endpoint}), do: :host_path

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

  @doc """
  Whether a URL matches a `*`-wildcard pattern.

  Escapes the pattern BEFORE expanding wildcards — the historical order
  (expand `*` to `.*`, then escape `.`) destroyed the expansion, so wildcard
  patterns only ever matched their own literal text.
  """
  def matches_pattern?(url, pattern) when is_binary(url) and is_binary(pattern) do
    regex_pattern =
      pattern
      |> Regex.escape()
      |> String.replace("\\*", ".*")
      |> then(&("^" <> &1 <> "$"))

    case Regex.compile(regex_pattern) do
      {:ok, regex} -> RegexCache.match_compiled?(regex, url)
      {:error, _} -> false
    end
  end

  def matches_pattern?(_url, _pattern), do: false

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

      ControlHeaders.control?(key_lower) or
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
