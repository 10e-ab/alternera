defmodule ReactiveProxy.Testing.RequestIdentity do
  @moduledoc """
  The staleness relevance gate (feature 032, contract §3).

  Decides whether a recorded exchange is the *same request* a mock answers —
  and may therefore source an adoptable update candidate — or merely related
  traffic that only counts as drift evidence. Three checks run cheap-first:

    1. **Conditions gate** — every enabled condition of the mock must match
       the exchange's reconstructed request, evaluated by the same
       `ConditionEvaluator` used at serving time (including the 031 request
       body assertions). One exception, for the test-id header: a mock whose
       id was *generated* at creation carries a `REACTIVE-PROXY-TEST-ID
       equals <uuid>` condition that the traffic it was built from never sent,
       so that condition is satisfied by a request carrying no test id at all
       (a request addressed to a *different* test id still fails). Generated
       versus adopted is read off `source_exchange_snapshot`: the recorded
       request headers there are verbatim, so the header is absent exactly
       when the id was minted. Without a snapshot the condition is enforced
       as written.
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

  alias ReactiveProxy.Testing.{BodyPaths, ConditionEvaluator, TestIdHeader}

  @body_methods ~w(POST PUT PATCH)
  @body_condition_types ~w(request_body request_body_json request_body_xml)

  @doc """
  Whether a method carries a request body for identity purposes — the same set
  `body_identity/3` gates on. Public so callers can decide up front whether a
  body loader will be asked for at all.
  """
  @spec body_method?(term()) :: boolean()
  def body_method?(method), do: String.upcase(to_string(method || "")) in @body_methods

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
      reference variables.
  """
  @spec evaluate(map(), map(), keyword()) ::
          {:adoptable, map()} | {:drift, :conditions | :query_values | :body | :unknown_body}
  def evaluate(test, request, opts \\ []) do
    conditions = ConditionEvaluator.enabled_conditions(test.conditions)
    var_scope = Keyword.get(opts, :var_scope, default_var_scope(test, conditions))
    request = if needs_body_for_conditions?(conditions), do: ensure_body(request), else: request
    {conditions, test_id_conditions} = split_generated_test_id_conditions(test, conditions)

    if ConditionEvaluator.conditions_match?(conditions, request, var_scope) and
         generated_test_id_matches?(test_id_conditions, request, var_scope) do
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

  # A mock or spy created from an exchange is addressed by a `REACTIVE-PROXY-
  # TEST-ID equals <id>` header condition. When the recorded request already
  # carried the header the id was adopted and the client keeps sending it, so
  # the condition is real identity. When the request carried none the id was
  # generated as a suggestion nobody sends yet — enforcing it as written made
  # such tests permanently unadoptable, since the live traffic they were built
  # from fails the gate on that one condition before query or body identity
  # is ever considered.
  #
  # Which case applies is stamped on the condition itself at creation
  # (`TestIdHeader.condition/2`, `"generated" => true`), so it survives
  # export/import, where neither the source exchange nor its snapshot travel.
  # Tests created before the stamp existed fall back to the source snapshot,
  # whose request headers are the exchange's own, verbatim (the test's
  # `request_headers` are not evidence: creation writes the minted id into
  # them). Neither stamp nor snapshot means no evidence, and the condition
  # stays.
  defp split_generated_test_id_conditions(test, conditions) do
    snapshot_generated? = snapshot_says_generated?(test)

    Enum.split_with(conditions, fn condition ->
      not (test_id_equality_condition?(condition) and
             (TestIdHeader.generated_condition?(condition) or snapshot_generated?))
    end)
  end

  defp snapshot_says_generated?(test) do
    case Map.get(test, :source_exchange_snapshot) do
      %{"request_headers" => headers} when is_map(headers) -> not TestIdHeader.adopted?(headers)
      _ -> false
    end
  end

  defp test_id_equality_condition?(%{"type" => "header"} = condition) do
    name = Map.get(condition, "field") || Map.get(condition, "name") || ""

    TestIdHeader.test_id_header?(name) and Map.get(condition, "operator", "equals") == "equals" and
      is_binary(Map.get(condition, "value"))
  end

  defp test_id_equality_condition?(_condition), do: false

  # A request that sends no test id is the traffic the test was built from; a
  # request that does send one is addressed to some test and must still be
  # addressed to THIS one — evaluated by the serving-time rules, unchanged.
  defp generated_test_id_matches?([], _request, _var_scope), do: true

  defp generated_test_id_matches?(test_id_conditions, request, var_scope) do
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
        true -> json_body_identity(test_body, exchange_body)
      end
    else
      {:ok, "no_body"}
    end
  end

  defp json_body_identity(test_body, exchange_body) do
    with {:ok, test_json} <- Jason.decode(test_body),
         {:ok, exchange_json} <- Jason.decode(exchange_body) do
      cond do
        test_json == exchange_json ->
          {:ok, "json_equal"}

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
