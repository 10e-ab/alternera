defmodule Alternera.Matching.Conditions do
  @moduledoc """
  What each condition type and operator means: one clause per type.

  This is the union of the two evaluators that existed before 044
  (`Pipelines.Matcher` for pipelines, `Testing.ConditionEvaluator` for
  mocks and spies). For every type, operator and key shape either side
  accepted, the answer here is the answer that side gave, except the rows
  `specs/044-unified-matching-master/contracts/matching.md` §2 decided.
  Where both sides accepted the same operator and answered differently, the
  clause gives the more tolerant answer (the OR of the two) and carries a
  `# DIVERGENCE:` comment saying what each side answered.

  Every evaluation returns `{:match, details}` or `:no_match`; the details
  are what the tests editor's match badges and `Testing.TestMatcher` show.

  ## Rules every type shares

    * A non-map condition, a condition without `"type"`, an unknown type,
      and a known type without the keys its clause needs (a `method`,
      `protocol` or `port` without `"value"`, a `boolean` without
      `"field"` and `"value"`) do not match. (Pipelines used to answer
      `true` for all of these through one catch-all clause; decided row
      "unknown type".)
    * `"negate"` (`true` or `"true"`, `negated?/1`)
      inverts the answer. A negated condition that holds has the details
      `%{}`.
    * A body type on a request carrying `body_match: :assumed` holds, and
      on `body_match: :unavailable` does not, before `negate` is applied.
    * An operator is read from `"operator"`, else from the legacy
      `"comparison"` (contract §1), else the default.
      `canonical_operator/2` resolves `"matches"`. Pipelines read
      `"comparison"` on header, query, method and protocol only and tests
      never, so a path, url, host or client_ip condition carrying only
      `"comparison"` used to compare with the default operator on both
      sides.

  ## Types and operators

  | type | keys | operators (absent ⇒ default first) | meaning |
  |---|---|---|---|
  | `method` | `value`: name or list | operator ignored | upcased request method is one of the upcased values |
  | `path` | `pattern` ‖ `value` | `equals` | raw equal, or equal with leading `/` trimmed (decided row); a `?query` on the pattern is ignored |
  | | | `equals_with_query` | the pattern's path as `equals`, and its query string (after `?`, none ⇒ `""`) equal to the request's `:query_string` as sent |
  | | | `starts_with` | raw prefix, or prefix with leading `/` trimmed (decided row) |
  | | | `contains` | substring |
  | | | `regex` | unanchored regex |
  | | | `matches` | glob (`*`, anchored, case-insensitive), or a `^` regex — DIVERGENCE |
  | | | `wildcard` | glob, or `equals` — DIVERGENCE |
  | | | `template` | `Matching.PathTemplate`: literal segments and `{name}` parameters, one non-empty segment each, case-sensitive, one trailing `/` ignored (spec 056) |
  | | | any other | as `equals` — DIVERGENCE |
  | `url` | `pattern` ‖ `value`, trimmed | `equals`, `equals_without_query` | normalised request URL equals the normalised pattern (query stripped from both for the second) |
  | | | `starts_with`, `contains`, `regex` | on the normalised URLs |
  | | | `wildcard`, `matches` | glob, or a `^` regex — DIVERGENCE; `matches` ⇒ `wildcard` (decided row) |
  | | | any other | equality |
  | `host` | `value` ‖ `pattern` (`host_pattern/1`) | `equals` | `HostPattern.normalize/1` of both sides equal (case-insensitive, trailing dot ignored); a value with a `:port` never — DIVERGENCE (trailing dot) |
  | | | `wildcard` (`matches`) | `HostPattern.match?/3` when the value parses to an exact, suffix or pattern tier (a `:port` never matches), else the glob — DIVERGENCE |
  | | | `starts_with`, `contains`, `regex` | as `Operators.compare/3` |
  | | | any other | as `equals` |
  | `header` / `headers` | name: first non-blank of `pattern`, `name`, `key`, `field`; `value` | `equals` | blank value ⇒ header present; else a header of that name (a `*` name: any header with that prefix) has exactly the value |
  | | | `exists` | header present (value ignored) — DIVERGENCE |
  | | | `contains_key` | a header named by `value` present, or the `equals` reading — DIVERGENCE |
  | | | `starts_with`, `contains`, `regex` (`matches`), `wildcard` | blank ⇒ present; else operator on the header's value, or the `equals` reading — DIVERGENCE |
  | | | any other | as `equals` |
  | `query` | name: first non-blank of `pattern`, `name`, `field`; `value` | `equals` | blank value ⇒ parameter present; else the parameter's value equals |
  | | | `exists` | parameter present (value ignored) — DIVERGENCE |
  | | | `starts_with`, `contains`, `regex` (`matches`), `wildcard` | blank ⇒ present; else operator, or equality — DIVERGENCE |
  | | | any other | as `equals` |
  | `protocol` | `value` | operator ignored | case-insensitive equal to `:scheme`, else the scheme of `:url`, else `"http"` — DIVERGENCE |
  | `port` | `value`: integer or digits | operator ignored | `HttpUtils.extract_port_from_request/1` equals it |
  | `client_ip` | `pattern` ‖ `value` | `equals` | equal |
  | | | `starts_with`, `contains`, `regex` | as `Operators.compare/3` |
  | | | `in_list` | one of the comma-separated entries (trimmed) |
  | | | `wildcard` | glob, or equal — DIVERGENCE |
  | | | any other (`matches` too) | equal |
  | `client` | `value` | operator ignored | `request_client_id/1` equals a non-empty value |
  | `client_group` | `value` | operator ignored | a non-empty value is one of `request_client_groups/1` |
  | `client_scope` | `value` | operator ignored | a non-empty value is one of `request_client_scopes/1` |
  | `key_exchange` | `field` (`client`, the default, or `upstream`), `value` | operator ignored | the connection's key exchange (`:key_exchange`, or `:upstream_key_exchange` for `upstream`) equals the value: `post_quantum`, `classical` (TLS 1.3, classical group), `tls12` or `none` (no TLS); a connection not known yet (the upstream before it is dialed) matches none of them |
  | `boolean` | `field`, `value` | operator ignored | `ssl`, `has_request_body`, `has_query_params` (unknown field ⇒ false) equals the parsed value |
  | `request_body` | `value` | `contains`, `equals`, `regex` | `Alternera.Matching.Body` |
  | `request_body_json` | `json_path`, `expected_value` | `json_path` | `Alternera.Matching.Body` |
  | `request_body_xml` | `xpath`, `expected_value` | `xpath` | `Alternera.Matching.Body` |

  `regex` is unanchored and runs through `RegexCache` under its match limit.
  The glob escapes every regex metacharacter and turns `*` into any run.
  """

  require Logger

  alias Alternera.HostPattern
  alias Alternera.HttpUtils
  alias Alternera.Matching.{Body, Operators, URL}

  @body_types ~w(request_body request_body_json request_body_xml)

  @types ~w(method path url host header query protocol port client_ip client client_group
             client_scope key_exchange boolean) ++ @body_types

  @key_exchange_fields ~w(client upstream)
  @key_exchange_values ~w(post_quantum classical tls12 none)

  @doc "The connections a `key_exchange` condition can name."
  @spec key_exchange_fields() :: [String.t()]
  def key_exchange_fields, do: @key_exchange_fields

  @doc """
  The connection a `key_exchange` condition names: its `"field"`, or
  `"client"` when it names none. `Pipelines.FlowCheck` asks it to refuse
  an upstream condition on the request side.
  """
  @spec key_exchange_field(map()) :: String.t()
  def key_exchange_field(condition) do
    case Map.get(condition, "field") do
      field when field in [nil, ""] -> "client"
      field -> field
    end
  end

  @doc "The values a `key_exchange` condition compares a connection with."
  @spec key_exchange_values() :: [String.t()]
  def key_exchange_values, do: @key_exchange_values

  @doc "The condition types (`headers` is also read, as `header`, and `scheme` as `protocol`)."
  @spec types() :: [String.t()]
  def types, do: @types

  # Per type, the operators a clause below tells apart (`matches` read
  # through `canonical_operator/2`). Any other operator falls through to
  # the type's default reading (equality), so a condition carrying one
  # never does what its author meant: `Pipelines.Condition` refuses it on
  # a write. `method`, `protocol`, `port`, `client`, `client_group`,
  # `client_scope`, `key_exchange` and `boolean` ignore
  # the operator; only `equals` says what they do. A type not listed here
  # (the JSON and XML body types, the legacy aliases) is not checked.
  @operators %{
    "path" => ~w(equals equals_with_query starts_with contains regex matches wildcard template),
    "url" => ~w(equals equals_without_query starts_with contains regex matches wildcard),
    "host" => ~w(equals wildcard matches starts_with contains regex),
    "header" => ~w(equals exists contains_key starts_with contains regex matches wildcard),
    "headers" => ~w(equals exists contains_key starts_with contains regex matches wildcard),
    "query" => ~w(equals exists starts_with contains regex matches wildcard),
    "client_ip" => ~w(equals starts_with contains regex in_list wildcard),
    "method" => ~w(equals),
    "protocol" => ~w(equals),
    "port" => ~w(equals),
    "client" => ~w(equals),
    "client_group" => ~w(equals),
    "client_scope" => ~w(equals),
    "key_exchange" => ~w(equals),
    "boolean" => ~w(equals),
    "request_body" => ~w(contains equals regex)
  }

  @doc """
  The operators a condition of `type` tells apart, or `:any` for a type
  whose operator is not checked. A condition without an operator takes the
  type's default.
  """
  @spec operators(term()) :: [String.t()] | :any
  def operators(type), do: Map.get(@operators, type, :any)

  @doc "The condition types that read the request body."
  @spec body_types() :: [String.t()]
  def body_types, do: @body_types

  @doc """
  The operator a condition's stored operator means.

  The test editor stores `"matches"` on every host and path condition it
  builds (its placeholders are `*.example.com` and `/api/v1/*`), so on
  `host`, `path` and `url` it is the glob, `"wildcard"`; on header and
  query conditions it is offered as "matches regex". Every other operator is
  returned unchanged.
  """
  @spec canonical_operator(String.t() | nil, term()) :: term()
  def canonical_operator(type, "matches") when type in ["host", "path", "url"], do: "wildcard"
  def canonical_operator(_type, "matches"), do: "regex"
  def canonical_operator(_type, operator), do: operator

  @doc """
  The host a host condition matches on, always as a string: `"value"`
  (the API), else `"pattern"` (the test editor); a number is its text, and
  anything else is `""`, which matches nothing.
  """
  @spec host_pattern(term()) :: String.t()
  def host_pattern(condition) when is_map(condition) do
    case Map.get(condition, "value") || Map.get(condition, "pattern") do
      value when is_binary(value) -> value
      value when is_number(value) -> to_string(value)
      _other -> ""
    end
  end

  def host_pattern(_condition), do: ""

  @doc """
  The header or query parameter a condition names: the first non-blank
  binary of `pattern`, `name`, `key`, `field` (header) or `pattern`,
  `name`, `field` (query), or nil.
  """
  @spec field_name(map(), :header | :query) :: String.t() | nil
  def field_name(condition, :header), do: first_present(condition, ~w(pattern name key field))
  def field_name(condition, :query), do: first_present(condition, ~w(pattern name field))

  defp first_present(condition, keys) do
    Enum.find_value(keys, fn key ->
      case Map.get(condition, key) do
        value when is_binary(value) and value != "" -> value
        _ -> nil
      end
    end)
  end

  @doc """
  An empty expected value is no value: a header or query condition with a
  name and `"value" => ""` asks whether the field is present. Exactly `""`,
  not whitespace.
  """
  @spec blank_to_nil(term()) :: term()
  def blank_to_nil(""), do: nil
  def blank_to_nil(value), do: value

  @doc """
  Whether a condition object carries `negate: true`.

  Conditions come out of JSONB with string keys and, through the API, the
  flag may arrive as the string `"true"`. The compiler asks the same
  question to keep a negated condition out of a clause head.
  """
  @spec negated?(term()) :: boolean()
  def negated?(condition) when is_map(condition) do
    Map.get(condition, "negate") in [true, "true"]
  end

  def negated?(_condition), do: false

  @doc """
  The id of the client a request authenticated as, or nil when it
  authenticated as none. Pipelines and tests both read it from `auth_info`.
  """
  @spec request_client_id(map()) :: String.t() | nil
  def request_client_id(request) do
    case request[:auth_info] do
      %{client_id: id} when is_binary(id) -> id
      _ -> nil
    end
  end

  @doc """
  The groups of the client a request authenticated as, `[]` when it
  authenticated as none. `Proxy.ClientGroups.stamp/1` puts them into
  `auth_info` before pipelines are matched; a request it did not stamp (a
  mock or spy match, a preview) has none.
  """
  @spec request_client_groups(map()) :: [String.t()]
  def request_client_groups(request) do
    case request[:auth_info] do
      %{groups: groups} when is_list(groups) -> groups
      _ -> []
    end
  end

  @doc """
  The scopes of the token a request signed in with at a reverse site, `[]`
  when it carries none. `Proxy.JwtSignIn` puts them into `auth_info` from
  the token's scope claim (`Proxy.ReverseSignIn` at both reverse codecs),
  so no stamping is needed where pipelines run; a request signed in any
  other way, an anonymous one and a preview have none.
  """
  @spec request_client_scopes(map()) :: [String.t()]
  def request_client_scopes(request) do
    case request[:auth_info] do
      %{scopes: scopes} when is_list(scopes) -> scopes
      _ -> []
    end
  end

  @doc """
  Evaluates one condition against a request: `{:match, details}` or
  `:no_match`, with `negate` applied.
  """
  @spec evaluate(term(), map()) :: {:match, map()} | :no_match
  def evaluate(%{"type" => type}, %{body_match: :unavailable}) when type in @body_types,
    do: :no_match

  def evaluate(%{"type" => type}, %{body_match: :assumed}) when type in @body_types,
    do: {:match, %{}}

  def evaluate(condition, request) when is_map(condition) do
    result = evaluate_type(condition, request)

    if negated?(condition) do
      case result do
        {:match, _details} -> :no_match
        :no_match -> {:match, %{}}
      end
    else
      result
    end
  end

  def evaluate(condition, _request) do
    Logger.debug("[Matching] Not a condition: #{inspect(condition)}")
    :no_match
  end

  # -- method -----------------------------------------------------------------

  defp evaluate_type(%{"type" => "method", "value" => allowed_methods}, request) do
    request_method = String.upcase(to_string(request[:method] || ""))
    methods = if is_list(allowed_methods), do: allowed_methods, else: [allowed_methods]
    # A value that is not text raises, as it did on both sides: the callers
    # report an unreadable condition and skip its test or pipeline.
    if request_method in Enum.map(methods, &String.upcase/1) do
      {:match, %{method: %{allowed: methods, actual: request_method}}}
    else
      :no_match
    end
  end

  # -- path -------------------------------------------------------------------

  defp evaluate_type(%{"type" => "path"} = condition, request) do
    pattern = Map.get(condition, "pattern") || Map.get(condition, "value") || ""
    raw_operator = operator(condition)
    # DIVERGENCE: the request path. Tests read `:path`, else a legacy `:uri`;
    # pipelines read `:path` only. %{uri: "/a"} with path equals "/a":
    # tests true, pipelines false (they compared "/"). Tests' reading kept.
    request_path = URL.extract_path_from_request(request)

    if path_matches?(raw_operator, request_path, pattern, request) do
      {:match,
       %{
         path: %{
           pattern: pattern,
           actual: path_actual(raw_operator, request_path, request),
           operator: canonical_operator("path", raw_operator)
         }
       }}
    else
      :no_match
    end
  end

  # -- url --------------------------------------------------------------------

  defp evaluate_type(%{"type" => "url"} = condition, request) do
    # DIVERGENCE: tests read "pattern" only (a nil pattern raised);
    # pipelines read "pattern", else "value". %{"value" => "http://a/"}:
    # tests false for every request, pipelines compared it. Pipelines kept.
    pattern =
      case Map.get(condition, "pattern") || Map.get(condition, "value") do
        value when is_binary(value) -> String.trim(value)
        _ -> ""
      end

    # Decided row: the url operator goes through `canonical_operator/2`, so
    # "matches" is the glob on both sides (it was equality on both).
    operator = canonical_operator("url", operator(condition))
    request_url = URL.build_request_url(request)

    normalized_request = URL.normalize_url(request_url)
    normalized_pattern = URL.normalize_url(pattern)

    {final_request, final_pattern} =
      if operator == "equals_without_query",
        do:
          {URL.strip_query_params(normalized_request), URL.strip_query_params(normalized_pattern)},
        else: {normalized_request, normalized_pattern}

    matched =
      case operator do
        # DIVERGENCE: tests read "wildcard" as the glob, which escapes `^`;
        # pipelines compiled a `^` pattern as a regex and anything else as the
        # same glob. Pattern "^https://a/.*$" against https://a/x: tests
        # false, pipelines true. The OR is kept.
        "wildcard" -> Operators.glob?(final_request, final_pattern)
        other -> Operators.compare(final_request, final_pattern, other)
      end

    if matched do
      {:match, %{url: %{pattern: pattern, actual: request_url, operator: operator}}}
    else
      :no_match
    end
  end

  # -- host -------------------------------------------------------------------

  # Pipelines had no host condition (it answered `true` through its unknown
  # clause); this is the tests' clause with the decided case-insensitive
  # equality.
  defp evaluate_type(%{"type" => "host"} = condition, request) do
    operator = canonical_operator("host", operator(condition))
    value = host_pattern(condition)
    request_host = HttpUtils.get_host_from_request(request)

    matched =
      cond do
        operator == "wildcard" ->
          host_wildcard?(request_host, value)

        operator in ["starts_with", "contains", "regex"] ->
          Operators.compare(request_host, value, operator)

        true ->
          host_equal?(request_host, value)
      end

    if matched do
      {:match, %{host: %{pattern: value, actual: request_host, operator: operator}}}
    else
      :no_match
    end
  end

  # -- header -----------------------------------------------------------------

  defp evaluate_type(%{"type" => type} = condition, request)
       when type in ["header", "headers"] do
    name = field_name(condition, :header)
    value = Map.get(condition, "value")
    expected = blank_to_nil(value)
    operator = canonical_operator("header", operator(condition))

    headers = HttpUtils.normalize_headers(request[:headers] || %{})
    actual = Map.get(headers, String.downcase(name || ""))

    matched = header_matches?(operator, headers, name, value, expected, actual)

    if matched do
      {:match, %{header: %{name: name || "", expected: value, actual: actual}}}
    else
      :no_match
    end
  end

  # -- query ------------------------------------------------------------------

  defp evaluate_type(%{"type" => "query"} = condition, request) do
    # DIVERGENCE: the name. Tests read "field", else "name"; pipelines
    # "pattern", else "name", and never "field". %{"field" => "a"} against
    # ?a=1: tests true, pipelines false. Both readings are taken, in the
    # contract's order (`field_name/2`).
    name = field_name(condition, :query)
    value = Map.get(condition, "value")
    expected = blank_to_nil(value)
    operator = canonical_operator("query", operator(condition))

    params = HttpUtils.parse_query_string(request[:query_string] || "")
    present? = name != nil and Map.has_key?(params, name)
    actual = if name, do: Map.get(params, name)

    matched = query_matches?(operator, present?, expected, actual)

    if matched do
      {:match, %{query: %{name: name || "", expected: value, actual: actual}}}
    else
      :no_match
    end
  end

  # -- protocol ---------------------------------------------------------------

  # A value that is not text raises, as it did on both sides (see method).
  # `scheme` is read as `protocol`. The pipelines list has always labelled a
  # `scheme` condition, and stored pipelines may carry one; neither old
  # evaluator had a clause for it, so pipelines answered it with their
  # unknown-type `true`. Under "an unknown type never matches" those
  # pipelines would silently stop matching anything, so the condition now
  # means what its name says: the scheme of the listener the request came in
  # on (`request[:scheme]`), as `protocol` does.
  defp evaluate_type(%{"type" => "scheme"} = condition, request),
    do: evaluate_type(Map.put(condition, "type", "protocol"), request)

  # Legacy pipeline condition types the pipelines list still labels
  # (`PipelinesLive.Index.format_condition/1`) and that stored pipelines or
  # API clients may carry. Pipelines answered all of them `true`; each maps
  # exactly onto a header or query condition, read as such. `negate` and
  # `enabled` carry over; the name and value keys are rewritten so
  # `field_name/2` reads the right one.
  defp evaluate_type(%{"type" => "header_exists"} = c, request),
    do: evaluate_type(legacy(c, "header", "exists", c["value"], nil), request)

  defp evaluate_type(%{"type" => "header_equals"} = c, request),
    do: evaluate_type(legacy(c, "header", "equals", c["name"], c["value"]), request)

  defp evaluate_type(%{"type" => "query_param_exists"} = c, request),
    do: evaluate_type(legacy(c, "query", "exists", c["value"], nil), request)

  defp evaluate_type(%{"type" => "user_agent"} = c, request),
    do:
      evaluate_type(
        legacy(c, "header", c["operator"] || "matches", "user-agent", c["pattern"] || c["value"]),
        request
      )

  defp evaluate_type(%{"type" => "content_type"} = c, request) do
    operator = if c["operator"] in [nil, "="], do: "equals", else: c["operator"]
    evaluate_type(legacy(c, "header", operator, "content-type", c["value"]), request)
  end

  defp evaluate_type(%{"type" => "protocol", "value" => expected}, request) do
    scheme = request_scheme(request)

    if String.downcase(expected) == scheme do
      {:match, %{protocol: %{expected: expected, actual: scheme}}}
    else
      :no_match
    end
  end

  # -- port -------------------------------------------------------------------

  defp evaluate_type(%{"type" => "port", "value" => expected_port}, request) do
    request_port = HttpUtils.extract_port_from_request(request)

    matched =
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

    if matched do
      {:match, %{port: %{expected: expected_port, actual: request_port}}}
    else
      :no_match
    end
  end

  # -- client_ip --------------------------------------------------------------

  defp evaluate_type(%{"type" => "client_ip"} = condition, request) do
    pattern = Map.get(condition, "pattern") || Map.get(condition, "value") || ""
    operator = operator(condition)
    request_ip = request[:client_ip] || ""

    if ip_matches?(operator, request_ip, pattern) do
      {:match, %{client_ip: %{pattern: pattern, actual: request_ip, operator: operator}}}
    else
      :no_match
    end
  end

  # -- client -------------------------------------------------------------

  # A request with no client (the reverse proxy, an internal replay, an
  # unauthenticated forward listener) matches no client condition, and a
  # negated one matches it.
  defp evaluate_type(%{"type" => "client"} = condition, request) do
    expected = Map.get(condition, "value")
    actual = request_client_id(request)

    if is_binary(expected) and expected != "" and actual == expected do
      {:match, %{client: %{expected: expected, actual: actual}}}
    else
      :no_match
    end
  end

  # -- client_group -----------------------------------------------------------

  # Group names are stored in one form (`Accounts.Client`), so they compare
  # exactly. A request with no client, or one without the licence, has no
  # groups and matches no client_group condition; a negated one matches it.
  defp evaluate_type(%{"type" => "client_group"} = condition, request) do
    expected = Map.get(condition, "value")
    groups = request_client_groups(request)

    if is_binary(expected) and expected != "" and expected in groups do
      {:match, %{client_group: %{expected: expected, actual: groups}}}
    else
      :no_match
    end
  end

  # -- client_scope -----------------------------------------------------------

  # Scopes compare exactly, case included, as `Pipelines.Access` compares
  # them. A request that signed in with no token carries none and matches no
  # client_scope condition; a negated one matches it.
  defp evaluate_type(%{"type" => "client_scope"} = condition, request) do
    expected = Map.get(condition, "value")
    scopes = request_client_scopes(request)

    if is_binary(expected) and expected != "" and expected in scopes do
      {:match, %{client_scope: %{expected: expected, actual: scopes}}}
    else
      :no_match
    end
  end

  # -- key_exchange -------------------------------------------------------------

  # The doors put the client connection's key exchange on the request
  # (`:key_exchange`), and the codecs the upstream connection's once it is
  # dialed (`:upstream_key_exchange`), as `SSL.KeyExchange.condition_value/1`
  # words it. A connection not known yet, or that could not be told, carries
  # nil and matches no value; a negated condition matches it.
  defp evaluate_type(%{"type" => "key_exchange"} = condition, request) do
    field = key_exchange_field(condition)
    expected = Map.get(condition, "value")
    actual = request[key_exchange_key(field)]

    if is_binary(actual) and actual == expected do
      {:match, %{key_exchange: %{field: field, expected: expected, actual: actual}}}
    else
      :no_match
    end
  end

  # -- boolean ----------------------------------------------------------------

  defp evaluate_type(%{"type" => "boolean", "field" => field, "value" => expected_value}, request) do
    actual_value = boolean_field(field, request)
    expected_bool = parse_boolean(expected_value)

    if actual_value == expected_bool do
      {:match, %{boolean: %{field: field, expected: expected_bool, actual: actual_value}}}
    else
      :no_match
    end
  end

  # -- body -------------------------------------------------------------------

  defp evaluate_type(%{"type" => type} = condition, request) when type in @body_types do
    Body.evaluate(condition, request)
  end

  # -- unknown ----------------------------------------------------------------

  # Decided row: an unknown type does not match (pipelines answered `true`).
  # The same clause catches a known type missing the keys its clause reads,
  # which pipelines also answered `true` here and tests `false`.
  defp evaluate_type(condition, _request) do
    report_unknown(condition)
    :no_match
  end

  # An unknown type now fails where pipelines used to ignore it, so a stored
  # condition of a type nobody reads turns its pipeline off. Say so, once per
  # type per node (types are few; a known type missing its keys is logged at
  # debug, as before, since its type says what it meant).
  defp report_unknown(%{"type" => type} = condition) when is_binary(type) do
    if type in @types or type in ~w(headers scheme) do
      Logger.debug("[Matching] Incomplete condition: #{inspect(condition)}")
    else
      key = {__MODULE__, :unknown_type_reported, type}

      unless :persistent_term.get(key, false) do
        :persistent_term.put(key, true)

        Logger.warning(
          "[Matching] Condition type #{inspect(type)} is not known; a condition of this type " <>
            "never matches, so its pipeline or test never applies (reported once per node)"
        )
      end
    end
  end

  defp report_unknown(condition),
    do: Logger.debug("[Matching] Condition without a type: #{inspect(condition)}")

  defp legacy(condition, type, operator, name, value) do
    condition
    |> Map.drop(~w(pattern name key field value operator comparison))
    |> Map.merge(%{"type" => type, "operator" => operator, "name" => name, "value" => value})
  end

  # -- helpers ----------------------------------------------------------------

  # The stored operator, else the legacy "comparison" (contract §1), else
  # "equals".
  defp operator(condition) do
    Map.get(condition, "operator") || Map.get(condition, "comparison") || "equals"
  end

  # `equals` and `equals_with_query` read a pattern spelled with its query,
  # as a test built from an exchange stores it: `equals` drops the query,
  # `equals_with_query` also compares it with the request's query string,
  # byte for byte (the order of its parameters counts, as for a url
  # `equals`).
  defp path_matches?("equals", path, pattern, _request),
    do: Operators.paths_equal?(path, URL.strip_query_params(pattern))

  defp path_matches?("equals_with_query", path, pattern, request) when is_binary(pattern) do
    {pattern_path, pattern_query} = split_query(pattern)

    Operators.paths_equal?(path, pattern_path) and
      pattern_query == query_string(request)
  end

  defp path_matches?(operator, path, pattern, _request),
    do: path_matches?(operator, path, pattern)

  defp path_matches?("starts_with", path, pattern), do: Operators.path_starts_with?(path, pattern)

  defp path_matches?("contains", path, pattern),
    do: Operators.compare(path, pattern, "contains")

  defp path_matches?("regex", path, pattern), do: Operators.compare(path, pattern, "regex")

  defp path_matches?("template", path, pattern),
    do: match?({:ok, _params}, Operators.template_match(path, pattern))

  # DIVERGENCE: "matches". Tests: the glob (which escapes `^`). Pipelines: a
  # `^` pattern compiled as a regex, anything else the same glob. Pattern
  # "^/api/v[0-9]+$" against /api/v2: tests false, pipelines true. The OR.
  defp path_matches?("matches", path, pattern), do: Operators.glob?(path, pattern)

  # DIVERGENCE: "wildcard". Tests: the glob. Pipelines: no such operator, so
  # slash-tolerant equality. Pattern "/api/*" against /api/x: tests true,
  # pipelines false; pattern "api/x" against /api/x: tests false, pipelines
  # true. The OR.
  defp path_matches?("wildcard", path, pattern),
    do: Operators.wildcard?(path, pattern) or Operators.paths_equal?(path, pattern)

  # DIVERGENCE: any other operator (equals_without_query, a typo). Tests:
  # exact equality; pipelines: slash-tolerant equality. Pattern "api/x"
  # against /api/x: tests false, pipelines true. The tolerant one.
  defp path_matches?(_other, path, pattern), do: Operators.paths_equal?(path, pattern)

  defp split_query(pattern) do
    case String.split(pattern, "?", parts: 2) do
      [path, query] -> {path, query}
      [path] -> {path, ""}
    end
  end

  defp query_string(request) do
    case request[:query_string] do
      query when is_binary(query) -> query
      _ -> ""
    end
  end

  # The request path a match reports; with its query for the operator that
  # compared it.
  defp path_actual("equals_with_query", path, request) do
    case query_string(request) do
      "" -> path
      query -> path <> "?" <> query
    end
  end

  defp path_actual(_operator, path, _request), do: path

  # DIVERGENCE: both sides are `HostPattern.normalize/1`d, so a trailing
  # dot on either side no longer stops a match (`api.example.com.` equals
  # `api.example.com`; it did not with a plain downcase) and IPv6 literals
  # compare in canonical form. A value carrying a `:port` never equals the
  # port-less request host, as before.
  defp host_equal?(host, value) when is_binary(host) and is_binary(value) do
    case HostPattern.split_host(value) do
      {expected, nil} when is_binary(expected) -> HostPattern.normalize(host) == expected
      {nil, nil} -> host == value
      {_expected, _port} -> false
    end
  end

  defp host_equal?(host, value), do: host == value

  # The glob reading goes through `HostPattern` when the value parses to an
  # exact, suffix or pattern tier; the any tier and an unparseable value keep
  # the plain glob. The request host carries no port, so a port-qualified
  # value never matches (as with the glob). `*.example.com` does not match
  # `example.com` either way.
  #
  # DIVERGENCE: the request host is normalised (`API.EXAMPLE.COM.` matches
  # `*.example.com`; the glob refused the trailing dot), and a value
  # starting with `^` is a regex (the glob read `^` literally and matched
  # nothing).
  defp host_wildcard?(host, value) when is_binary(host) and is_binary(value) do
    case HostPattern.parse(value) do
      {:ok, {tier, _host, _port} = parsed} when tier in [:exact, :suffix, :pattern] ->
        HostPattern.match?(parsed, host, nil)

      _any_or_error ->
        Operators.compare(host, value, "wildcard")
    end
  end

  defp host_wildcard?(host, value), do: Operators.compare(host, value, "wildcard")

  # Equality reading of a header condition: a blank value asks whether the
  # header is present; otherwise a header of that name has exactly that
  # value. A `*` in the name makes it a prefix over header names (pipelines);
  # the literal name is one of the headers the prefix covers (tests).
  defp header_equals_reading?(headers, name, nil, _actual), do: header_present?(headers, name)

  defp header_equals_reading?(headers, name, expected, actual) do
    actual == expected or
      Enum.any?(headers_named(headers, name), fn {_key, value} -> value == expected end)
  end

  defp header_present?(headers, name), do: headers_named(headers, name) != []

  defp headers_named(headers, name) when is_binary(name) and name != "" do
    if String.contains?(name, "*") do
      prefix = name |> String.replace("*", "") |> String.downcase()
      Enum.filter(headers, fn {key, _value} -> String.starts_with?(key, prefix) end)
    else
      key = String.downcase(name)

      case Map.fetch(headers, key) do
        {:ok, value} -> [{key, value}]
        :error -> []
      end
    end
  end

  defp headers_named(_headers, _name), do: []

  defp ip_matches?("in_list", ip, pattern) when is_binary(pattern) do
    pattern
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.member?(ip)
  end

  # DIVERGENCE: "wildcard". Tests: the glob. Pipelines: no such operator, so
  # equality. Pattern "10.0.*" against 10.0.0.1: tests true, pipelines
  # false. The OR (the glob covers equality but for case, which an address
  # does not have).
  defp ip_matches?("wildcard", ip, pattern),
    do: ip == pattern or Operators.wildcard?(ip, pattern)

  defp ip_matches?(operator, ip, pattern) when operator in ["starts_with", "contains", "regex"],
    do: Operators.compare(ip, pattern, operator)

  # "equals" and anything else, "matches" included, on both sides.
  defp ip_matches?(_operator, ip, pattern), do: ip == pattern

  # DIVERGENCE: a request without `:scheme`. Tests answered "http";
  # pipelines read the scheme off `:url`. %{url: "https://a/"} with
  # protocol "https": tests false, pipelines true. Pipelines kept.
  defp request_scheme(request) do
    cond do
      scheme = request[:scheme] ->
        String.downcase(to_string(scheme))

      is_binary(request[:url]) and String.starts_with?(request[:url], "https://") ->
        "https"

      true ->
        "http"
    end
  end

  defp boolean_field("ssl", request) do
    scheme = request[:scheme] || "http"
    String.downcase(to_string(scheme)) == "https"
  end

  # A codec matches a request before its body has arrived, with an empty
  # placeholder under `:body`, so it states what the request head declares
  # under `:has_body`. A request built from something that holds the body
  # itself (a recorded exchange) carries no `:has_body` and is answered from
  # the bytes.
  defp boolean_field("has_request_body", %{has_body: has_body}) when is_boolean(has_body),
    do: has_body

  defp boolean_field("has_request_body", request) do
    body = request[:body] || request[:request_body]
    body != nil and body != ""
  end

  defp boolean_field("has_query_params", request) do
    query_string = request[:query_string]
    query_string != nil and query_string != ""
  end

  defp boolean_field(_field, _request), do: false

  defp parse_boolean(true), do: true
  defp parse_boolean(false), do: false
  defp parse_boolean("true"), do: true
  defp parse_boolean("false"), do: false
  defp parse_boolean(1), do: true
  defp parse_boolean(0), do: false
  defp parse_boolean("1"), do: true
  defp parse_boolean("0"), do: false
  defp parse_boolean(_), do: false

  # -- header and query operator dispatch --------------------------------------

  # DIVERGENCE: "contains_key". Pipelines read the header NAME from "value"
  # and checked it is present; tests had no such operator and compared the
  # named header's value for equality (or presence for a blank value).
  # %{"name" => "x-a", "value" => "x-b"} with only x-b sent: pipelines true,
  # tests false; with x-a: "x-b" sent: pipelines false, tests true. The OR is
  # kept.
  defp header_matches?("contains_key", headers, name, value, expected, actual) do
    header_present?(headers, value) or
      header_equals_reading?(headers, name, expected, actual)
  end

  # DIVERGENCE: "exists" with a value. Pipelines ignored the value; tests
  # compared it for equality. %{"name" => "x-a", "value" => "1"} with x-a: 2:
  # pipelines true, tests false. Presence (the OR) kept.
  defp header_matches?("exists", headers, name, _value, _expected, _actual),
    do: header_present?(headers, name)

  defp header_matches?("equals", headers, name, _value, expected, actual),
    do: header_equals_reading?(headers, name, expected, actual)

  # DIVERGENCE: starts_with / contains / regex ("matches") / wildcard with a
  # value. Tests applied the operator to the header's value; pipelines
  # compared the value for equality whatever the operator. A `*` name was a
  # prefix for pipelines and a literal name for tests. %{"name" => "x-a",
  # "operator" => "contains", "value" => "b"} with x-a: abc: tests true,
  # pipelines false. The OR is kept.
  defp header_matches?(operator, headers, name, _value, expected, actual) do
    header_equals_reading?(headers, name, expected, actual) or
      (expected != nil and Operators.compare(actual || "", expected, operator))
  end

  # DIVERGENCE: "exists" with a value. Pipelines ignored the value; tests
  # compared it. %{"name" => "a", "operator" => "exists", "value" => "1"}
  # against ?a=2: pipelines true, tests false. Presence (the OR) kept.
  defp query_matches?("exists", present?, _expected, _actual), do: present?
  defp query_matches?(_operator, present?, nil, _actual), do: present?

  # DIVERGENCE: starts_with / contains / regex ("matches") / wildcard. Tests
  # applied the operator; pipelines compared for equality. %{"name" => "a",
  # "operator" => "contains", "value" => "b"} against ?a=abc: tests true,
  # pipelines false. The OR is kept.
  defp query_matches?(operator, _present?, expected, actual),
    do: actual == expected or Operators.compare(actual || "", expected, operator)

  defp key_exchange_key("upstream"), do: :upstream_key_exchange
  defp key_exchange_key(_client), do: :key_exchange
end
