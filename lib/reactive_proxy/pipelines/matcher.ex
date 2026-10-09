defmodule ReactiveProxy.Pipelines.Matcher do
  @moduledoc """
  Pipeline matching: the host pattern, the node conditions of `choice`
  branches and `try` catches (`var`, `response_status`, `error`), and the
  entry points compiled pipeline modules call by name.

  What a match condition means is `ReactiveProxy.Matching`'s;
  `conditions_match?/2` and the `compiled_*` functions delegate to it. Host
  matching (`compile_pattern/1`, `host_matches?/2`,
  `host_pattern_matches?/2`) stays here until it moves to a shared host
  pattern module.
  """

  require Logger
  alias ReactiveProxy.Matching
  alias ReactiveProxy.Proxy.HttpUtils
  alias ReactiveProxy.RegexCache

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
      Matching.all?(conditions, request)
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

  # What a condition means (`negate` and the `:body_match` short-circuit
  # included) is `ReactiveProxy.Matching`'s.
  defp condition_holds?(condition, request), do: Matching.evaluate(condition, request)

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
