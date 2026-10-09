defmodule ReactiveProxy.Pipelines.Matcher do
  @moduledoc """
  Pattern matching logic for pipelines.
  Handles wildcard patterns, regex compilation, and condition evaluation.
  """

  require Logger
  alias ReactiveProxy.Proxy.HttpUtils
  alias ReactiveProxy.RegexCache
  alias ReactiveProxy.Testing.ConditionEvaluator

  @body_condition_types ~w(request_body request_body_json request_body_xml)

  @doc """
  Compiles a host pattern into a regex for efficient matching.
  Supports wildcards (*) and exact matches.
  Uses ETS cache to avoid recompilation.
  """
  def compile_pattern(pattern) when is_binary(pattern) do
    # Try to get from cache first
    case :ets.lookup(:pipelines_cache, {:pattern, pattern}) do
      [{{:pattern, ^pattern}, compiled_regex}] ->
        compiled_regex

      [] ->
        # Compile and cache
        compiled = do_compile_pattern(pattern)
        :ets.insert(:pipelines_cache, {{:pattern, pattern}, compiled})
        compiled
    end
  end

  def compile_pattern(_), do: nil

  @doc """
  Checks if a pipeline matches the given request.
  Evaluates both host pattern and additional conditions.
  """
  def matches?(pipeline, request) do
    host_match = host_matches?(pipeline, request)
    conditions_match = conditions_match?(pipeline, request)

    host_match && conditions_match
  end

  @doc """
  Matching entry point for compiled pipeline modules
  (`ReactiveProxy.Pipelines.Compiler`). Takes the pipeline's baked
  `host_pattern` and `conditions` and evaluates them against the request with
  exactly the interpreted matcher's semantics — compiled and interpreted pipeline
  matching agree by construction because this IS the interpreted matcher.

  ## API stability

  Compiled pipeline modules are stored as bytecode in the database and loaded
  across releases. Do not rename or change the signature of this function —
  extend additively instead.
  """
  def compiled_pipeline_matches?(host_pattern, conditions, request) do
    matches?(%{host_pattern: host_pattern, conditions: conditions || []}, request)
  end

  @doc """
  Host-only entry point for compiled pipeline modules: used when the module's
  function head already proved every condition but not the host pattern.

  Same API-stability rules as `compiled_pipeline_matches?/3`.
  """
  def compiled_host_matches?(host_pattern, request) do
    host_matches?(%{host_pattern: host_pattern}, request)
  end

  @doc """
  Conditions-only entry point for compiled pipeline modules: used when the
  module's function head already proved the host pattern (and possibly some
  conditions), leaving only the residual conditions to evaluate.

  Same API-stability rules as `compiled_pipeline_matches?/3`.
  """
  def compiled_conditions_match?(conditions, request) do
    conditions_match?(%{conditions: conditions || []}, request)
  end

  @doc """
  Checks if a host pattern matches a given host string.
  Used for determining if any pipeline could potentially match a host.
  Does NOT check other conditions (path, headers, etc.).
  """
  def host_pattern_matches?(pattern, host) when is_binary(pattern) and is_binary(host) do
    # Handle patterns with ports - extract just the host part
    {pattern_host, _pattern_port} = split_host_port(pattern)

    # For patterns with ports, we only match the host part here
    # (port matching would need to be done separately with request port)
    pattern_to_check = pattern_host || pattern

    case compile_pattern(pattern_to_check) do
      %Regex{} = regex -> RegexCache.match_compiled?(regex, host)
      nil -> false
    end
  end

  def host_pattern_matches?(_, _), do: false

  @doc """
  Checks if the host pattern matches the request host.
  Handles patterns with explicit ports (e.g., "example.com:443").
  """
  def host_matches?(pipeline, request) do
    pattern = pipeline.host_pattern

    # Check if the pattern includes a port
    {pattern_host, pattern_port} = split_host_port(pattern)

    # Get request host (without port) and port separately
    request_host = get_request_host(request)
    request_port = request[:port] || HttpUtils.extract_port_from_request(request)

    # First check if the host part matches
    # Note: Don't use the pre-compiled pattern if we split off a port,
    # as it was compiled from the full pattern including port
    host_pattern_matches =
      if pattern_port do
        # Pattern had a port, so compile just the host part
        case compile_pattern(pattern_host) do
          %Regex{} = regex ->
            RegexCache.match_compiled?(regex, request_host)

          nil ->
            false
        end
      else
        # No port in pattern, can use the pre-compiled pattern
        case pipeline[:compiled_pattern] || compile_pattern(pattern_host) do
          %Regex{} = regex ->
            RegexCache.match_compiled?(regex, request_host)

          nil ->
            false
        end
      end

    # If host matches and pattern had a port, also check port
    if host_pattern_matches && pattern_port do
      request_port == pattern_port
    else
      host_pattern_matches
    end
  end

  # Helper to split host:port pattern
  defp split_host_port(pattern) when is_binary(pattern) do
    # Don't split if it's a regex pattern or wildcard without port
    if String.starts_with?(pattern, "^") || String.contains?(pattern, "*") do
      # For wildcards and regex, check if there's a port at the end
      case Regex.run(~r/^(.+):(\d+)$/, pattern) do
        [_, host, port_str] ->
          case Integer.parse(port_str) do
            {port, ""} -> {host, port}
            _ -> {pattern, nil}
          end

        _ ->
          {pattern, nil}
      end
    else
      # For exact matches, use the utility function
      HttpUtils.parse_host_port(pattern)
    end
  end

  defp split_host_port(_), do: {nil, nil}

  @doc """
  Evaluates all conditions in the pipeline against the request.
  """
  def conditions_match?(pipeline, request) do
    conditions = pipeline.conditions || []

    # Conditions are stored as an array of condition objects
    if is_list(conditions) do
      Enum.all?(conditions, &condition_holds?(&1, request))
    else
      # No conditions means it matches
      true
    end
  end

  @node_condition_types ~w(var response_status error)

  # What each head condition type reads and the operators its clause
  # below tells apart; any other operator is read as `equals`. Kept here,
  # beside `evaluate_condition_object/2`, so a change to a clause is a
  # change to this table (`Pipelines.Catalogue` reports it to the APIs).
  @match_vocabulary %{
    "path" => %{
      operators: ~w(equals starts_with contains regex matches),
      keys: %{"pattern" => "the request path; `matches` takes a glob or a regex starting with ^"}
    },
    "method" => %{
      operators: ~w(equals),
      keys: %{"value" => "a method or a list of methods, any case"}
    },
    "header" => %{
      operators: ~w(exists equals contains_key),
      keys: %{
        "pattern" => "the header name, any case; a `*` makes it a prefix",
        "value" =>
          "the value to equal; without one the condition asks whether the header is present"
      }
    },
    "headers" => %{
      operators: ~w(exists equals contains_key),
      keys: %{
        "pattern" => "the header name, any case; a `*` makes it a prefix",
        "value" =>
          "the value to equal; without one the condition asks whether the header is present"
      }
    },
    "query" => %{
      operators: ~w(exists equals),
      keys: %{
        "pattern" => "the query parameter name",
        "value" =>
          "the value to equal; without one the condition asks whether the parameter is present"
      }
    },
    "protocol" => %{operators: ~w(equals), keys: %{"value" => "http or https"}},
    "port" => %{operators: ~w(equals), keys: %{"value" => "the port the request was sent to"}},
    "client_ip" => %{
      operators: ~w(equals starts_with contains regex in_list),
      keys: %{"pattern" => "an address, a prefix, a regex or a comma-separated list"}
    },
    "proxy_user" => %{
      operators: ~w(equals),
      keys: %{"value" => "the id of the proxy user the request authenticated as"}
    },
    "url" => %{
      operators: ~w(equals equals_without_query starts_with contains regex wildcard),
      keys: %{"pattern" => "the full request URL"}
    },
    "boolean" => %{
      operators: ~w(equals),
      keys: %{"field" => "ssl or has_request_body", "value" => "true or false"}
    }
  }

  @doc """
  The head condition types with what each reads (`keys`, a description per
  key) and the operators it tells apart. Every condition also takes
  `negate`. Body types (`request_body`, `request_body_json`,
  `request_body_xml`) are left out: they serve the pipeline match only.
  """
  @spec match_vocabulary() :: %{String.t() => %{operators: [String.t()], keys: map()}}
  def match_vocabulary, do: @match_vocabulary

  @doc "The operators each head condition type tells apart (`match_vocabulary/0`)."
  @spec match_operators() :: %{String.t() => [String.t()]}
  def match_operators, do: Map.new(@match_vocabulary, fn {type, v} -> {type, v.operators} end)

  @doc """
  The condition types a `choice` branch or a `try` catch may use besides
  the pipeline match's own vocabulary: `var` (an exchange variable),
  `response_status` and `error` (the error a catch or On error handles).
  """
  @spec node_condition_types() :: [String.t()]
  def node_condition_types, do: @node_condition_types

  @doc """
  Whether every condition of a `choice` branch or a `try` catch holds
  (`Pipelines.Runner`). `subject` holds what they read: `:request`,
  `:response` (nil before the response), `:vars` and `:error` (nil outside
  a catch or On error). An empty list holds.

  The pipeline match's types read the request as `matches?/2` does; a body
  condition never holds here (they are refused at save: a branch is
  decided on the head). The node types:

    * `var` — `name`, `operator` (`equals`, `not_equals`, `exists`,
      `contains`, `regex`), `value`. A variable that is not text is
      compared as its JSON;
    * `response_status` — `operator` (`equals`, `in_list`, `class` like
      `"5xx"`, `range` like `"500-599"`), `value`; never holds without a
      response;
    * `error` — `name` (`type`, `message`, `step_id`, `status`,
      `attempt`), `operator` and `value` as for `var`; never holds outside
      a catch or On error.

  `negate` inverts any of them.
  """
  @spec node_matches?([map()] | nil, map()) :: boolean()
  def node_matches?(nil, _subject), do: true

  def node_matches?(conditions, subject) when is_list(conditions) do
    request = Map.put(Map.get(subject, :request) || %{}, :body_match, :unavailable)
    Enum.all?(conditions, &node_condition_holds?(&1, request, subject))
  end

  defp node_condition_holds?(%{"type" => type} = condition, _request, subject)
       when type in @node_condition_types do
    result = evaluate_node_condition(condition, subject)
    if negated?(condition), do: not result, else: result
  end

  defp node_condition_holds?(condition, request, _subject),
    do: condition_holds?(condition, request)

  defp evaluate_node_condition(%{"type" => "var"} = condition, subject) do
    vars = Map.get(subject, :vars) || %{}
    compare_value(condition, Map.fetch(vars, Map.get(condition, "name")))
  end

  defp evaluate_node_condition(%{"type" => "error"} = condition, subject) do
    case Map.get(subject, :error) do
      nil ->
        false

      error ->
        value = error |> Map.from_struct() |> Map.get(error_field(Map.get(condition, "name")))
        compare_value(condition, if(is_nil(value), do: :error, else: {:ok, value}))
    end
  end

  defp evaluate_node_condition(%{"type" => "response_status"} = condition, subject) do
    case response_status(Map.get(subject, :response)) do
      status when is_integer(status) ->
        status_holds?(
          Map.get(condition, "operator", "equals"),
          status,
          Map.get(condition, "value")
        )

      _none ->
        false
    end
  end

  @error_fields %{
    "type" => :type,
    "message" => :message,
    "step_id" => :step_id,
    "status" => :status,
    "attempt" => :attempt
  }

  defp error_field(name), do: Map.get(@error_fields, name, :type)

  defp response_status(%{status: status}) when is_integer(status), do: status
  defp response_status(%{status_code: status}) when is_integer(status), do: status
  defp response_status(_response), do: nil

  # `found` is `{:ok, value}` or `:error` (absent).
  defp compare_value(condition, found) do
    expected = Map.get(condition, "value")

    case {Map.get(condition, "operator", "equals"), found} do
      {"exists", found} -> match?({:ok, _}, found)
      {"not_equals", :error} -> true
      {_operator, :error} -> false
      {"equals", {:ok, value}} -> value_text(value) == value_text(expected)
      {"not_equals", {:ok, value}} -> value_text(value) != value_text(expected)
      {"contains", {:ok, value}} -> String.contains?(value_text(value), value_text(expected))
      {"regex", {:ok, value}} -> regex_holds?(value_text(value), expected)
      {_other, _found} -> false
    end
  end

  defp regex_holds?(text, pattern) when is_binary(pattern), do: RegexCache.match?(pattern, text)

  defp regex_holds?(_text, _pattern), do: false

  defp value_text(nil), do: ""
  defp value_text(value) when is_binary(value), do: value
  defp value_text(value) when is_number(value) or is_boolean(value), do: to_string(value)
  defp value_text(value) when is_atom(value), do: Atom.to_string(value)

  defp value_text(value) do
    case Jason.encode(value) do
      {:ok, text} -> text
      {:error, _reason} -> inspect(value)
    end
  end

  defp status_holds?("equals", status, value),
    do: to_string(status) == value_text(value) |> String.trim()

  defp status_holds?("in_list", status, value) when is_list(value),
    do: Enum.any?(value, &(value_text(&1) |> String.trim() == to_string(status)))

  defp status_holds?("in_list", status, value),
    do: status_holds?("in_list", status, value |> value_text() |> String.split(",", trim: true))

  defp status_holds?("class", status, value) do
    case value |> value_text() |> String.trim() |> String.downcase() do
      <<digit, "xx">> when digit in ?1..?5 -> div(status, 100) == digit - ?0
      _other -> false
    end
  end

  defp status_holds?("range", status, value) do
    with [low, high] <- value |> value_text() |> String.split("-", parts: 2),
         {low, ""} <- low |> String.trim() |> Integer.parse(),
         {high, ""} <- high |> String.trim() |> Integer.parse() do
      status >= low and status <= high
    else
      _ -> false
    end
  end

  defp status_holds?(_operator, _status, _value), do: false

  @doc """
  Whether a condition object carries `negate: true`.

  Conditions come out of JSONB with string keys and, through the API, the
  flag may arrive as the string `"true"`. The compiler asks the same
  question to keep a negated condition out of a clause head.
  """
  def negated?(condition) when is_map(condition) do
    Map.get(condition, "negate") in [true, "true"]
  end

  def negated?(_condition), do: false

  @doc """
  Whether a condition reads the request body (`request_body`,
  `request_body_json`, `request_body_xml`, the types tests use).
  """
  @spec body_condition?(term()) :: boolean()
  def body_condition?(%{"type" => type}), do: type in @body_condition_types
  def body_condition?(_condition), do: false

  # Private Functions

  # A request whose body has not been read carries `:body_match`
  # (`Pipelines.BodyMatch`), and a body condition is then answered as a
  # whole, negation included: `:assumed` passes it and `:unavailable` fails
  # it. Answering before the negation is applied would make a negated body
  # condition fail under `:assumed`, and a pipeline with a plain and a negated
  # body condition could never be found to need its body.
  defp condition_holds?(%{"type" => type}, %{body_match: :assumed})
       when type in @body_condition_types,
       do: true

  defp condition_holds?(%{"type" => type}, %{body_match: :unavailable})
       when type in @body_condition_types,
       do: false

  defp condition_holds?(condition, request) do
    result = evaluate_condition_object(condition, request)
    if negated?(condition), do: not result, else: result
  end

  # All evaluate_condition_object/2 clauses grouped together
  defp evaluate_condition_object(
         %{"type" => "path"} = condition,
         request
       ) do
    # Support both "pattern" and "value" keys for path conditions
    pattern = Map.get(condition, "pattern") || Map.get(condition, "value", "")
    request_path = request[:path] || "/"
    comparison = Map.get(condition, "operator", "equals")
    evaluate_path_comparison(comparison, request_path, pattern)
  end

  defp evaluate_condition_object(
         %{"type" => "method", "value" => allowed_methods} = condition,
         request
       ) do
    # Handle both "value" and "comparison" fields
    comparison = Map.get(condition, "operator") || Map.get(condition, "comparison", "equals")
    request_method = String.upcase(to_string(request[:method] || ""))
    methods = if is_list(allowed_methods), do: allowed_methods, else: [allowed_methods]

    case comparison do
      "equals" ->
        request_method in Enum.map(methods, &String.upcase/1)

      _ ->
        request_method in Enum.map(methods, &String.upcase/1)
    end
  end

  defp evaluate_condition_object(
         %{"type" => "headers"} = condition,
         request
       ) do
    # Support multiple key formats: pattern, name, key, field (for compatibility with different UIs)
    pattern =
      Map.get(condition, "pattern") || Map.get(condition, "name") ||
        Map.get(condition, "key") || Map.get(condition, "field")

    comparison = Map.get(condition, "operator") || Map.get(condition, "comparison", "equals")
    request_headers = normalize_headers(request[:headers] || %{})

    # Handle "contains_key" - header name is in the "value" field, check existence
    {header_name, expected_value} =
      if comparison == "contains_key" do
        # For contains_key, the header name is in "value", not in pattern/name/key
        {Map.get(condition, "value"), nil}
      else
        # An empty value is no value: the condition then asks whether the
        # header is present, which is what the pipeline editor's Headers
        # condition (a name only) means.
        {pattern, blank_to_nil(Map.get(condition, "value"))}
      end

    evaluate_header_comparison(comparison, header_name, expected_value, request_headers)
  end

  defp evaluate_condition_object(
         %{"type" => "header"} = condition,
         request
       ) do
    # Delegate to headers handler
    evaluate_condition_object(Map.put(condition, "type", "headers"), request)
  end

  defp evaluate_condition_object(
         %{"type" => "query"} = condition,
         request
       ) do
    pattern = Map.get(condition, "pattern") || Map.get(condition, "name")
    # An empty value is no value; see the headers clause above.
    expected_value = blank_to_nil(Map.get(condition, "value"))
    comparison = Map.get(condition, "operator") || Map.get(condition, "comparison", "equals")

    query_params = parse_query_string(request[:query_string] || "")

    case comparison do
      "exists" ->
        # Check if parameter exists
        Map.has_key?(query_params, pattern)

      "equals" when is_nil(expected_value) ->
        # A name without a value asks whether the parameter is present
        Map.has_key?(query_params, pattern)

      "equals" ->
        # Check if parameter has expected value
        actual_value = Map.get(query_params, pattern)
        actual_value == expected_value

      _ ->
        # Default behavior
        actual_value = Map.get(query_params, pattern)

        case expected_value do
          nil -> Map.has_key?(query_params, pattern)
          value -> actual_value == value
        end
    end
  end

  defp evaluate_condition_object(
         %{"type" => "protocol", "value" => expected_protocol} = condition,
         request
       ) do
    comparison = Map.get(condition, "operator") || Map.get(condition, "comparison", "equals")

    # Try to extract scheme from URL if scheme field is not present
    request_scheme =
      if request[:scheme] do
        String.downcase(to_string(request[:scheme]))
      else
        # Try to extract from URL
        case request[:url] do
          url when is_binary(url) ->
            cond do
              String.starts_with?(url, "https://") -> "https"
              String.starts_with?(url, "http://") -> "http"
              true -> "http"
            end

          _ ->
            "http"
        end
      end

    case comparison do
      "equals" ->
        String.downcase(expected_protocol) == request_scheme

      _ ->
        String.downcase(expected_protocol) == request_scheme
    end
  end

  defp evaluate_condition_object(%{"type" => "port", "value" => expected_port}, request) do
    request_port = extract_port_from_request(request)

    case {expected_port, request_port} do
      {port, port} when is_integer(port) ->
        true

      {port_str, port} when is_binary(port_str) and is_integer(port) ->
        case Integer.parse(port_str) do
          {parsed, ""} -> parsed == port
          _ -> false
        end

      _ ->
        false
    end
  end

  defp evaluate_condition_object(%{"type" => "client_ip"} = condition, request) do
    pattern = Map.get(condition, "pattern") || Map.get(condition, "value", "")
    operator = Map.get(condition, "operator", "equals")
    request_ip = request[:client_ip] || ""

    evaluate_ip_comparison(operator, request_ip, pattern)
  end

  # The proxy user the request authenticated as. A request with none — the
  # reverse proxy, an internal replay, an unauthenticated forward listener —
  # matches no proxy_user condition, and a negated one matches it.
  defp evaluate_condition_object(%{"type" => "proxy_user"} = condition, request) do
    expected = Map.get(condition, "value")
    actual = request_proxy_user_id(request)

    is_binary(expected) and expected != "" and actual == expected
  end

  defp evaluate_condition_object(
         %{"type" => "boolean", "field" => field, "value" => expected_value},
         request
       ) do
    actual_value = get_boolean_field(field, request)
    expected_bool = parse_boolean(expected_value)
    actual_value == expected_bool
  end

  defp evaluate_condition_object(%{"type" => "url"} = condition, request) do
    pattern = String.trim(Map.get(condition, "pattern") || Map.get(condition, "value", ""))
    operator = Map.get(condition, "operator", "equals")

    request_url = build_url_from_request(request)
    normalized_request = normalize_url(request_url)
    normalized_pattern = normalize_url(pattern)

    {final_request, final_pattern} =
      if operator == "equals_without_query",
        do: {strip_url_query(normalized_request), strip_url_query(normalized_pattern)},
        else: {normalized_request, normalized_pattern}

    evaluate_url_comparison(operator, final_request, final_pattern)
  end

  # Body conditions have the shape and the semantics of the test conditions of
  # the same type, so they are answered by the one implementation of those.
  # The request carries the decoded body under `:body` (the codec put it
  # there after reading it within the tenant's `body_match_max_bytes`).
  defp evaluate_condition_object(%{"type" => type} = condition, request)
       when type in @body_condition_types do
    ConditionEvaluator.condition_matches?(condition, request)
  end

  defp evaluate_condition_object(condition, _request) do
    Logger.debug("Unknown condition format: #{inspect(condition)}")
    # Unknown conditions don't block matching
    true
  end

  # URL comparison helpers

  defp build_url_from_request(request) do
    scheme = request[:scheme] || "http"
    host = get_request_host(request)
    port = request[:port]
    path = request[:path] || "/"
    query = request[:query_string]
    base = build_base_url(scheme, host, port)
    if query && query != "", do: "#{base}#{path}?#{query}", else: "#{base}#{path}"
  end

  # Strips the default port for the scheme so that https://host/path and
  # https://host:443/path compare as equal, and likewise for http/:80.
  defp normalize_url(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: nil} ->
        url

      %URI{scheme: scheme, host: host, port: port, path: path, query: query} ->
        base = build_base_url(scheme, host, port)
        normalized_path = path || "/"
        if query, do: "#{base}#{normalized_path}?#{query}", else: "#{base}#{normalized_path}"
    end
  end

  defp normalize_url(url), do: url

  defp build_base_url(scheme, host, port) do
    cond do
      scheme == "https" and port in [nil, 443] -> "https://#{host}"
      scheme == "http" and port in [nil, 80] -> "http://#{host}"
      is_nil(port) -> "#{scheme}://#{host}"
      true -> "#{scheme}://#{host}:#{port}"
    end
  end

  defp strip_url_query(url) when is_binary(url) do
    case String.split(url, "?", parts: 2) do
      [base, _] -> base
      [base] -> base
    end
  end

  defp strip_url_query(url), do: url

  defp evaluate_url_comparison("starts_with", request_url, pattern),
    do: String.starts_with?(request_url, pattern)

  defp evaluate_url_comparison("contains", request_url, pattern),
    do: String.contains?(request_url, pattern)

  defp evaluate_url_comparison("regex", request_url, pattern),
    do: RegexCache.match?(pattern, request_url)

  defp evaluate_url_comparison("wildcard", request_url, pattern) do
    case do_compile_pattern(pattern) do
      %Regex{} = regex -> RegexCache.match_compiled?(regex, request_url)
      nil -> false
    end
  end

  defp evaluate_url_comparison(_other, request_url, pattern),
    do: request_url == pattern

  # Helper functions for path comparison
  defp evaluate_path_comparison("matches", request_path, pattern) do
    # Use do_compile_pattern which handles both regex (starting with ^) and wildcard patterns
    pattern_regex = do_compile_pattern(pattern)
    pattern_regex && RegexCache.match_compiled?(pattern_regex, request_path)
  end

  defp evaluate_path_comparison("equals", request_path, pattern) do
    paths_equal?(request_path, pattern)
  end

  defp evaluate_path_comparison("starts_with", request_path, pattern) do
    normalized_request = String.trim_leading(request_path, "/")
    normalized_pattern = String.trim_leading(pattern, "/")

    String.starts_with?(request_path, pattern) ||
      String.starts_with?(normalized_request, normalized_pattern)
  end

  defp evaluate_path_comparison("contains", request_path, pattern) do
    String.contains?(request_path, pattern)
  end

  defp evaluate_path_comparison("regex", request_path, pattern) do
    RegexCache.match?(pattern, request_path)
  end

  defp evaluate_path_comparison(_other, request_path, pattern) do
    paths_equal?(request_path, pattern)
  end

  defp paths_equal?(request_path, pattern) do
    normalized_request = String.trim_leading(request_path, "/")
    normalized_pattern = String.trim_leading(pattern, "/")
    request_path == pattern || normalized_request == normalized_pattern
  end

  # Helper functions for IP address comparison
  defp evaluate_ip_comparison("equals", request_ip, pattern) do
    request_ip == pattern
  end

  defp evaluate_ip_comparison("starts_with", request_ip, pattern) do
    String.starts_with?(request_ip, pattern)
  end

  defp evaluate_ip_comparison("contains", request_ip, pattern) do
    String.contains?(request_ip, pattern)
  end

  defp evaluate_ip_comparison("regex", request_ip, pattern) do
    RegexCache.match?(pattern, request_ip)
  end

  defp evaluate_ip_comparison("in_list", request_ip, pattern) do
    # Pattern is a comma-separated list of IPs
    pattern
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.member?(request_ip)
  end

  defp evaluate_ip_comparison(_other, request_ip, pattern) do
    # Default to equals
    request_ip == pattern
  end

  # Helper functions for header comparison
  defp evaluate_header_comparison("exists", pattern, _expected_value, headers) do
    header_exists?(pattern, headers)
  end

  defp evaluate_header_comparison("contains_key", pattern, _expected_value, headers) do
    # contains_key is an alias for exists - checks if header is present
    header_exists?(pattern, headers)
  end

  # A name without a value asks whether the header is present.
  defp evaluate_header_comparison("equals", pattern, nil, headers) do
    header_exists?(pattern, headers)
  end

  defp evaluate_header_comparison("equals", pattern, expected_value, headers) do
    header_matches_value?(pattern, expected_value, headers)
  end

  defp evaluate_header_comparison(_other, pattern, nil, headers) do
    header_exists?(pattern, headers)
  end

  defp evaluate_header_comparison(_other, pattern, expected_value, headers) do
    header_matches_value?(pattern, expected_value, headers)
  end

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value

  defp header_exists?(nil, _headers), do: false
  defp header_exists?("", _headers), do: false

  defp header_exists?(pattern, headers) when is_binary(pattern) do
    if String.contains?(pattern, "*") do
      prefix = pattern |> String.replace("*", "") |> String.downcase()
      Enum.any?(headers, fn {key, _value} -> String.starts_with?(key, prefix) end)
    else
      Map.has_key?(headers, String.downcase(pattern))
    end
  end

  defp header_matches_value?(nil, _expected_value, _headers), do: false
  defp header_matches_value?("", _expected_value, _headers), do: false

  defp header_matches_value?(pattern, expected_value, headers) when is_binary(pattern) do
    if String.contains?(pattern, "*") do
      prefix = pattern |> String.replace("*", "") |> String.downcase()

      Enum.any?(headers, fn {key, value} ->
        String.starts_with?(key, prefix) && value == expected_value
      end)
    else
      Map.get(headers, String.downcase(pattern)) == expected_value
    end
  end

  defp do_compile_pattern(pattern) do
    # Check if pattern is already in regex format (starts with ^)
    if String.starts_with?(pattern, "^") do
      case Regex.compile(pattern) do
        {:ok, regex} -> regex
        {:error, _} -> compile_wildcard_pattern(pattern)
      end
    else
      compile_wildcard_pattern(pattern)
    end
  end

  defp compile_wildcard_pattern(pattern) do
    # Escape special regex characters except *
    escaped =
      pattern
      |> String.replace(~r/([.+?^${}()|[\]\\])/, "\\\\\\1")
      # Convert * to regex .*
      |> String.replace("*", ".*")

    # Add anchors to ensure full match
    regex_pattern = "^#{escaped}$"

    # Case insensitive
    case Regex.compile(regex_pattern, "i") do
      {:ok, regex} ->
        regex

      {:error, reason} ->
        Logger.warning("Failed to compile pattern #{pattern}: #{inspect(reason)}")
        nil
    end
  end

  defp get_request_host(request) do
    HttpUtils.get_host_from_request(request)
  end

  defp normalize_headers(headers) do
    HttpUtils.normalize_headers(headers)
  end

  defp parse_query_string(query_string) do
    HttpUtils.parse_query_string(query_string)
  end

  defp extract_port_from_request(request) do
    HttpUtils.extract_port_from_request(request)
  end

  # Helper function to get boolean field value from request
  defp get_boolean_field("ssl", request) do
    # Check if request is over HTTPS/SSL
    scheme = request[:scheme] || "http"
    String.downcase(to_string(scheme)) == "https"
  end

  # Pipelines run before the request body has arrived, with an empty placeholder
  # under `:body`, so the codec states what the request head declares under
  # `:has_body`. The same convention as `Testing.ConditionEvaluator`.
  defp get_boolean_field("has_request_body", %{has_body: has_body}) when is_boolean(has_body),
    do: has_body

  defp get_boolean_field("has_request_body", request) do
    body = request[:body] || request[:request_body]
    body != nil and body != ""
  end

  defp get_boolean_field("has_query_params", request) do
    # Check if request has query parameters
    query_string = request[:query_string]
    query_string != nil and query_string != ""
  end

  defp get_boolean_field(_field, _request) do
    # Unknown field defaults to false
    false
  end

  # Helper function to parse boolean value
  defp parse_boolean(true), do: true
  defp parse_boolean(false), do: false
  defp parse_boolean("true"), do: true
  defp parse_boolean("false"), do: false
  defp parse_boolean(1), do: true
  defp parse_boolean(0), do: false
  defp parse_boolean("1"), do: true
  defp parse_boolean("0"), do: false
  defp parse_boolean(_), do: false

  @doc """
  The id of the proxy user a request authenticated as, or nil when it
  authenticated as none. Pipelines and tests both read it from `auth_info`.
  """
  def request_proxy_user_id(request) do
    case request[:auth_info] do
      %{proxy_user_id: id} when is_binary(id) -> id
      _ -> nil
    end
  end
end
