defmodule AlterneraProxy.Testing.RequestIdentity do
  @moduledoc """
  The staleness relevance gate (feature 032, contract §3).

  Decides whether a recorded exchange is the *same request* a mock answers —
  and may therefore source an adoptable update candidate — or merely related
  traffic that only counts as drift evidence. Three checks run cheap-first:

    1. **Conditions gate** — every enabled condition of the mock must match
       the exchange's reconstructed request, evaluated by the same
       `ConditionEvaluator` used at serving time (including the 031 request
       body assertions). One exception, for the test-id header: a
       `ALTERNERA-PROXY-TEST-ID equals <id>` condition says which mock answers
       a request, not what the request is, and live traffic that reached the
       upstream rarely carries one. That condition is satisfied by a request
       carrying no test id at all; a request addressed to a *different* test
       id still fails.
    2. **Query identity** — the stored `query_params` maps must be equal by
       key AND value (both empty passes).
    3. **Body identity** (body-carrying methods only) — exact bytes, else
       JSON-decoded equality, else equal JSON key-path sets. Non-JSON unequal
       bodies fail. A missing body on either side is *unknown*, never
       evidence.

  Request bodies are lazy: `build_request/2` takes a zero-arity loader fun
  that is only invoked when the mock has body conditions or the method
  carries a body. The loader owns its error handling and returns a binary or
  `nil` — this module never swallows loader crashes.
  """

  alias AlterneraProxy.Testing.{BodyPaths, ConditionEvaluator, TestIdHeader}

  @body_methods ~w(POST PUT PATCH)
  # A plugin host call's route (`PluginHosts.HttpCall`): every route of a
  # host is POSTed to the same `/ops/<op>`, so the route is part of which
  # endpoint a call is, not only of which request.
  @endpoint_headers ~w(alternera-definition)
  @body_condition_types ~w(request_body request_body_json request_body_xml)

  @doc """
  Whether a method carries a request body for identity purposes — the same set
  `body_identity/3` gates on. Public so callers can decide up front whether a
  body loader will be asked for at all.
  """
  @spec body_method?(term()) :: boolean()
  def body_method?(method), do: String.upcase(to_string(method || "")) in @body_methods

  @doc """
  Whether a header condition on `name` says which endpoint a request is
  for, as a host and path do: `Alternera-Definition`, the route of a
  plugin host call. `SimilarityMatcher` takes such a condition into the
  endpoint, so a call to another route on the same host and path is not
  drift evidence either.
  """
  @spec endpoint_header?(term()) :: boolean()
  def endpoint_header?(name) when is_binary(name) or is_atom(name),
    do: String.downcase(to_string(name)) in @endpoint_headers

  def endpoint_header?(_name), do: false

  @doc """
  Reconstructs the `ConditionEvaluator`-shaped request map from an exchange.

  `body_loader` is a zero-arity fun returning the exchange's request body
  (binary or `nil`); it is stored, not invoked — see the module doc.
  """
  @spec build_request(map(), (-> binary() | nil)) :: map()
  def build_request(exchange, body_loader) when is_function(body_loader, 0) do
    uri = URI.parse(exchange.url || "")

    %{
      method: exchange.method,
      uri: exchange.url,
      headers: exchange.request_headers || %{},
      query_string: uri.query || encode_query(exchange.query_params),
      query_params: exchange.query_params || %{},
      scheme: uri.scheme,
      host: uri.host,
      port: uri.port,
      client_ip: Map.get(exchange, :client_ip),
      body_loader: body_loader
    }
  end

  @doc """
  Evaluates the relevance gate for one mock against one reconstructed request.

  Returns `{:adoptable, explanation}` — the explanation being the
  `diff_summary["match"]` payload (without the score dimensions, which the
  caller adds) — or `{:drift, reason}` with reason one of `:conditions`,
  `:query_values`, `:body`, `:unknown_body`.

  Options:

    * `:test_body_loader` — zero-arity fun returning the mock's recorded
      request body (binary or `nil`), invoked only when body identity applies;
    * `:var_scope` — `{tenant_id, environment_id}` for `{{VARIABLE}}`
      substitution; defaults to the test's own scope when its conditions
      reference variables;
    * `:body` — `:structural` (default, a mock's rule): a JSON body with the
      same key paths is the same request; `:equal`: only an equal body is
      (a pipeline test's stub, FR-042 — an upsert of other values is
      another request, whose answer says nothing about the recorded one).
  """
  @spec evaluate(map(), map(), keyword()) ::
          {:adoptable, map()} | {:drift, :conditions | :query_values | :body | :unknown_body}
  def evaluate(test, request, opts \\ []) do
    conditions = ConditionEvaluator.enabled_conditions(test.conditions)
    var_scope = Keyword.get(opts, :var_scope, default_var_scope(test, conditions))
    request = if needs_body_for_conditions?(conditions), do: ensure_body(request), else: request
    {conditions, test_id_conditions} = split_test_id_conditions(conditions)

    if ConditionEvaluator.conditions_match?(conditions, request, var_scope) and
         test_id_matches?(test_id_conditions, request, var_scope) do
      with {:ok, query_identity} <- query_identity(test, request),
           {:ok, body_identity} <- body_identity(test, request, opts) do
        {:adoptable,
         %{
           "conditions" => condition_types(conditions),
           "query_identity" => query_identity,
           "body_identity" => body_identity
         }}
      end
    else
      {:drift, :conditions}
    end
  end

  # -- Conditions --------------------------------------------------------------

  # A mock or spy is addressed by a `ALTERNERA-PROXY-TEST-ID equals <id>`
  # header condition. For staleness that condition is not identity: the id
  # picks the mock that answers, and a request carrying it is normally
  # answered by the mock and so never reaches the upstream — the only traffic
  # that can show what the upstream returns today is the traffic that sends
  # no id. Enforcing the condition as written left mocks with an adopted id
  # without any live sample, and mocks with a minted id (the request they
  # were built from sent none) permanently unadoptable; both failed the gate
  # on that one condition before query or body identity was ever considered.
  #
  # So an equality condition on the header is split out and satisfied by a
  # request that sends no test id. Earlier versions stamped a minted id's
  # condition `"generated" => true` and read a snapshot to tell minted from
  # adopted; stored conditions and exported files may still carry that key,
  # and it is ignored here as everywhere else.
  defp split_test_id_conditions(conditions) do
    Enum.split_with(conditions, &(not test_id_equality_condition?(&1)))
  end

  defp test_id_equality_condition?(%{"type" => "header"} = condition) do
    name = Map.get(condition, "field") || Map.get(condition, "name") || ""

    TestIdHeader.test_id_header?(name) and Map.get(condition, "operator", "equals") == "equals" and
      is_binary(Map.get(condition, "value"))
  end

  defp test_id_equality_condition?(_condition), do: false

  # A request that sends no test id is upstream traffic for this request; a
  # request that does send one is addressed to some test and must still be
  # addressed to THIS one — evaluated by the serving-time rules, unchanged.
  defp test_id_matches?([], _request, _var_scope), do: true

  defp test_id_matches?(test_id_conditions, request, var_scope) do
    not TestIdHeader.adopted?(request[:headers] || %{}) or
      ConditionEvaluator.conditions_match?(test_id_conditions, request, var_scope)
  end

  defp condition_types(conditions) do
    conditions
    |> Enum.map(& &1["type"])
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp needs_body_for_conditions?(conditions) do
    Enum.any?(conditions, &(&1["type"] in @body_condition_types))
  end

  defp default_var_scope(test, conditions) do
    tenant_id = Map.get(test, :tenant_id)

    if ConditionEvaluator.needs_variables?(conditions) and is_binary(tenant_id) do
      {tenant_id, Map.get(test, :environment_id)}
    end
  end

  # -- Query identity ------------------------------------------------------------

  defp query_identity(test, request) do
    test_params = Map.get(test, :query_params) || %{}
    exchange_params = request[:query_params] || %{}

    cond do
      test_params == %{} and exchange_params == %{} -> {:ok, "no_params"}
      test_params == exchange_params -> {:ok, "equal"}
      true -> {:drift, :query_values}
    end
  end

  # -- Body identity ---------------------------------------------------------------

  defp body_identity(test, request, opts) do
    if body_method?(request[:method] || Map.get(test, :method)) do
      request = ensure_body(request)
      exchange_body = request[:body]
      test_body = load_test_body(opts)

      cond do
        is_nil(exchange_body) or is_nil(test_body) -> {:drift, :unknown_body}
        exchange_body == test_body -> {:ok, "exact"}
        true -> json_body_identity(test_body, exchange_body, Keyword.get(opts, :body))
      end
    else
      {:ok, "no_body"}
    end
  end

  defp json_body_identity(test_body, exchange_body, rule) do
    with {:ok, test_json} <- Jason.decode(test_body),
         {:ok, exchange_json} <- Jason.decode(exchange_body) do
      cond do
        test_json == exchange_json ->
          {:ok, "json_equal"}

        rule != :equal and
            BodyPaths.extract_paths(test_json) == BodyPaths.extract_paths(exchange_json) ->
          {:ok, "structural"}

        true ->
          {:drift, :body}
      end
    else
      # Non-JSON bodies that differ byte-wise (the exact check already ran)
      # cannot be proven the same request.
      {:error, _} -> {:drift, :body}
    end
  end

  defp load_test_body(opts) do
    case Keyword.get(opts, :test_body_loader) do
      loader when is_function(loader, 0) -> loader.()
      nil -> nil
    end
  end

  defp ensure_body(%{body: _} = request), do: request

  defp ensure_body(%{body_loader: loader} = request) when is_function(loader, 0) do
    Map.put(request, :body, loader.())
  end

  defp ensure_body(request), do: request

  defp encode_query(params) when is_map(params) and map_size(params) > 0 do
    Enum.map_join(params, "&", fn {key, value} ->
      "#{URI.encode_www_form(to_string(key))}=#{URI.encode_www_form(to_string(value))}"
    end)
  end

  defp encode_query(_), do: ""
end
