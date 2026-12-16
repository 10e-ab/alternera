defmodule Alternera.Testing.ExecutionRedaction do
  @moduledoc """
  Keeps the credentials of an auth-profile token fetch out of
  `test_executions`.

  The fetch goes through the proxy like any other request and marks itself
  (`auth_info.redact_credentials`, the same mark `Proxy.CredentialRedaction`
  acts on for the exchange row). No test matches a marked request
  (`TestMatcher`'s "A request that carries credentials"): a mock's script
  would get the client secret, and the verdicts of conditions and
  assertions would confirm it guess by guess. This module is the layer
  behind that: should an execution still be evaluated for a marked request
  (a test handed one directly), it records what it saw, the request body in
  its snapshot, the values each assertion compared, the values each
  condition matched; for a marked request it keeps verdicts and drops
  values. It only decides what is stored and logged.

    * `TestExecutor` asks `carries_credentials?/1` where it has the request:
      the snapshot it builds has no body and says so (`body_redacted`), and
      assertion results pass through `assertion_results/1` before they are
      logged or handed to a codec.
    * `TestExecutionRecorder` applies `execution/1` to every row it builds and
      every map it hands the live view. It reads the mark off the snapshot, so
      it holds for a path that brings its own results too.

  Redaction is by allow-list: a key that is not known to come from the test's
  own definition is replaced, so a field a future assertion adds is withheld
  until it is listed here.
  """

  @marker "[redacted: the request carries credentials]"

  # A failure reason is written by the assertion module and quotes what it
  # compared ("... got \"<value>\""), so it cannot be kept in part.
  @withheld_reason "Assertion failed; values withheld, the request carries credentials"

  # What an assertion or group result says about itself and its verdict.
  # `expected` and `config` come from the test's definition.
  @result_keys ~w(type assertion_type assertion_id description enabled skipped operator
                  expected config combinator not passed failed total passed_count
                  failed_count evaluation_duration_us)

  @result_children ~w(assertions groups)

  # What a matched condition says about the test's definition; the request's
  # side of the comparison is `actual`.
  @condition_keys ~w(pattern operator allowed name expected field json_path xpath matched)

  # The engine context `TestExecutor.match_context_map/1` adds beside the
  # condition details.
  @match_context_keys ~w(evaluation_mode compiled_tests_version response_delay_ms
                         response_delay_us queue_wait_us over_limit test_name)

  @doc "The string that stands in for a withheld value."
  @spec marker() :: String.t()
  def marker, do: @marker

  @doc """
  True for a request the proxy marked as carrying credentials — the request
  map a codec builds, with the connection's `auth_info` on it.
  """
  @spec carries_credentials?(term()) :: boolean()
  def carries_credentials?(%{auth_info: %{redact_credentials: true}}), do: true
  def carries_credentials?(_request), do: false

  @doc """
  A request snapshot without its body. `body_redacted` says why it is missing
  and is what `execution/1` later recognises the execution by.
  """
  @spec request_snapshot(map()) :: map()
  def request_snapshot(snapshot) when is_map(snapshot), do: without_body(snapshot)

  @doc """
  Assertion results with every value taken from the request or the response
  replaced by `marker/0`.

  Each assertion keeps its identity, its operator, its expected value and its
  verdict; a failure's reason becomes a fixed text. Accepts the three shapes
  results travel in: the tree `Assertions.Evaluator` returns (atom keys), the
  tree `TestExecutor` formats for a mock (string keys), and the mock
  evaluator's `[{:passed | :failed, details}]` list. Applying it twice gives
  the same result.
  """
  @spec assertion_results(term()) :: term()
  def assertion_results(results) when is_list(results), do: Enum.map(results, &result_entry/1)
  def assertion_results(%{} = results), do: result_node(results)
  def assertion_results(other), do: withheld(other)

  @doc """
  An execution's attributes, as `TestExecutionRecorder` is about to store or
  broadcast them. Unchanged unless the request snapshot is marked
  `body_redacted`; then the assertion results, the matched conditions and a
  response snapshot taken off the wire lose their values too.

  A mock's response snapshot is the response stored on the test, not
  something the upstream sent, and stays.
  """
  @spec execution(map()) :: map()
  def execution(%{request_snapshot: %{} = snapshot} = attrs) do
    if marked?(snapshot) do
      attrs
      |> Map.put(:request_snapshot, without_body(snapshot))
      |> update_present(:assertion_results, &assertion_results/1)
      |> update_present(:matched_conditions, &matched_conditions/1)
      |> update_present(:response_snapshot, &response_snapshot(&1, attrs))
    else
      attrs
    end
  end

  def execution(attrs) when is_map(attrs), do: attrs

  @doc """
  The text of a crash log line for an evaluation that raised.

  An exception raised while judging a request can quote the value it choked
  on, and its stacktrace the arguments of the failing call. With
  `credentials?` set the line names the exception and where it was raised,
  nothing else.
  """
  @spec format_crash(Exception.t(), Exception.stacktrace(), boolean()) :: String.t()
  def format_crash(exception, stacktrace, false),
    do: Exception.format(:error, exception, stacktrace)

  def format_crash(exception, stacktrace, true) do
    frames =
      Enum.map(stacktrace, fn
        {module, function, args, location} when is_list(args) ->
          {module, function, length(args), location}

        frame ->
          frame
      end)

    "** (#{inspect(exception.__struct__)}) #{@marker}\n" <> Exception.format_stacktrace(frames)
  end

  defp marked?(snapshot),
    do: Map.get(snapshot, :body_redacted) == true or Map.get(snapshot, "body_redacted") == true

  defp update_present(attrs, key, fun) do
    case attrs do
      %{^key => value} -> Map.put(attrs, key, fun.(value))
      _ -> attrs
    end
  end

  # String-keyed when the snapshot was read back from the table, atom-keyed
  # everywhere before that.
  defp without_body(snapshot) do
    if Map.has_key?(snapshot, "body") or Map.has_key?(snapshot, "body_redacted") do
      Map.merge(snapshot, %{"body" => nil, "body_truncated" => false, "body_redacted" => true})
    else
      Map.merge(snapshot, %{body: nil, body_truncated: false, body_redacted: true})
    end
  end

  # The spy paths store an empty map: there is nothing to mark.
  defp response_snapshot(%{} = snapshot, _attrs) when map_size(snapshot) == 0, do: snapshot

  defp response_snapshot(%{} = snapshot, attrs) do
    if Map.get(attrs, :execution_type) in [:mock, "mock"],
      do: snapshot,
      else: without_body(snapshot)
  end

  defp response_snapshot(other, _attrs), do: withheld(other)

  defp result_entry({verdict, %{} = details}), do: {verdict, result_node(details)}
  defp result_entry(%{} = node), do: result_node(node)
  defp result_entry(_other), do: @marker

  defp result_node(node) do
    node
    |> lift_expected()
    |> Map.new(fn {key, value} ->
      name = to_string(key)

      cond do
        name in @result_children -> {key, result_children(value)}
        name in @result_keys -> {key, value}
        name == "reason" -> {key, withheld_reason(value)}
        true -> {key, withheld(value)}
      end
    end)
  end

  defp withheld_reason(nil), do: nil
  defp withheld_reason(_reason), do: @withheld_reason

  defp result_children(children) when is_list(children), do: Enum.map(children, &result_entry/1)
  defp result_children(other), do: withheld(other)

  # The mock evaluator leaves a body assertion's failure as a map under
  # `reason` (`%{reason:, expected:, actual:}`). The reason is replaced whole,
  # so the definition's `expected` moves up beside it first, and `actual` with
  # it so the result still shows that a value was compared.
  defp lift_expected(%{reason: %{} = nested} = node) do
    node
    |> put_new_from(nested, :expected)
    |> put_new_from(nested, :actual)
  end

  defp lift_expected(node), do: node

  defp put_new_from(node, nested, key) do
    case Map.fetch(nested, key) do
      {:ok, value} -> Map.put_new(node, key, value)
      :error -> node
    end
  end

  defp matched_conditions(%{} = conditions) do
    Map.new(conditions, fn
      {key, %{} = detail} -> {key, keep_only(detail, @condition_keys)}
      {key, value} -> {key, context_value(key, value)}
    end)
  end

  defp matched_conditions(other), do: withheld(other)

  defp context_value(key, value) do
    if to_string(key) in @match_context_keys, do: value, else: withheld(value)
  end

  defp keep_only(map, kept) do
    Map.new(map, fn {key, value} ->
      if to_string(key) in kept, do: {key, value}, else: {key, withheld(value)}
    end)
  end

  # nil says a value was absent, which is not a value.
  defp withheld(nil), do: nil
  defp withheld(_value), do: @marker
end
