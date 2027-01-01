defmodule Alternera.Matching do
  @moduledoc """
  The one condition matcher: what a pipeline's match conditions and a
  mock's or spy's conditions mean, for the interpreted engines and for the
  compiled modules that delegate back to them.

  Pure functions, no process state. The contract is
  `specs/044-unified-matching-master/contracts/matching.md`; what each type
  and operator means, and where today's answer came from, is the table in
  `Alternera.Matching.Conditions`.

    * `Alternera.Matching.Conditions` — one clause per condition type.
    * `Alternera.Matching.Operators` — the string comparisons they share.
    * `Alternera.Matching.URL` — the request URL a url condition reads.
    * `Alternera.Matching.Body` — the three body types.
    * `Alternera.Matching.Heads` — what a compiled clause head proves.

  `Testing.ConditionEvaluator` and the condition half of
  `Pipelines.Matcher` are shims over this module. Stored compiled modules
  call those shims by name, so their names and arities stay; their meaning
  is this module's, versioned by `semantics_version/0`.

  A condition is a map with string keys (`"type"`, `"operator"`,
  `"pattern"`, `"value"`, …). A request is the map both codecs build
  (`:method`, `:path`, `:host`, `:port`, `:scheme`, `:query_string`,
  `:headers`, `:body`, `:body_match`, `:auth_info`, `:client_ip`, …).
  """

  alias Alternera.Matching.{Conditions, Heads}
  alias Alternera.VariablePlaceholders

  @variable_fields ["value", "pattern", "expected_value"]

  # Keys of a matched condition's details that repeat what the condition
  # names and resolve no variable.
  @named_detail_keys [:name, :field, :operator, :json_path, :xpath, :type, :matched]
  @secret_marker "[a secret variable's value]"

  @doc """
  The version of the matching rules. A compiled module records the version
  it was built under; one built under another version is not used. Bump it
  on any change to what a condition means, or to the shape of the prepared
  pipelines a module embeds.

  Versions: 1, the first; 2, the sections (spec 056): a module embeds
  Before, the Implementation's pivot or own steps and After instead of On
  receive and On send, and decides whether the cascade goes on from the
  pivot instead of the `continue` flag; 3, `match_definitions/0`: a module
  names its pipelines' host patterns and conditions, which
  `Pipelines.AllowedMethods` reads; 4, the path condition's `template`
  operator (`Matching.PathTemplate`), which a module built under 3 reads
  as `equals`; 5, the restricted Host field: a pipeline's glob, regex or
  `:port` host matches nothing, the host slot is the reversed host with
  `*.suffix` hosts and Port conditions proven in the head; 6, step outputs
  between phases: a Script or a Request that reads a body step's output
  and writes the response of an Implementation of own steps is prepared
  for the body phase, after that step, and a Script's empty To list keeps
  its result instead of writing its body; 7, a module embeds each
  pipeline's `expects` and `provides` (spec 059), without which a
  wrapper's expected values go unchecked; 8, a module embeds each
  pipeline's `wrapper_parameters` and `fills` instead (spec 059 Q10:
  expected values became wrapper parameters, read as `input`, and the
  `provided` location became `wrapper`); 9, the same as
  `inner_parameters` and `outer_fills` (spec 063: kind `wrapper` became
  `inner`, the location `wrapper` became `outer`); 10, a module embeds each
  pipeline's `context` declarations (spec 063 FR-020), without which a
  context write is refused as undeclared; 11, `match_definitions/0`
  marks each pipeline's `continue?`, without which
  `Pipelines.AllowedMethods` counts a Continue pipeline's methods; 12, the
  path condition's `equals_with_query` operator, which a module built
  under 11 reads as `equals`, and `equals` ignoring a `?query` on its
  pattern, which a module built under 11 bakes into the path; 13, the
  product rename (`docs/RENAME_TO_ALTERNERA.md`): a module built under 12
  carries the old module prefix in its own name and in every call it
  makes, so it does not even load, and the bump makes the compilation
  status rows report that every tenant needs a recompile; 14,
  `match_definitions/0` marks each pipeline's `private`, without which
  `Pipelines.AllowedMethods` counts a private pipeline's methods; 15, the
  rename from "Alternera Proxy" to "Alternera", for the same reason as 13:
  a module built under 14 calls the `AlterneraProxy.*` modules, which are
  `Alternera.*` now; 16, the rename of proxy users and callers to clients:
  a module built under 15 embeds each pipeline
  with its access list under `access_proxy_users`, which the access check
  reads as `access_clients` now, and its conditions and steps under the
  old type and plugin names; 17, `match_definitions/0` carries each
  pipeline's access block, without which a call with a draft token passes one
  that the module still enforces (`Pipelines.Access.live_refusal/2`); 18,
  the Validate API step's prepared operations hold each path's `segments`
  and `names` instead of its `tokens`, without which the step fails on
  every message it looks an operation up for; 19,
  a prepared step carries `inline?`, without which a phase
  `Pipelines.PhasePlace` lets run in the connection's process runs each of
  its steps in a task of its own.
  """
  @spec semantics_version() :: pos_integer()
  def semantics_version, do: 19

  @doc """
  The facts a compiled clause head may prove for `conditions` and a
  pipeline's `host_pattern` (`nil` for mocks and spies). See
  `Alternera.Matching.Heads`.
  """
  @spec heads(term(), String.t() | nil, keyword()) :: Heads.head()
  defdelegate heads(conditions, host_pattern, opts \\ []), to: Heads

  @doc "The condition types."
  @spec types() :: [String.t()]
  defdelegate types, to: Conditions

  @doc "The condition types that read the request body."
  @spec body_types() :: [String.t()]
  defdelegate body_types, to: Conditions

  @doc "Whether a condition carries `negate: true`."
  @spec negated?(term()) :: boolean()
  defdelegate negated?(condition), to: Conditions

  @doc "The id of the client a request authenticated as, or nil."
  @spec request_client_id(map()) :: String.t() | nil
  defdelegate request_client_id(request), to: Conditions

  @doc "See `Alternera.Matching.Conditions.request_client_groups/1`."
  @spec request_client_groups(map()) :: [String.t()]
  defdelegate request_client_groups(request), to: Conditions

  @doc "See `Alternera.Matching.Conditions.request_client_scopes/1`."
  @spec request_client_scopes(map()) :: [String.t()]
  defdelegate request_client_scopes(request), to: Conditions

  @doc "The operator a stored operator means (`\"matches\"` resolved)."
  @spec canonical_operator(String.t() | nil, term()) :: term()
  defdelegate canonical_operator(type, operator), to: Conditions

  @doc """
  A test's or pipeline's stored conditions — a list, or the tests' index-keyed
  map (`%{"0" => c, …}`) — as the list of enabled condition maps. A
  condition is dropped when it is not a map or its `"enabled"` is falsy
  (`false` or `nil`); a condition without the key is enabled.
  """
  @spec conditions(term()) :: [map()]
  def conditions(conditions) when is_map(conditions) do
    conditions |> Map.values() |> conditions()
  end

  def conditions(conditions) when is_list(conditions) do
    Enum.filter(conditions, fn condition ->
      is_map(condition) and Map.get(condition, "enabled", true)
    end)
  end

  def conditions(_), do: []

  @doc """
  Whether one condition holds for the request. `negate` is applied.
  """
  @spec evaluate(term(), map()) :: boolean()
  def evaluate(condition, request) do
    match?({:match, _details}, Conditions.evaluate(condition, request))
  end

  @doc """
  Evaluates one condition: `{:match, details}` or `:no_match`.
  """
  @spec evaluate_condition(term(), map()) :: {:match, map()} | :no_match
  defdelegate evaluate_condition(condition, request), to: Conditions, as: :evaluate

  @doc """
  Whether every condition holds. The conditions go through `conditions/1`
  first: a disabled condition, or an entry that is not a map, is dropped
  (pipelines never write `"enabled"`; tests' callers filtered already).
  nil holds.

  Options:

    * `:variables` — a map of variable values; `{{NAME}}` in a condition's
      `value`, `pattern` and `expected_value` is substituted before it is
      compared. Without it the text is compared literally.
  """
  @spec all?(list() | map() | nil, map(), keyword()) :: boolean()
  def all?(conditions, request, opts \\ [])

  def all?(nil, _request, _opts), do: true

  def all?(conditions, request, opts) when is_map(conditions) or is_list(conditions) do
    variables = Keyword.get(opts, :variables) || %{}

    Enum.all?(conditions(conditions), fn condition ->
      condition |> substitute_variables(variables) |> evaluate(request)
    end)
  end

  @doc """
  Evaluates (already enabled-filtered) conditions in order and accumulates
  the details of each match: `{:match, details}`, or `{:no_match, details}`
  at the first condition that does not hold, with the details of the
  conditions before it. `variables` is substituted as in `all?/3`.

  The details are kept with a test's execution and shown, so a condition
  that takes the value of a variable named in `secret_keys` matches on the
  value and records none of it: what it expected is the condition's own
  text with the secret left as its reference (`Bearer {{TOKEN}}`), and
  what the request held is `secret_marker/0`, because where the two are
  equal it is the secret. The names a condition gives (`name`, `operator`,
  `json_path`, `xpath`) are kept; they resolve no variable.
  """
  @spec evaluate_with_details([map()], map(), map(), [String.t()]) ::
          {:match, map()} | {:no_match, map()}
  def evaluate_with_details(conditions, request, variables, secret_keys \\ [])
      when is_list(conditions) and is_map(variables) and is_list(secret_keys) do
    plain = if secret_keys == [], do: variables, else: Map.drop(variables, secret_keys)

    result =
      Enum.reduce_while(conditions, %{}, fn condition, acc ->
        substituted = substitute_variables(condition, variables)

        case Conditions.evaluate(substituted, request) do
          {:match, details} ->
            {:cont, Map.merge(acc, shown_details(details, condition, substituted, plain))}

          :no_match ->
            {:halt, {:no_match, acc}}
        end
      end)

    case result do
      {:no_match, details} -> {:no_match, details}
      details -> {:match, details}
    end
  end

  @doc "What stands for the request's value in a secret condition's details."
  @spec secret_marker() :: String.t()
  def secret_marker, do: @secret_marker

  # The details of a matched condition as they may be kept: its own, or,
  # when a secret variable went into it, without anything compared.
  defp shown_details(details, condition, substituted, plain) do
    shown = substitute_variables(condition, plain)

    if shown == substituted do
      details
    else
      Map.new(details, fn
        {kind, %{} = detail} -> {kind, withhold_compared(detail, shown)}
        pair -> pair
      end)
    end
  end

  defp withhold_compared(detail, shown) do
    expected = Enum.find_value(@variable_fields, &text(shown, &1))

    Map.new(detail, fn
      {key, value} when key in @named_detail_keys -> {key, value}
      {:actual, _value} -> {:actual, @secret_marker}
      {:pattern, _value} -> {:pattern, text(shown, "pattern") || expected}
      {key, _value} -> {key, expected}
    end)
  end

  defp text(condition, field) do
    case Map.get(condition, field) do
      value when is_binary(value) -> value
      _other -> nil
    end
  end

  @doc """
  Substitutes `{{VARIABLE}}` references in a condition's `value`, `pattern`
  and `expected_value`. An empty variable map leaves the condition as is.
  """
  @spec substitute_variables(term(), map()) :: term()
  def substitute_variables(condition, variables)
      when map_size(variables) == 0 or not is_map(condition),
      do: condition

  def substitute_variables(condition, variables) do
    Enum.reduce(@variable_fields, condition, fn field, acc ->
      case Map.get(acc, field) do
        value when is_binary(value) ->
          Map.put(acc, field, VariablePlaceholders.substitute(value, variables))

        _ ->
          acc
      end
    end)
  end

  @doc """
  Whether any condition references a `{{VARIABLE}}` in `value`, `pattern`
  or `expected_value`.
  """
  @spec needs_variables?(term()) :: boolean()
  def needs_variables?(conditions) when is_list(conditions) do
    Enum.any?(conditions, fn condition ->
      is_map(condition) and
        Enum.any?(@variable_fields, fn field ->
          case Map.get(condition, field) do
            value when is_binary(value) -> String.contains?(value, "{{")
            _ -> false
          end
        end)
    end)
  end

  def needs_variables?(_), do: false
end
