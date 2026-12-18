defmodule Alternera.Pipelines.Matcher do
  @moduledoc """
  Pipeline matching: the host pattern, the node conditions of `choice`
  branches and `try` catches (`var`, `response_status`, `response_header`,
  `error`), and the
  entry points compiled pipeline modules call by name.

  What a match condition means is `Alternera.Matching`'s;
  `conditions_match?/2` and the `compiled_*` functions delegate to it. Host
  matching (`compile_pattern/1`, `host_matches?/2`,
  `host_pattern_matches?/2`) stays here until it moves to a shared host
  pattern module.
  """

  require Logger
  alias Alternera.HostPattern
  alias Alternera.HttpUtils
  alias Alternera.Matching
  alias Alternera.Pipelines.CallInputs
  alias Alternera.Pipelines.Private
  alias Alternera.Pipelines.Runner.Error
  alias Alternera.Pipelines.TenantVars
  alias Alternera.Plugin.JsonPath
  alias Alternera.Plugin.Location
  alias Alternera.Plugin.StepOutputs
  alias Alternera.RegexCache

  @body_condition_types ~w(request_body request_body_json request_body_xml)

  @doc """
  Parses a pipeline's host pattern with `Alternera.HostPattern`,
  memoised per pattern text in `:pipelines_cache`. A pipeline's host is any
  host, an exact host or `*.suffix`, without a port
  (`HostPattern.validate_match_host/1`); a glob, a regular expression or a
  `:port` is `{:error, :unsupported}`, like a pattern that does not parse:
  logged once when it is first met, and it matches nothing. Stored rows
  were rewritten or disabled by `Repo.Migrations.RestrictHostPatterns`.
  """
  @spec parse_host_pattern(String.t() | nil) :: {:ok, HostPattern.parsed()} | {:error, atom()}
  def parse_host_pattern(pattern) when is_binary(pattern) do
    key = {:host_pattern, pattern}

    case :ets.lookup(:pipelines_cache, key) do
      [{^key, result}] ->
        result

      [] ->
        result = pattern |> HostPattern.parse() |> supported()

        with {:error, reason} <- result do
          Logger.warning(
            "Pipeline host pattern #{inspect(pattern)} is not usable (#{reason}); " <>
              "it matches no host"
          )
        end

        :ets.insert(:pipelines_cache, {key, result})
        result
    end
  end

  def parse_host_pattern(_pattern), do: {:error, :syntax}

  defp supported({:ok, {:pattern, _regex, _port}}), do: {:error, :unsupported}
  defp supported({:ok, {_tier, _host, port}}) when port != nil, do: {:error, :unsupported}
  defp supported(result), do: result

  @doc """
  The regex a host pattern's host part matches, ignoring any `:port`:
  anchored and case-insensitive, built from the `HostPattern` tier (an
  exact host, a `*.suffix` that never matches its apex, the pattern
  tier's own regex, `^.*$` for any host). `nil` for a pattern that does
  not parse.
  """
  @spec compile_pattern(String.t() | nil) :: Regex.t() | nil
  def compile_pattern(pattern) when is_binary(pattern) do
    case parse_host_pattern(pattern) do
      {:ok, parsed} -> parsed_regex(parsed)
      {:error, _reason} -> nil
    end
  end

  def compile_pattern(_), do: nil

  defp parsed_regex(:any), do: RegexCache.compile!("^.*$", "i")
  defp parsed_regex({:pattern, regex, _port}), do: regex

  defp parsed_regex({:exact, host, _port}),
    do: RegexCache.compile!("^" <> Regex.escape(host) <> "$", "i")

  defp parsed_regex({:suffix, suffix, _port}),
    do: RegexCache.compile!("^.+\\." <> Regex.escape(suffix) <> "$", "i")

  @doc """
  Checks if a pipeline matches the given request.
  Evaluates both host pattern and additional conditions. A private
  pipeline (`Pipelines.Private`) matches no request.
  """
  def matches?(pipeline, request) do
    # The host decides first: a pipeline whose host fails is not matched,
    # and its conditions, which may read the request's body, are not evaluated.
    not Private.private?(pipeline) and host_matches?(pipeline, request) and
      conditions_match?(pipeline, request)
  end

  @typedoc "A request's host and port as `request_target/1` reads them once."
  @type request_target :: {String.t() | nil, HostPattern.port_number()}

  @doc """
  The host and port `host_matches?/2` compares a request by, read once: the
  host normalised as `HostPattern.match?/3` does it (nil when the request
  names none usable) and the request's port (its `:port`, else the one its
  Host header, URL or scheme implies, else the one the host carries).

  The interpreted cascade (`Pipelines.Evaluator`) tests every pipeline of
  the tenant against one request, and reading these per pipeline, 27 times
  for a tenant of 27, was most of what a pipeline that did not match cost.
  It reads them once per request, and again after a matched pipeline's
  steps, which may have changed them, then tests with `matches?/3`.
  """
  @spec request_target(map()) :: request_target()
  def request_target(request) do
    port = request[:port] || HttpUtils.extract_port_from_request(request)

    case HostPattern.split_host(get_request_host(request)) do
      {nil, _host_port} -> {nil, port}
      {host, host_port} -> {host, port || host_port}
    end
  end

  @doc """
  `matches?/2` for a request whose `request_target/1` the caller holds.
  """
  @spec matches?(map(), map(), request_target()) :: boolean()
  def matches?(pipeline, request, target) do
    not Private.private?(pipeline) and target_matches?(pipeline, target) and
      conditions_match?(pipeline, request)
  end

  # `host_matches?/2` on a target read ahead. A pipeline the engine prepared
  # for its cache carries its pattern parsed (`:parsed_host`,
  # `Engine.compile_pipeline/4`); any other is parsed here, memoised.
  defp target_matches?(pipeline, {host, port}) do
    parsed =
      case pipeline do
        %{parsed_host: parsed} -> parsed
        %{host_pattern: pattern} -> parse_host_pattern(pattern)
      end

    case parsed do
      {:ok, :any} -> true
      {:ok, _parsed} when host == nil -> false
      {:ok, parsed} -> HostPattern.match_normalized?(parsed, host, port)
      {:error, _reason} -> false
    end
  end

  @doc """
  Matching entry point for compiled pipeline modules
  (`Alternera.Pipelines.Compiler`). Takes the pipeline's baked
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
  Checks if a host pattern matches a given host string, ignoring any port
  the pattern names. Used for determining if any pipeline could
  potentially match a host. Does NOT check other conditions (path,
  headers, etc.).
  """
  def host_pattern_matches?(pattern, host) when is_binary(pattern) and is_binary(host) do
    case parse_host_pattern(pattern) do
      {:ok, parsed} -> HostPattern.match?(without_port(parsed), host, nil)
      {:error, _reason} -> false
    end
  end

  def host_pattern_matches?(_, _), do: false

  defp without_port(:any), do: :any
  defp without_port({tier, value, _port}), do: {tier, value, nil}

  @doc """
  Checks if the host pattern matches the request host, through
  `Alternera.HostPattern.match?/3`: exact hosts and `*.suffix`
  patterns compare downcased labels (a suffix never matches its apex),
  globs and `^regex` patterns match case-insensitively, and a pattern with
  a `:port` (e.g. "example.com:443") matches only that request port (the
  request's `:port`, else the one its Host header, URL or scheme implies).
  """
  def host_matches?(pipeline, request) do
    case parse_host_pattern(pipeline.host_pattern) do
      {:ok, parsed} ->
        request_port = request[:port] || HttpUtils.extract_port_from_request(request)
        HostPattern.match?(parsed, get_request_host(request), request_port)

      {:error, _reason} ->
        false
    end
  end

  @doc """
  Evaluates all conditions in the pipeline against the request.
  """
  def conditions_match?(pipeline, request) do
    conditions = pipeline.conditions || []

    # Conditions are stored as an array of condition objects
    if is_list(conditions) do
      # A pipeline the engine prepared says whether any condition names a
      # `{{VARIABLE}}` (`:condition_variables?`, `Engine.compile_pipeline/4`),
      # so the common pipeline with none does not scan its conditions for
      # one on every request.
      variables =
        case pipeline do
          %{condition_variables?: false} -> %{}
          _ -> condition_variables(conditions, request)
        end

      Matching.all?(conditions, request, variables: variables)
    else
      # No conditions means it matches
      true
    end
  end

  @node_condition_types ~w(var step input context response_status response_header error)

  # What each head condition type reads and the operators its clause
  # below tells apart; any other operator is read as `equals`. Kept here,
  # beside `evaluate_condition_object/2`, so a change to a clause is a
  # change to this table (`Pipelines.Catalogue` reports it to the APIs).
  @match_vocabulary %{
    "path" => %{
      operators: ~w(equals equals_with_query starts_with contains regex matches template),
      keys: %{
        "pattern" =>
          "the request path; `equals` ignores a ?query on it, `equals_with_query` " <>
            "also compares it with the request's query string; " <>
            "`matches` takes a glob or a regex starting with ^; " <>
            "`template` takes literal segments and {name} parameters, /orders/{id}"
      }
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
    "client" => %{
      operators: ~w(equals),
      keys: %{"value" => "the id of the client the request authenticated as"}
    },
    "client_group" => %{
      operators: ~w(equals),
      keys: %{
        "value" => "a group the client the request authenticated as belongs to"
      }
    },
    "client_scope" => %{
      operators: ~w(equals),
      keys: %{
        "value" => "a scope the token the request signed in with at a reverse site carries"
      }
    },
    "url" => %{
      operators: ~w(equals equals_without_query starts_with contains regex wildcard),
      keys: %{"pattern" => "the full request URL"}
    },
    "key_exchange" => %{
      operators: ~w(equals),
      keys: %{
        "field" =>
          "client (the default): the client's connection to the proxy; or upstream: the " <>
            "proxy's connection to the upstream, known only on the response side",
        "value" =>
          "post_quantum, classical (TLS 1.3 with a classical group), tls12 or none (no TLS)"
      }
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
  `response_status`, `response_header` and `error` (the error a catch or
  On error handles).
  """
  @spec node_condition_types() :: [String.t()]
  def node_condition_types, do: @node_condition_types

  @doc """
  Whether every condition of a `choice` branch or a `try` catch holds
  (`Pipelines.Runner`). `subject` holds what they read: `:request`,
  `:response` (nil before the response), `:vars`, `:steps` (the current
  scope's step outputs, `Plugin.StepOutputs`), `:input` (the inputs of
  the call the pipeline runs in, `Pipelines.CallInputs`) and `:error` (nil
  outside a catch or On error). An empty list holds.

  The pipeline match's types read the request as `matches?/2` does; a body
  condition never holds here (they are refused at save: a branch reads
  heads and variables, never a body). The node types:

    * `var` — `name`, an optional `path` inside the variable
      (`JsonPath.dig/2`: text read as JSON first; a path that leads
      nowhere is absent), `operator` (`equals`, `not_equals`, `exists`,
      `not_empty`, `contains`, `regex`), `value`. A value that is not text
      is compared as its JSON; `not_empty` holds for a value that is
      there and is not `""`, `[]` or `{}`;
    * `step` — an earlier step's output (`Plugin.StepOutputs`): `id`,
      `output`, an optional `key` (a header, a named output) or `path`
      inside it, then `operator` and `value` as for `var`; a step that did
      not run is absent;
    * `input` — an input of the call the pipeline runs in
      (`Pipelines.CallInputs`), or a wrapper's inner parameter: `name`,
      an optional `path` inside it, then `operator` and `value` as for
      `var`; an input not passed, and every input outside a call, is
      absent;
    * `response_status` — `operator` (`equals`, `in_list`, `class` like
      `"5xx"`, `range` like `"500-599"`), `value`; never holds without a
      response;
    * `response_header` — `name` (any case), `operator` and `value` as
      for `var`; a header sent more than once is its values joined with
      `", "` (`Plugin.Location.headers/1`); never holds without a
      response;
    * `error` — `name` (`type`, `message`, `step_id`, `status`,
      `attempt`, or `outputs` with a `key`: a value the failed step's To
      rows selected, `Runner.Error`'s `outputs`; or `step`, `request` or
      `response`, the failed step and its call, with an optional `path`
      inside it, as for `var`; or `cause`, the error an On error was
      handling when it failed itself, as `${error.cause}` reads it, with
      an optional `path`), `operator` and `value` as for `var`; never
      holds outside a catch or On error, nor on a name no error has.

  `negate` inverts any of them.
  """
  @spec node_matches?([map()] | nil, map()) :: boolean()
  def node_matches?(nil, _subject), do: true

  def node_matches?(conditions, subject) when is_list(conditions) do
    request = Map.put(Map.get(subject, :request) || %{}, :body_match, :unavailable)
    Enum.all?(conditions, &node_condition_holds?(&1, request, subject))
  end

  defp node_condition_holds?(%{"type" => type} = condition, request, subject)
       when type in @node_condition_types do
    condition =
      Matching.substitute_variables(condition, condition_variables([condition], request))

    result = evaluate_node_condition(condition, subject)
    if Matching.negated?(condition), do: not result, else: result
  end

  defp node_condition_holds?(condition, request, _subject),
    do: condition_holds?(condition, request)

  defp evaluate_node_condition(%{"type" => "var"} = condition, subject) do
    vars = Map.get(subject, :vars) || %{}

    found =
      with {:ok, value} <- Map.fetch(vars, Map.get(condition, "name")) do
        JsonPath.dig(value, JsonPath.segments(Map.get(condition, "path")))
      end

    compare_value(condition, found)
  end

  defp evaluate_node_condition(%{"type" => "step"} = condition, subject) do
    segments =
      [Map.get(condition, "key") | JsonPath.segments(Map.get(condition, "path"))]
      |> Enum.reject(&(&1 in [nil, ""]))

    found =
      StepOutputs.fetch(
        Map.get(subject, :steps),
        {Map.get(condition, "id"), Map.get(condition, "output")},
        segments
      )

    compare_value(condition, found)
  end

  defp evaluate_node_condition(%{"type" => "input"} = condition, subject) do
    found =
      CallInputs.fetch(
        Map.get(subject, :input),
        Map.get(condition, "name"),
        JsonPath.segments(Map.get(condition, "path"))
      )

    compare_value(condition, found)
  end

  # A context value the pipeline sees (spec 063), read as an input is.
  defp evaluate_node_condition(%{"type" => "context"} = condition, subject) do
    found =
      CallInputs.fetch(
        Map.get(subject, :context),
        Map.get(condition, "name"),
        JsonPath.segments(Map.get(condition, "path"))
      )

    compare_value(condition, found)
  end

  @error_details ["step", "request", "response", "cause"]

  @error_fields %{
    "type" => :type,
    "message" => :message,
    "step_id" => :step_id,
    "status" => :status,
    "target" => :target,
    "attempt" => :attempt
  }

  defp evaluate_node_condition(%{"type" => "error"} = condition, subject) do
    # No name reads the type, as `FlowCheck` accepts it.
    case {Map.get(subject, :error), Map.get(condition, "name", "type")} do
      {nil, _name} ->
        false

      # A value the failed step's To rows selected, by its `key`.
      {error, "outputs"} ->
        error_holds?(condition, output_value(Map.get(error, :outputs), Map.get(condition, "key")))

      {error, name} when name in @error_details ->
        error_holds?(condition, error_detail(error, name, condition))

      {error, name} when is_map_key(@error_fields, name) ->
        error_holds?(condition, Map.get(error, Map.fetch!(@error_fields, name)))

      # A name no error has never holds, not even negated by its operator
      # (`not_equals`); `FlowCheck` refuses it at save.
      {_error, _unknown} ->
        false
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

  defp evaluate_node_condition(%{"type" => "response_header"} = condition, subject) do
    case Map.get(subject, :response) do
      nil ->
        false

      response ->
        name = condition |> Map.get("name") |> value_text() |> String.downcase()
        compare_value(condition, Map.fetch(Location.headers(response), name))
    end
  end

  defp error_holds?(condition, value),
    do: compare_value(condition, if(is_nil(value), do: :error, else: {:ok, value}))

  # The failed step and its call (`Runner.Error`), or the error an On error
  # was handling (`cause`, as `${error.cause}` reads it: string keys, its own
  # cause left out), read at the condition's `path` as a variable is.
  defp error_detail(error, name, condition) do
    case error_detail(error, name) do
      nil ->
        nil

      detail ->
        case JsonPath.dig(detail, JsonPath.segments(Map.get(condition, "path"))) do
          {:ok, found} -> found
          _ -> nil
        end
    end
  end

  defp error_detail(%Error{cause: %Error{}} = error, "cause"),
    do: error |> Error.to_map() |> Map.fetch!("cause")

  defp error_detail(_error, "cause"), do: nil
  defp error_detail(error, name), do: Map.get(error, String.to_existing_atom(name))

  defp output_value(%{} = outputs, key) when is_binary(key), do: Map.get(outputs, key)
  defp output_value(_outputs, _key), do: nil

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
      {"not_empty", {:ok, value}} -> not empty_value?(value)
      {"contains", {:ok, value}} -> String.contains?(value_text(value), value_text(expected))
      {"regex", {:ok, value}} -> regex_holds?(value_text(value), expected)
      {_other, _found} -> false
    end
  end

  # What `not_empty` calls empty: nothing, `""`, `[]` and `{}`.
  defp empty_value?(nil), do: true
  defp empty_value?(""), do: true
  defp empty_value?([]), do: true
  defp empty_value?(%Jason.OrderedObject{values: []}), do: true
  defp empty_value?(value) when is_map(value) and map_size(value) == 0, do: true
  defp empty_value?(_value), do: false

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
  Whether a condition reads the request body (`request_body`,
  `request_body_json`, `request_body_xml`, the types tests use).
  """
  @spec body_condition?(term()) :: boolean()
  def body_condition?(%{"type" => type}), do: type in @body_condition_types
  def body_condition?(_condition), do: false

  # Private Functions

  # What a condition means (`negate` and the `:body_match` short-circuit
  # included) is `Alternera.Matching`'s.
  defp condition_holds?(condition, request) do
    condition
    |> Matching.substitute_variables(condition_variables([condition], request))
    |> Matching.evaluate(request)
  end

  @doc """
  The tenant's plain variables a condition's `{{NAME}}` reads
  (`Pipelines.TenantVars`), or an empty map when the conditions reference
  none. A secret variable is left out: a condition compared with a secret
  would let a request test guesses at it. An unresolved reference is
  compared literally, as a mock's is.
  """
  @spec condition_variables(list(), map()) :: map()
  def condition_variables(conditions, request) do
    with true <- Matching.needs_variables?(conditions),
         tenant_id when is_binary(tenant_id) <- Map.get(request, :tenant_id),
         %{} = scope <- TenantVars.scope(tenant_id, TenantVars.environment(request)) do
      Map.drop(scope.values, MapSet.to_list(scope.secret_keys))
    else
      _ -> %{}
    end
  end

  defp get_request_host(request) do
    HttpUtils.get_host_from_request(request)
  end
end
