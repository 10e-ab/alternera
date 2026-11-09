defmodule AlterneraProxy.Search.Fields.HttpExchange do
  @moduledoc """
  The `AlterneraProxy.Search.FieldCatalogue` for HTTP exchanges.

  Every field the advanced search offers on `/search` and the monitor's
  HTTP tab is declared here: the picker entries (`supported_fields/0`), the
  names a saved query may still carry (`valid_field?/1`) and how each one
  is applied to an `Ash.Query` over `AlterneraProxy.Proxy.HttpExchange`
  (`apply_condition/5`).

  Plain attributes go through the primitives in
  `AlterneraProxy.Search.FieldOps`. The handlers that live here are the
  ones only an exchange has: the connection id that spans two attributes,
  the proxy-user relationship, the test result through `test_executions`,
  the jsonb headers and query params, and the load-test correlation tags
  read out of the request headers.
  """

  @behaviour AlterneraProxy.Search.FieldCatalogue

  import Ash.Query
  import Ash.Expr
  require Logger

  alias AlterneraProxy.MaskedSearch
  alias AlterneraProxy.Proxy.ExchangeMetadata
  alias AlterneraProxy.Proxy.Streaming.Termination
  alias AlterneraProxy.Proxy.TraceContext
  alias AlterneraProxy.Search.FieldOps
  alias AlterneraProxy.Search.QueryBuilder
  alias Ash.Resource.Info

  # Durations stored in microseconds and labelled in milliseconds, like the
  # response time. The pipelines' time, whole and in parts, is a set of
  # calculations over `metadata` on `Proxy.HttpExchange`.
  @millisecond_fields ~w(pipeline_time_us pipeline_match_us pipeline_execution_us
                         pipeline_request_us pipeline_response_us pipeline_outbound_us
                         pipeline_evaluation_time_us test_matching_time_us)

  # Uuid columns that name another record.
  @uuid_fields %{
    "proxy_user_id" => :proxy_user_id,
    "reverse_site_id" => :reverse_site_id,
    "usage_plan_id" => :usage_plan_id,
    "executed_test_id" => :executed_test_id,
    "test_execution_id" => :test_execution_id,
    "inbound_connection_id" => :inbound_connection_id,
    "outbound_connection_id" => :outbound_connection_id
  }

  # String columns with a fixed vocabulary, offered as a dropdown. A NULL
  # (nothing answered, no On error ran, no test) has no word of its own: a
  # negated match keeps it (`FieldOps.apply_string_field/5`).
  @word_fields %{
    "answered_by" => ~w(pipeline cache),
    "upstream" => ~w(called not_called failed replaced),
    "on_error" => ~w(answered ran),
    "test_kind" => ~w(mock spy)
  }

  # The values the resource accepts for `pipeline_evaluation_mode` and
  # `test_matching_mode`, read when asked rather than at compile time so
  # this module does not recompile with `HttpExchange`.
  defp pipeline_evaluation_modes, do: one_of(:pipeline_evaluation_mode)
  defp test_matching_modes, do: one_of(:test_matching_mode)

  defp one_of(attribute) do
    AlterneraProxy.Proxy.HttpExchange
    |> Info.attribute(attribute)
    |> Map.fetch!(:constraints)
    |> Keyword.fetch!(:one_of)
  end

  # The two jsonb columns a header-shaped field scans: the main header maps
  # for `headers`, the trailer maps for `trailers`. Trailers are stored apart
  # from the headers they follow (RFC 9110 §6.5), so a `headers` condition
  # never sees them and they need a field of their own.
  @header_columns {Ash.Expr.ref(:request_headers), Ash.Expr.ref(:response_headers)}
  @trailer_columns {Ash.Expr.ref(:request_trailing_headers),
                    Ash.Expr.ref(:response_trailing_headers)}

  # Load-test correlation tags, as search field -> the request-header keys
  # that carry them.
  #
  # The load-test runner stamps every request it makes with the Observatory
  # run it belongs to and the shape of the scenario that made it
  # (`load_test/support/common.exs`). Those are ordinary request headers, so
  # they were always reachable through the generic `headers` field — but only
  # by typing the key by hand. Giving them their own fields puts "Load Test
  # Run ID" in the field picker (paste a run uuid, done) and gives protocol
  # and size a value dropdown instead of a free-text box.
  #
  # `x-load-test-payload` is the historical spelling of what the Observatory
  # has always called "Size". The runner now sends `x-load-test-size`;
  # exchanges recorded before that still carry the old key, so both are
  # matched and old runs stay findable.
  #
  # A pipeline run (spec 047) also stamps its door, pipeline profile and
  # evaluation mode; a run without pipelines sends none of the three.
  @load_test_tag_headers %{
    "load_test_run_id" => ["x-load-test-run-id"],
    "load_test_protocol" => ["x-load-test-protocol"],
    "load_test_size" => ["x-load-test-size", "x-load-test-payload"],
    "load_test_scenario" => ["x-load-test-scenario"],
    "load_test_door" => ["x-load-test-door"],
    "load_test_pipeline_profile" => ["x-load-test-pipeline-profile"],
    "load_test_pipeline_mode" => ["x-load-test-pipeline-mode"]
  }

  @doc """
  The load-test correlation tag fields, as field name -> request-header keys.

  Exposed so the runner-side header names and the search-side field names
  have one place to disagree loudly (see `load_test/support/common.exs`).
  """
  @spec load_test_tag_headers() :: %{String.t() => [String.t()]}
  def load_test_tag_headers, do: @load_test_tag_headers

  # ============================================================================
  # Condition dispatch
  # ============================================================================

  @impl true
  def apply_condition(query, "id", operator, value, negate),
    do: FieldOps.apply_uuid_field(query, :id, operator, value, negate)

  # "exchange_id" was a second name for "id" and the builder offered both, so
  # it is in saved searches and bookmarked queries out there. It is gone from
  # `supported_fields/0` — the picker offers "id" alone — but a stored
  # structure that names it must still run rather than fail validation.
  def apply_condition(query, "exchange_id", operator, value, negate),
    do: FieldOps.apply_uuid_field(query, :id, operator, value, negate)

  def apply_condition(query, field, operator, value, negate)
      when is_map_key(@uuid_fields, field),
      do:
        FieldOps.apply_uuid_field(query, Map.fetch!(@uuid_fields, field), operator, value, negate)

  def apply_condition(query, field, operator, value, negate)
      when is_map_key(@word_fields, field),
      do:
        FieldOps.apply_string_field(
          query,
          String.to_existing_atom(field),
          operator,
          value,
          negate
        )

  def apply_condition(query, "connection_id", operator, value, negate),
    do: apply_connection_id_field(query, operator, value, negate)

  # The trace (`Proxy.TraceContext`): the rows that store it, and the one
  # whose own id it is. Equality only, on 32 hex, a dashed UUID or a whole
  # `traceparent`; anything else matches no row (and every row negated).
  def apply_condition(query, "trace_id", operator, value, negate)
      when operator in ["eq", "not_eq"] do
    case TraceContext.from_input(value) do
      {:ok, trace_id} ->
        if FieldOps.negated?(operator, negate) do
          filter(query, (is_nil(trace_id) or trace_id != ^trace_id) and id != ^trace_id)
        else
          filter(query, trace_id == ^trace_id or id == ^trace_id)
        end

      :error ->
        Logger.warning("Search: trace_id is not a trace id: #{inspect(value)}")

        if FieldOps.negated?(operator, negate), do: query, else: filter(query, false)
    end
  end

  # The exchange whose pipeline's Request step made this call. Equality on
  # one full UUID only: a fragment of an id names no particular parent. A
  # value that is not a UUID matches no row (and every row negated), like a
  # parent no exchange has.
  def apply_condition(query, "parent_exchange_id", operator, value, negate)
      when operator in ["eq", "not_eq"] do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} ->
        FieldOps.apply_uuid_field(query, :parent_exchange_id, operator, uuid, negate)

      :error ->
        Logger.warning("Search: parent_exchange_id is not a UUID: #{inspect(value)}")

        if FieldOps.negated?(operator, negate), do: query, else: filter(query, false)
    end
  end

  # `contains` is the advanced builder's fuzzy operator, so on a URL it obeys
  # the same path-only rule as the filter box — see
  # `QueryBuilder.apply_url_path_filter/3`. `eq`/`not_eq` still address the
  # whole stored value, query string included.
  def apply_condition(query, "url", operator, value, negate)
      when operator in ["contains", "not_contains"] do
    matches = FieldOps.url_path_condition(ref(:url), value)

    if FieldOps.negated?(operator, negate) do
      filter(query, not (^matches))
    else
      filter(query, ^matches)
    end
  end

  # `eq`/`not_eq` compare the whole URL; the values of masked query params
  # are blanked in it first, so a guessed value never equals the stored one.
  def apply_condition(query, "url", operator, value, negate)
      when operator in ["eq", "not_eq"] do
    url = MaskedSearch.ash_url(QueryBuilder.masked_config(query), Ash.Expr.ref(:url))

    if FieldOps.negated?(operator, negate) do
      filter(query, is_nil(^url) or ^url != ^value)
    else
      filter(query, ^url == ^value)
    end
  end

  def apply_condition(query, "url", operator, value, negate),
    do: FieldOps.apply_string_field(query, :url, operator, value, negate)

  # Where a pipeline sent the request (`Proxy.ForwardedTarget`), nil on an
  # exchange no pipeline moved: matched like "url", and a negated match keeps
  # the exchanges that record none.
  def apply_condition(query, "forwarded_url", operator, value, negate)
      when operator in ["contains", "not_contains"] do
    matches = FieldOps.url_path_condition(ref(:forwarded_url), value)

    if FieldOps.negated?(operator, negate) do
      filter(query, is_nil(forwarded_url) or not (^matches))
    else
      filter(query, ^matches)
    end
  end

  def apply_condition(query, "forwarded_url", operator, value, negate)
      when operator in ["eq", "not_eq"] do
    url =
      MaskedSearch.ash_url(QueryBuilder.masked_config(query), Ash.Expr.ref(:forwarded_url))

    if FieldOps.negated?(operator, negate) do
      filter(query, is_nil(^url) or ^url != ^value)
    else
      filter(query, ^url == ^value)
    end
  end

  def apply_condition(query, "forwarded_url", operator, value, negate),
    do: FieldOps.apply_string_field(query, :forwarded_url, operator, value, negate)

  def apply_condition(query, "forwarded_host", operator, value, negate),
    do: FieldOps.apply_string_field(query, :forwarded_host, operator, value, negate)

  def apply_condition(query, "client_ip", operator, value, negate),
    do: FieldOps.apply_string_field(query, :client_ip, operator, value, negate)

  def apply_condition(query, "method", operator, value, negate),
    do: FieldOps.apply_enum_field(query, :method, operator, value, negate)

  def apply_condition(query, "client_protocol", operator, value, negate),
    do: FieldOps.apply_enum_field(query, :client_protocol, operator, value, negate)

  def apply_condition(query, "upstream_protocol", operator, value, negate),
    do: FieldOps.apply_enum_field(query, :upstream_protocol, operator, value, negate)

  def apply_condition(query, "status_code", operator, value, negate),
    do: FieldOps.apply_numeric_field(query, :status_code, operator, value, negate)

  # The field is labelled "Response Time (ms)" and the column is in
  # microseconds; convert the same way apply_response_time_filter/3 does for
  # the simple filter, so 500 means 500 ms on both paths.
  def apply_condition(query, "response_time_us", operator, value, _negate),
    do:
      FieldOps.apply_numeric_comparison(
        query,
        :response_time_us,
        operator,
        milliseconds_to_us(value)
      )

  # Most of a pipeline's time is under a millisecond, so a fraction (0.5)
  # is the usual value. A row whose part is unknown (nil, recorded before
  # it existed) matches no comparison.
  def apply_condition(query, field, operator, value, _negate)
      when field in @millisecond_fields,
      do:
        FieldOps.apply_numeric_comparison(
          query,
          String.to_existing_atom(field),
          operator,
          milliseconds_to_us(value)
        )

  def apply_condition(query, "request_body_size", operator, value, _negate),
    do: FieldOps.apply_numeric_comparison(query, :request_body_size, operator, value)

  def apply_condition(query, "response_body_size", operator, value, _negate),
    do: FieldOps.apply_numeric_comparison(query, :response_body_size, operator, value)

  def apply_condition(query, "request_body", operator, value, negate),
    do: apply_body_field(query, :request_text_body, operator, value, negate)

  def apply_condition(query, "response_body", operator, value, negate),
    do: apply_body_field(query, :response_text_body, operator, value, negate)

  def apply_condition(query, "headers", operator, value, negate),
    do: apply_headers_field(query, operator, value, negate)

  def apply_condition(query, "trailers", operator, value, negate),
    do: apply_headers_field(query, operator, value, negate, @trailer_columns)

  # Time to first byte is labelled in milliseconds like the total, and
  # converted the same way.
  def apply_condition(query, "first_byte_response_time_us", operator, value, _negate),
    do:
      FieldOps.apply_numeric_comparison(
        query,
        :first_byte_response_time_us,
        operator,
        milliseconds_to_us(value)
      )

  def apply_condition(query, "retry_count", operator, value, _negate),
    do: FieldOps.apply_numeric_comparison(query, :retry_count, operator, value)

  def apply_condition(query, "response_delivered_bytes", operator, value, _negate),
    do: FieldOps.apply_numeric_comparison(query, :response_delivered_bytes, operator, value)

  def apply_condition(query, "response_advertised_bytes", operator, value, _negate),
    do: FieldOps.apply_numeric_comparison(query, :response_advertised_bytes, operator, value)

  def apply_condition(query, "test_assertion_failed", operator, value, negate),
    do: FieldOps.apply_boolean_field(query, :test_assertion_failed, operator, value, negate)

  def apply_condition(query, "protocol_negotiated", operator, value, negate),
    do: FieldOps.apply_boolean_field(query, :protocol_negotiated, operator, value, negate)

  def apply_condition(query, "http2_multiplexed", operator, value, negate),
    do: FieldOps.apply_boolean_field(query, :http2_multiplexed, operator, value, negate)

  def apply_condition(query, "http2_stream_id", operator, value, _negate),
    do: FieldOps.apply_numeric_comparison(query, :http2_stream_id, operator, value)

  # A count, not a time: compared as recorded. A row whose reductions are
  # unknown (nil, recorded before they existed) matches no comparison.
  def apply_condition(query, "pipeline_reductions", operator, value, _negate),
    do: FieldOps.apply_numeric_comparison(query, :pipeline_reductions, operator, value)

  def apply_condition(query, "pipeline_evaluation_mode", operator, value, negate),
    do:
      FieldOps.apply_atom_field(
        query,
        :pipeline_evaluation_mode,
        pipeline_evaluation_modes(),
        operator,
        value,
        negate
      )

  def apply_condition(query, "test_matching_mode", operator, value, negate),
    do:
      FieldOps.apply_atom_field(
        query,
        :test_matching_mode,
        test_matching_modes(),
        operator,
        value,
        negate
      )

  def apply_condition(query, "alpn_protocol", operator, value, negate),
    do: FieldOps.apply_string_field(query, :alpn_protocol, operator, value, negate)

  def apply_condition(query, "auth_method", operator, value, negate),
    do: FieldOps.apply_string_field(query, :auth_method, operator, value, negate)

  def apply_condition(query, "auth_ip", operator, value, negate),
    do: FieldOps.apply_string_field(query, :auth_ip, operator, value, negate)

  # Who the caller was (`Proxy.RecordedCaller`): the name it had then, or
  # the key usage plans count it by (`user:<id>`, `subject:<issuer>:<sub>`).
  def apply_condition(query, "caller", operator, value, negate),
    do: apply_caller_field(query, operator, value, negate)

  # The usage plan the request was counted against, by its current name: a
  # plan deleted since matches no name (its id still does, `usage_plan_id`).
  def apply_condition(query, "usage_plan", operator, value, negate),
    do: apply_usage_plan_field(query, operator, value, negate)

  def apply_condition(query, field, operator, value, negate)
      when is_map_key(@load_test_tag_headers, field),
      do:
        apply_load_test_tag_field(
          query,
          Map.fetch!(@load_test_tag_headers, field),
          operator,
          value,
          negate
        )

  def apply_condition(query, "query_params", operator, value, negate),
    do: apply_query_params_field(query, operator, value, negate)

  def apply_condition(query, field, operator, value, negate)
      when field in ["proxy_user_name", "proxy_user"],
      do: apply_proxy_user_field(query, operator, value, negate)

  # How the exchange ended (feature 038) and which way it travelled. All
  # four are atom columns with a vocabulary the resource pins with `one_of`,
  # so the picker offers a dropdown and the handler maps the string back
  # onto that vocabulary instead of interning it. "completed" is the spelling
  # of a NULL termination, the same word the monitor's filter uses.
  def apply_condition(query, "termination", operator, value, negate),
    do:
      FieldOps.apply_atom_field(
        query,
        :termination,
        Termination.terminations(),
        operator,
        value,
        negate,
        nil_value: "completed"
      )

  def apply_condition(query, "termination_phase", operator, value, negate),
    do:
      FieldOps.apply_atom_field(
        query,
        :termination_phase,
        Termination.phases(),
        operator,
        value,
        negate
      )

  def apply_condition(query, "termination_reason", operator, value, negate),
    do:
      FieldOps.apply_atom_field(
        query,
        :termination_reason,
        Termination.reasons(),
        operator,
        value,
        negate
      )

  def apply_condition(query, "direction", operator, value, negate),
    do:
      FieldOps.apply_atom_field(query, :direction, [:forward, :reverse], operator, value, negate)

  def apply_condition(query, "test_executed", operator, value, negate),
    do: FieldOps.apply_boolean_field(query, :test_executed, operator, value, negate)

  def apply_condition(query, "pipelines_applied", operator, value, negate),
    do: FieldOps.apply_boolean_field(query, :pipelines_applied, operator, value, negate)

  # A part a pipeline step left a secret reference in (`metadata.secrets`,
  # `Proxy.ExchangeMetadata`), or `any` part. An exchange recorded before
  # the column, or one no step wrote a secret into, holds none: a negated
  # match keeps it.
  def apply_condition(query, "secrets", operator, value, negate)
      when operator in ["eq", "not_eq"] do
    case secrets_condition(value) do
      {:ok, matches} ->
        if FieldOps.negated?(operator, negate),
          do: filter(query, not (^matches)),
          else: filter(query, ^matches)

      :error ->
        Logger.warning("Search: secrets is not a part of an exchange: #{inspect(value)}")
        if FieldOps.negated?(operator, negate), do: query, else: filter(query, false)
    end
  end

  def apply_condition(query, "test_result", operator, value, negate),
    do: apply_test_result_field(query, operator, value, negate)

  def apply_condition(query, field, operator, _value, _negate) do
    Logger.warning("Unknown field/operator combination: #{field} #{operator}")
    query
  end

  # ============================================================================
  # Connection id
  # ============================================================================

  # One field for both ends of the hop. An exchange carries an inbound and an
  # outbound connection id, and an id pasted out of the Connections tab belongs
  # to whichever side the user was looking at, so a condition on it matches
  # either — the same rule the simple form's Connection ID box follows.
  #
  # Either id can be NULL (a passthrough has no inbound row, a served-from-mock
  # exchange no outbound one), and SQL's three-valued logic would drop those
  # rows from a negated condition: `NOT (NULL = x)` is NULL, not true. The
  # negative form is therefore spelled out per side with its own null guard
  # rather than wrapping the positive one in NOT — "connection id is not X"
  # must keep the exchanges that have no connection id at all.
  defp apply_connection_id_field(query, operator, value, negate) do
    if FieldOps.negated?(operator, negate) do
      apply_connection_id_mismatch(query, operator, value)
    else
      apply_connection_id_match(query, operator, value)
    end
  end

  defp apply_connection_id_match(query, operator, value)
       when operator in ["contains", "not_contains"] do
    pattern = connection_id_pattern(value)

    filter(
      query,
      fragment("CAST(? AS TEXT) ILIKE ?", inbound_connection_id, ^pattern) or
        fragment("CAST(? AS TEXT) ILIKE ?", outbound_connection_id, ^pattern)
    )
  end

  defp apply_connection_id_match(query, operator, value) when operator in ["eq", "not_eq"] do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} ->
        filter(query, inbound_connection_id == ^uuid or outbound_connection_id == ^uuid)

      # Not an id at all: compare as text so the condition narrows to nothing.
      # Dropping it instead would silently widen the query to everything.
      :error ->
        filter(
          query,
          fragment("CAST(? AS TEXT) = ?", inbound_connection_id, ^value) or
            fragment("CAST(? AS TEXT) = ?", outbound_connection_id, ^value)
        )
    end
  end

  defp apply_connection_id_match(query, _operator, _value), do: query

  defp apply_connection_id_mismatch(query, operator, value)
       when operator in ["contains", "not_contains"] do
    pattern = connection_id_pattern(value)

    filter(
      query,
      (is_nil(inbound_connection_id) or
         not fragment("CAST(? AS TEXT) ILIKE ?", inbound_connection_id, ^pattern)) and
        (is_nil(outbound_connection_id) or
           not fragment("CAST(? AS TEXT) ILIKE ?", outbound_connection_id, ^pattern))
    )
  end

  defp apply_connection_id_mismatch(query, operator, value) when operator in ["eq", "not_eq"] do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} ->
        filter(
          query,
          (is_nil(inbound_connection_id) or inbound_connection_id != ^uuid) and
            (is_nil(outbound_connection_id) or outbound_connection_id != ^uuid)
        )

      :error ->
        query
    end
  end

  defp apply_connection_id_mismatch(query, _operator, _value), do: query

  defp connection_id_pattern(value), do: "%#{QueryBuilder.escape_like_pattern(value)}%"

  # ============================================================================
  # Bodies
  # ============================================================================

  # Body field handler (request_body, response_body)
  defp apply_body_field(query, field, operator, value, negate) do
    pattern = "%#{QueryBuilder.escape_like_pattern(value)}%"

    matches =
      MaskedSearch.ash_body_ilike(
        QueryBuilder.masked_config(query),
        Ash.Expr.ref(field),
        pattern
      )

    case {operator, negate} do
      {"contains", false} ->
        filter(query, ^matches)

      {"contains", true} ->
        filter(query, not (^matches))

      {"not_contains", _} ->
        filter(query, not (^matches))

      _ ->
        query
    end
  end

  # ============================================================================
  # Proxy user
  # ============================================================================

  defp apply_caller_field(query, operator, value, negate) do
    case caller_match(operator, value) do
      nil ->
        query

      match ->
        # Negated, a request of no caller is kept, as a negated string
        # field keeps its NULLs (`FieldOps.apply_string_field/5`).
        if FieldOps.negated?(operator, negate),
          do: filter(query, is_nil(caller_key) or not (^match)),
          else: filter(query, ^match)
    end
  end

  # NULL-safe: a caller recorded with a key and no name (a proxy user with
  # no display name) must read false on the name, not NULL, or the negation
  # below would drop its row.
  defp caller_match(op, value) when op in ["contains", "not_contains"] do
    pattern = "%#{QueryBuilder.escape_like_pattern(value)}%"

    expr(
      (not is_nil(caller_name) and ilike(caller_name, ^pattern)) or
        ilike(caller_key, ^pattern)
    )
  end

  defp caller_match(op, value) when op in ["eq", "not_eq"],
    do: expr((not is_nil(caller_name) and caller_name == ^value) or caller_key == ^value)

  defp caller_match(_op, _value), do: nil

  # The subquery needs no tenant predicate: it matches the row's own
  # `usage_plan_id`, a uuid of a plan of the row's tenant, and the search is
  # scoped to the tenant already. It is correlated, one probe of the
  # `usage_plans` primary key per row with a plan.
  defp apply_usage_plan_field(query, operator, value, negate) do
    {match, pattern} =
      if operator in ["eq", "not_eq"],
        do: {"=", value},
        else: {"ILIKE", "%#{QueryBuilder.escape_like_pattern(value)}%"}

    named =
      if match == "=",
        do:
          expr(
            fragment(
              "EXISTS (SELECT 1 FROM usage_plans p WHERE p.id = ? AND p.name = ?)",
              usage_plan_id,
              ^pattern
            )
          ),
        else:
          expr(
            fragment(
              "EXISTS (SELECT 1 FROM usage_plans p WHERE p.id = ? AND p.name ILIKE ?)",
              usage_plan_id,
              ^pattern
            )
          )

    if FieldOps.negated?(operator, negate),
      do: filter(query, not (^named)),
      else: filter(query, ^named)
  end

  # Proxy user field handler (proxy_user_name, proxy_user)
  defp apply_proxy_user_field(query, operator, value, negate) do
    should_negate = negate or operator in ["not_contains", "not_eq"]
    apply_proxy_user_filter(query, operator, value, should_negate)
  end

  defp apply_proxy_user_filter(query, op, value, false) when op in ["contains", "not_contains"] do
    filter(
      query,
      proxy_user.display_name |> ilike(^"%#{value}%") or
        proxy_user.username |> ilike(^"%#{value}%")
    )
  end

  defp apply_proxy_user_filter(query, op, value, true) when op in ["contains", "not_contains"] do
    filter(
      query,
      not (proxy_user.display_name |> ilike(^"%#{value}%") or
             proxy_user.username |> ilike(^"%#{value}%"))
    )
  end

  defp apply_proxy_user_filter(query, op, value, false) when op in ["eq", "not_eq"] do
    filter(query, proxy_user.display_name == ^value or proxy_user.username == ^value)
  end

  defp apply_proxy_user_filter(query, op, value, true) when op in ["eq", "not_eq"] do
    filter(query, proxy_user.display_name != ^value and proxy_user.username != ^value)
  end

  defp apply_proxy_user_filter(query, _operator, _value, _negate), do: query

  # ============================================================================
  # Test result
  # ============================================================================

  defp apply_test_result_field(query, "eq", value, negate) do
    case FieldOps.safe_to_existing_atom(value) do
      {:ok, result_atom} -> apply_test_result_eq(query, result_atom, negate)
      :error -> log_unknown_test_result(query, value)
    end
  end

  defp apply_test_result_field(query, "not_eq", value, negate) do
    case FieldOps.safe_to_existing_atom(value) do
      # Flip negate: not_eq with negate=false → != (negate=true for eq)
      # not_eq with negate=true → double-negation becomes == (negate=false for eq)
      {:ok, result_atom} -> apply_test_result_eq(query, result_atom, !negate)
      :error -> log_unknown_test_result(query, value)
    end
  end

  defp apply_test_result_field(query, op, value, negate) when op in ["in", "not_in"] do
    result_atoms =
      value
      |> FieldOps.parse_list_value()
      |> Enum.flat_map(fn v ->
        case FieldOps.safe_to_existing_atom(v) do
          {:ok, atom} -> [atom]
          :error -> []
        end
      end)

    apply_test_result_list(query, result_atoms, op == "not_in" or negate)
  end

  defp apply_test_result_field(query, _operator, _value, _negate), do: query

  # Filter through `test_executions` (keyed by `test_executions.http_exchange_id`)
  # rather than the exchange's own `test_execution_id`: mocks set the latter, but
  # spy executions are recorded after the exchange row and never back-fill it,
  # so filtering on `test_execution` silently excluded every spy result.
  defp apply_test_result_eq(query, result_atom, false) do
    filter(query, exists(test_executions, execution_result == ^result_atom))
  end

  defp apply_test_result_eq(query, result_atom, true) do
    filter(query, exists(test_executions, execution_result != ^result_atom))
  end

  defp apply_test_result_list(query, result_atoms, false) do
    filter(query, exists(test_executions, execution_result in ^result_atoms))
  end

  defp apply_test_result_list(query, result_atoms, true) do
    filter(query, exists(test_executions, execution_result not in ^result_atoms))
  end

  defp log_unknown_test_result(query, value) do
    Logger.warning("Unknown test result value: #{inspect(value)}")
    query
  end

  # ============================================================================
  # Headers (jsonb)
  # ============================================================================

  defp apply_headers_field(query, operator, value, negate, columns \\ @header_columns) do
    case operator do
      op when op in ["contains", "not_contains"] ->
        case scan_text(value) do
          :none ->
            query

          {:ok, needle} ->
            apply_headers_contains(query, columns, needle, op == "not_contains" or negate)
        end

      op when op in ["eq", "not_eq"] ->
        should_negate = op == "not_eq" or negate
        apply_headers_eq(query, columns, value, should_negate)

      _ ->
        query
    end
  end

  defp apply_headers_contains(query, columns, needle, should_negate) do
    matches = headers_ilike(query, columns, "%#{String.downcase(needle)}%")

    if should_negate do
      filter(query, not (^matches))
    else
      filter(query, ^matches)
    end
  end

  # Either column of a header-shaped pair ILIKE the pattern, matched against
  # its masked form (MaskedSearch). Trailers are header fields and are masked
  # by the same list.
  defp headers_ilike(query, {req, resp}, pattern) do
    cfg = QueryBuilder.masked_config(query)

    expr(
      ^MaskedSearch.ash_json_ilike(cfg, req, :headers, pattern) or
        ^MaskedSearch.ash_json_ilike(cfg, resp, :headers, pattern)
    )
  end

  # Headers equality - handles key/value combinations. A value compared
  # under a masked key never matches (the screen cannot confirm it); key
  # existence is not gated, because the screen shows a masked header's name.
  defp apply_headers_eq(query, columns, %{"key" => key, "value" => val}, negate)
       when is_binary(key) and key != "" and is_binary(val) and val != "" do
    key = String.downcase(key)

    if MaskedSearch.masked_key?(QueryBuilder.masked_config(query), :headers, key) do
      masked_value_condition(query, negate)
    else
      apply_headers_key_value_filter(query, columns, key, val, negate)
    end
  end

  defp apply_headers_eq(query, columns, %{"key" => key, "value" => _}, negate)
       when is_binary(key) and key != "" do
    apply_headers_key_exists_filter(query, columns, String.downcase(key), negate)
  end

  defp apply_headers_eq(query, columns, %{"key" => _, "value" => val}, negate)
       when is_binary(val) and val != "" do
    apply_headers_value_search(query, columns, val, negate)
  end

  defp apply_headers_eq(query, columns, val, negate) when is_binary(val) and val != "" do
    apply_headers_value_search(query, columns, val, negate)
  end

  defp apply_headers_eq(query, _columns, _value, _negate), do: query

  # `key = value` under a masked key: no row can be confirmed to hold the
  # value, so the positive form matches nothing and the negated form
  # everything — both what the screen, showing the mask token, would say.
  defp masked_value_condition(query, false), do: filter(query, fragment("FALSE"))
  defp masked_value_condition(query, true), do: query

  # Header NAMES are case-insensitive (RFC 9110 §5.1). Stored header keys keep
  # their original casing, so key lookups match case-insensitively via
  # `lower(key)` (the search `key` is already lowercased by the caller). This
  # also matches legacy rows whose keys were stored lowercased. Header VALUES
  # remain matched exactly, preserving prior semantics.
  defp apply_headers_key_value_filter(query, {req, resp}, key, val, true) do
    filter(
      query,
      not (fragment(
             "EXISTS (SELECT 1 FROM jsonb_each_text(COALESCE((?)::jsonb, '{}'::jsonb)) AS kv(k, v) WHERE lower(kv.k) = ? AND kv.v = ?)",
             ^req,
             ^key,
             ^val
           ) or
             fragment(
               "EXISTS (SELECT 1 FROM jsonb_each_text(COALESCE((?)::jsonb, '{}'::jsonb)) AS kv(k, v) WHERE lower(kv.k) = ? AND kv.v = ?)",
               ^resp,
               ^key,
               ^val
             ))
    )
  end

  defp apply_headers_key_value_filter(query, {req, resp}, key, val, false) do
    filter(
      query,
      fragment(
        "EXISTS (SELECT 1 FROM jsonb_each_text(COALESCE((?)::jsonb, '{}'::jsonb)) AS kv(k, v) WHERE lower(kv.k) = ? AND kv.v = ?)",
        ^req,
        ^key,
        ^val
      ) or
        fragment(
          "EXISTS (SELECT 1 FROM jsonb_each_text(COALESCE((?)::jsonb, '{}'::jsonb)) AS kv(k, v) WHERE lower(kv.k) = ? AND kv.v = ?)",
          ^resp,
          ^key,
          ^val
        )
    )
  end

  defp apply_headers_key_exists_filter(query, {req, resp}, key, true) do
    filter(
      query,
      not (fragment(
             "EXISTS (SELECT 1 FROM jsonb_object_keys(COALESCE((?)::jsonb, '{}'::jsonb)) AS k WHERE lower(k) = ?)",
             ^req,
             ^key
           ) or
             fragment(
               "EXISTS (SELECT 1 FROM jsonb_object_keys(COALESCE((?)::jsonb, '{}'::jsonb)) AS k WHERE lower(k) = ?)",
               ^resp,
               ^key
             ))
    )
  end

  defp apply_headers_key_exists_filter(query, {req, resp}, key, false) do
    filter(
      query,
      fragment(
        "EXISTS (SELECT 1 FROM jsonb_object_keys(COALESCE((?)::jsonb, '{}'::jsonb)) AS k WHERE lower(k) = ?)",
        ^req,
        ^key
      ) or
        fragment(
          "EXISTS (SELECT 1 FROM jsonb_object_keys(COALESCE((?)::jsonb, '{}'::jsonb)) AS k WHERE lower(k) = ?)",
          ^resp,
          ^key
        )
    )
  end

  defp apply_headers_value_search(query, columns, val, negate) do
    matches = headers_ilike(query, columns, "%#{val}%")

    if negate do
      filter(query, not (^matches))
    else
      filter(query, ^matches)
    end
  end

  # ============================================================================
  # Load-test correlation tags
  # ============================================================================

  # Load-test correlation tags. These live in the REQUEST headers only — a
  # response never carries them — so unlike the generic `headers` field they
  # do not also scan `response_headers`.
  #
  # `keys` is a list because one tag may have been spelled more than one way
  # over time (see @load_test_tag_headers); a row matches when any key holds
  # any of the wanted values. Header names are compared case-insensitively
  # (RFC 9110 §5.1) against stored original-case keys, values exactly.
  defp apply_load_test_tag_field(query, keys, operator, value, negate) do
    case operator do
      op when op in ["eq", "not_eq"] ->
        tag_equality(query, keys, tag_values(value), op == "not_eq" or negate)

      op when op in ["in", "not_in"] ->
        tag_equality(query, keys, tag_list_values(value), op == "not_in" or negate)

      op when op in ["contains", "not_contains"] ->
        tag_contains(query, keys, tag_values(value), op == "not_contains" or negate)

      _ ->
        query
    end
  end

  # A condition whose value reduces to nothing is a no-op, not an empty
  # result: a blank box is not a request to match zero rows.
  defp tag_equality(query, _keys, [], _negate), do: query

  defp tag_equality(query, keys, values, negate),
    do: tag_value_filter(query, keys, values, negate)

  defp tag_contains(query, _keys, [], _negate), do: query

  defp tag_contains(query, keys, [pattern | _], negate),
    do: tag_contains_filter(query, keys, pattern, negate)

  # Accept every shape the advanced-search UI and saved queries produce: a
  # bare string, a multi-select list, and the {key, value} map the JSON field
  # editor emits when a saved query is edited into one of these fields.
  defp tag_values(value) when is_binary(value) do
    case String.trim(value) do
      "" -> []
      trimmed -> [trimmed]
    end
  end

  defp tag_values(value) when is_list(value), do: Enum.flat_map(value, &tag_values/1)

  defp tag_values(%{"value" => value}), do: tag_values(value)

  defp tag_values(value) when is_integer(value), do: [to_string(value)]

  defp tag_values(_value), do: []

  # `in`/`not_in` additionally accept a comma-separated string, the way
  # `FieldOps.parse_list_value/1` does for every other list-operator field.
  # The multi-select always sends a real list, so this is for the hand-built
  # and saved-search JSON that writes `"http,http2"` the way one would for
  # `method` or `client_protocol`; without it the whole string is looked up
  # as one literal header value and matches nothing.
  #
  # `eq` deliberately does NOT split. A value containing a comma is a value,
  # and quietly widening an equality into an OR answers a different question
  # than the one asked — which is also why `parse_list_value/1` is reached
  # only from the list operators in `FieldOps.apply_enum_field/5`.
  defp tag_list_values(value) when is_binary(value), do: FieldOps.parse_list_value(value)

  defp tag_list_values(value) when is_list(value), do: Enum.flat_map(value, &tag_list_values/1)

  defp tag_list_values(%{"value" => value}), do: tag_list_values(value)

  defp tag_list_values(value), do: tag_values(value)

  defp tag_value_filter(query, keys, values, true) do
    filter(
      query,
      not fragment(
        "EXISTS (SELECT 1 FROM jsonb_each_text(COALESCE((?)::jsonb, '{}'::jsonb)) AS kv(k, v) WHERE lower(kv.k) = ANY(?) AND kv.v = ANY(?))",
        request_headers,
        ^keys,
        ^values
      )
    )
  end

  defp tag_value_filter(query, keys, values, false) do
    filter(
      query,
      fragment(
        "EXISTS (SELECT 1 FROM jsonb_each_text(COALESCE((?)::jsonb, '{}'::jsonb)) AS kv(k, v) WHERE lower(kv.k) = ANY(?) AND kv.v = ANY(?))",
        request_headers,
        ^keys,
        ^values
      )
    )
  end

  defp tag_contains_filter(query, keys, pattern, negate) do
    like = "%#{QueryBuilder.escape_like_pattern(pattern)}%"

    if negate do
      filter(
        query,
        not fragment(
          "EXISTS (SELECT 1 FROM jsonb_each_text(COALESCE((?)::jsonb, '{}'::jsonb)) AS kv(k, v) WHERE lower(kv.k) = ANY(?) AND kv.v ILIKE ?)",
          request_headers,
          ^keys,
          ^like
        )
      )
    else
      filter(
        query,
        fragment(
          "EXISTS (SELECT 1 FROM jsonb_each_text(COALESCE((?)::jsonb, '{}'::jsonb)) AS kv(k, v) WHERE lower(kv.k) = ANY(?) AND kv.v ILIKE ?)",
          request_headers,
          ^keys,
          ^like
        )
      )
    end
  end

  # ============================================================================
  # Query params (jsonb)
  # ============================================================================

  # Query params field handler - similar to headers but single field
  defp apply_query_params_field(query, operator, value, negate) do
    case operator do
      op when op in ["contains", "not_contains"] ->
        case scan_text(value) do
          :none ->
            query

          {:ok, needle} ->
            apply_query_params_contains(query, needle, op == "not_contains" or negate)
        end

      op when op in ["eq", "not_eq"] ->
        should_negate = op == "not_eq" or negate
        apply_query_params_eq(query, value, should_negate)

      _ ->
        query
    end
  end

  defp apply_query_params_contains(query, needle, should_negate) do
    matches = params_ilike(query, "%#{String.downcase(needle)}%")

    if should_negate do
      filter(query, not (^matches))
    else
      filter(query, ^matches)
    end
  end

  # `query_params` ILIKE the pattern, matched against its masked form.
  defp params_ilike(query, pattern) do
    MaskedSearch.ash_json_ilike(
      QueryBuilder.masked_config(query),
      Ash.Expr.ref(:query_params),
      :query_params,
      pattern
    )
  end

  # Query params equality - handles key/value combinations
  defp apply_query_params_eq(query, %{"key" => key, "value" => val}, negate)
       when is_binary(key) and key != "" and is_binary(val) and val != "" do
    if MaskedSearch.masked_key?(QueryBuilder.masked_config(query), :query_params, key) do
      masked_value_condition(query, negate)
    else
      apply_query_params_key_value_filter(query, key, val, negate)
    end
  end

  defp apply_query_params_eq(query, %{"key" => key, "value" => _}, negate)
       when is_binary(key) and key != "" do
    apply_query_params_key_exists_filter(query, key, negate)
  end

  defp apply_query_params_eq(query, %{"key" => _, "value" => val}, negate)
       when is_binary(val) and val != "" do
    apply_query_params_value_search(query, val, negate)
  end

  defp apply_query_params_eq(query, val, negate) when is_binary(val) and val != "" do
    apply_query_params_value_search(query, val, negate)
  end

  defp apply_query_params_eq(query, _value, _negate), do: query

  defp apply_query_params_key_value_filter(query, key, val, true) do
    filter(
      query,
      not fragment(
        "(?)::jsonb @> jsonb_build_object(CAST(? AS text), CAST(? AS text))",
        query_params,
        ^key,
        ^val
      )
    )
  end

  defp apply_query_params_key_value_filter(query, key, val, false) do
    filter(
      query,
      fragment(
        "(?)::jsonb @> jsonb_build_object(CAST(? AS text), CAST(? AS text))",
        query_params,
        ^key,
        ^val
      )
    )
  end

  defp apply_query_params_key_exists_filter(query, key, true) do
    filter(query, not fragment("jsonb_exists((?)::jsonb, ?)", query_params, ^key))
  end

  defp apply_query_params_key_exists_filter(query, key, false) do
    filter(query, fragment("jsonb_exists((?)::jsonb, ?)", query_params, ^key))
  end

  defp apply_query_params_value_search(query, val, true) do
    filter(query, not (^params_ilike(query, "%#{val}%")))
  end

  defp apply_query_params_value_search(query, val, false) do
    filter(query, ^params_ilike(query, "%#{val}%"))
  end

  # ============================================================================
  # Value helpers
  # ============================================================================

  # The needle for a `contains` scan over headers or query params, or `:none`
  # when the value carries nothing to search for.
  #
  # `QueryBuilder.validate_query/2` checks that a condition names a field and
  # an operator, never that the value suits them, and an advanced query is
  # plain URL or saved-search JSON — so a multi-select saved under `in` and
  # later switched to `contains` hands a LIST to a branch that expected a
  # string. `String.downcase/1` raised on it and `build_query/3`'s blanket
  # rescue turned that into a failed SEARCH, when every neighbouring handler
  # ignores a value it cannot use and leaves the rest of the query standing.
  #
  # A list takes its first element, as `tag_contains/4` does. Whitespace is
  # NOT trimmed: for a substring scan the spaces are part of the needle, and
  # `tag_values/1` trims only because an exact tag match cannot want them.
  # A map without a usable `"value"` is `:none` rather than the old `""`,
  # which built `%%` — harmless for `contains`, but `not_contains` then
  # excluded every row on the strength of a value nobody supplied.
  defp scan_text(value) when is_binary(value) do
    if value == "", do: :none, else: {:ok, value}
  end

  defp scan_text(%{"value" => value}), do: scan_text(value)

  defp scan_text([value | _]), do: scan_text(value)

  defp scan_text(value) when is_integer(value), do: {:ok, to_string(value)}

  defp scan_text(_value), do: :none

  # The field is entered in milliseconds and stored in microseconds. A
  # fraction is meaningful at this scale and the "(ms)" label invites one, so
  # "1.5" is 1500 µs rather than the ArgumentError an integer-only parse
  # raised, which surfaced as "Failed to build query".
  defp milliseconds_to_us(value) when is_integer(value), do: value * 1000
  defp milliseconds_to_us(value) when is_float(value), do: round(value * 1000)

  defp milliseconds_to_us(value) when is_binary(value) do
    case Float.parse(value) do
      {ms, ""} -> round(ms * 1000)
      _ -> raise ArgumentError, "expected a number of milliseconds, got: #{inspect(value)}"
    end
  end

  # ============================================================================
  # Catalogue
  # ============================================================================

  # `supported_fields/0` is what the picker offers; this list is what a query
  # may CONTAIN, so it keeps the retired "exchange_id" alias that saved
  # searches still carry.
  @impl true
  def valid_field?(field) do
    field in [
      "id",
      "exchange_id",
      "url",
      "forwarded_url",
      "forwarded_host",
      "method",
      "status_code",
      "client_ip",
      "proxy_user_id",
      "connection_id",
      "parent_exchange_id",
      "trace_id",
      "secrets",
      "proxy_user_name",
      "proxy_user",
      "headers",
      "query_params",
      "request_body",
      "response_body",
      "response_time_us",
      "pipeline_time_us",
      "pipeline_match_us",
      "pipeline_execution_us",
      "request_body_size",
      "response_body_size",
      "client_protocol",
      "upstream_protocol",
      "test_executed",
      "test_result",
      "pipelines_applied",
      "termination",
      "termination_phase",
      "termination_reason",
      "direction",
      "trailers",
      "first_byte_response_time_us",
      "retry_count",
      "response_delivered_bytes",
      "response_advertised_bytes",
      "test_assertion_failed",
      "protocol_negotiated",
      "http2_multiplexed",
      "reverse_site_id",
      "alpn_protocol",
      "auth_method",
      "auth_ip",
      "caller",
      "usage_plan",
      "http2_stream_id",
      "pipeline_reductions",
      "pipeline_evaluation_mode",
      "test_matching_mode"
    ] or field in @millisecond_fields or is_map_key(@uuid_fields, field) or
      is_map_key(@word_fields, field) or is_map_key(@load_test_tag_headers, field)
  end

  defp secrets_condition("any"),
    do:
      {:ok,
       expr(
         fragment(
           "jsonb_array_length(COALESCE(? -> 'secrets', '[]'::jsonb)) > 0",
           ^ref(:metadata)
         )
       )}

  defp secrets_condition(part) do
    if part in secret_part_names(),
      do:
        {:ok,
         expr(
           fragment(
             "jsonb_exists(COALESCE(? -> 'secrets', '[]'::jsonb), ?)",
             ^ref(:metadata),
             ^part
           )
         )},
      else: :error
  end

  defp secret_part_names, do: Enum.map(ExchangeMetadata.secret_parts(), &Atom.to_string/1)

  @impl true
  def default_field, do: "url"

  @impl true
  def supported_fields do
    %{
      "id" => %{
        type: :string,
        operators: [:contains, :not_contains, :eq, :not_eq],
        label: "Exchange ID"
      },
      "url" => %{
        type: :string,
        operators: [:contains, :not_contains, :eq, :not_eq],
        label: "URL"
      },
      "forwarded_url" => %{
        type: :string,
        operators: [:contains, :not_contains, :eq, :not_eq],
        label: "Forwarded URL"
      },
      "forwarded_host" => %{
        type: :string,
        operators: [:contains, :not_contains, :eq, :not_eq],
        label: "Forwarded Host"
      },
      "method" => %{
        type: :enum,
        operators: [:eq, :not_eq, :in, :not_in],
        values: ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"],
        label: "Method"
      },
      "status_code" => %{
        type: :integer,
        operators: [:eq, :not_eq, :gt, :gte, :lt, :lte, :in, :not_in],
        label: "Status Code"
      },
      "client_ip" => %{
        type: :string,
        operators: [:contains, :not_contains, :eq, :not_eq],
        label: "Client IP"
      },
      "connection_id" => %{
        type: :string,
        operators: [:contains, :not_contains, :eq, :not_eq],
        label: "Connection ID"
      },
      "proxy_user_name" => %{
        type: :string,
        operators: [:eq, :not_eq, :contains, :not_contains],
        label: "Proxy User"
      },
      "headers" => %{
        type: :json,
        operators: [:contains, :not_contains, :eq, :not_eq],
        label: "Headers"
      },
      "query_params" => %{
        type: :json,
        operators: [:contains, :not_contains, :eq, :not_eq],
        label: "Query Parameters"
      },
      "request_body" => %{
        type: :text,
        operators: [:contains, :not_contains],
        label: "Request Body"
      },
      "response_body" => %{
        type: :text,
        operators: [:contains, :not_contains],
        label: "Response Body"
      },
      "response_time_us" => %{
        type: :integer,
        operators: [:eq, :not_eq, :gt, :gte, :lt, :lte],
        label: "Response Time (ms)"
      },
      "pipeline_time_us" => %{
        type: :integer,
        operators: [:eq, :not_eq, :gt, :gte, :lt, :lte],
        label: "Pipeline Time (ms)"
      },
      "pipeline_match_us" => %{
        type: :integer,
        operators: [:eq, :not_eq, :gt, :gte, :lt, :lte],
        label: "Pipeline Match Time (ms)"
      },
      "pipeline_execution_us" => %{
        type: :integer,
        operators: [:eq, :not_eq, :gt, :gte, :lt, :lte],
        label: "Pipeline Execution Time (ms)"
      },
      "request_body_size" => %{
        type: :integer,
        operators: [:eq, :not_eq, :gt, :gte, :lt, :lte],
        label: "Request Body Size"
      },
      "response_body_size" => %{
        type: :integer,
        operators: [:eq, :not_eq, :gt, :gte, :lt, :lte],
        label: "Response Body Size"
      },
      "client_protocol" => %{
        type: :enum,
        operators: [:eq, :not_eq, :in, :not_in],
        values: ["HTTP/1.0", "HTTP/1.1", "HTTP/2"],
        label: "Client Protocol"
      },
      "upstream_protocol" => %{
        type: :enum,
        operators: [:eq, :not_eq, :in, :not_in],
        values: ["HTTP/1.0", "HTTP/1.1", "HTTP/2"],
        label: "Upstream Protocol"
      },
      "test_executed" => %{
        type: :enum,
        operators: [:eq],
        values: ["true", "false"],
        label: "Test Executed"
      },
      "test_result" => %{
        type: :enum,
        operators: [:eq, :not_eq, :in, :not_in],
        values: ["success", "failure", "error"],
        label: "Test Result"
      },
      "pipelines_applied" => %{
        type: :enum,
        operators: [:eq],
        values: ["true", "false"],
        label: "Pipelines Applied"
      },
      "termination" => %{
        type: :enum,
        operators: [:eq, :not_eq, :in, :not_in],
        values: ["completed" | Enum.map(Termination.terminations(), &Atom.to_string/1)],
        value_labels: %{
          "completed" => "Completed",
          "client_aborted" => "Client aborted",
          "upstream_aborted" => "Upstream aborted",
          "proxy_refused" => "Proxy refused",
          "proxy_error" => "Proxy error"
        },
        label: "Outcome"
      },
      "termination_phase" => %{
        type: :enum,
        operators: [:eq, :not_eq, :in, :not_in],
        values: Enum.map(Termination.phases(), &Atom.to_string/1),
        value_labels: %{
          "request_body" => "Request body",
          "awaiting_response_head" => "Awaiting response head",
          "response_body" => "Response body"
        },
        label: "Outcome Phase"
      },
      "termination_reason" => %{
        type: :enum,
        operators: [:eq, :not_eq, :in, :not_in],
        values: Enum.map(Termination.reasons(), &Atom.to_string/1),
        label: "Outcome Reason"
      },
      "direction" => %{
        type: :enum,
        operators: [:eq, :not_eq],
        values: ["forward", "reverse"],
        value_labels: %{"forward" => "Forward", "reverse" => "Reverse"},
        label: "Direction"
      },
      "trailers" => %{
        type: :json,
        operators: [:contains, :not_contains, :eq, :not_eq],
        label: "Trailers"
      },
      "first_byte_response_time_us" => %{
        type: :integer,
        operators: [:eq, :not_eq, :gt, :gte, :lt, :lte],
        label: "Time To First Byte (ms)"
      },
      "retry_count" => %{
        type: :integer,
        operators: [:eq, :not_eq, :gt, :gte, :lt, :lte],
        label: "Retry Count"
      },
      "response_delivered_bytes" => %{
        type: :integer,
        operators: [:eq, :not_eq, :gt, :gte, :lt, :lte],
        label: "Response Delivered Bytes"
      },
      "response_advertised_bytes" => %{
        type: :integer,
        operators: [:eq, :not_eq, :gt, :gte, :lt, :lte],
        label: "Response Advertised Bytes"
      },
      "test_assertion_failed" => %{
        type: :enum,
        operators: [:eq],
        values: ["true", "false"],
        label: "Test Assertion Failed"
      },
      "protocol_negotiated" => %{
        type: :enum,
        operators: [:eq],
        values: ["true", "false"],
        label: "Protocol Negotiated"
      },
      "http2_multiplexed" => %{
        type: :enum,
        operators: [:eq],
        values: ["true", "false"],
        label: "HTTP/2 Multiplexed"
      },
      "pipeline_request_us" => %{
        type: :integer,
        operators: [:eq, :not_eq, :gt, :gte, :lt, :lte],
        label: "Pipeline Request Time (ms)"
      },
      "pipeline_response_us" => %{
        type: :integer,
        operators: [:eq, :not_eq, :gt, :gte, :lt, :lte],
        label: "Pipeline Response Time (ms)"
      },
      "pipeline_outbound_us" => %{
        type: :integer,
        operators: [:eq, :not_eq, :gt, :gte, :lt, :lte],
        label: "Pipeline Outbound Time (ms)"
      },
      "pipeline_reductions" => %{
        type: :integer,
        operators: [:eq, :not_eq, :gt, :gte, :lt, :lte],
        label: "Pipeline Reductions"
      },
      "pipeline_evaluation_time_us" => %{
        type: :integer,
        operators: [:eq, :not_eq, :gt, :gte, :lt, :lte],
        label: "Pipeline Engine Time (ms)"
      },
      "pipeline_evaluation_mode" => %{
        type: :enum,
        operators: [:eq, :not_eq, :in, :not_in],
        values: Enum.map(pipeline_evaluation_modes(), &Atom.to_string/1),
        label: "Pipeline Evaluation Mode"
      },
      "test_matching_time_us" => %{
        type: :integer,
        operators: [:eq, :not_eq, :gt, :gte, :lt, :lte],
        label: "Test Matching Time (ms)"
      },
      "test_matching_mode" => %{
        type: :enum,
        operators: [:eq, :not_eq, :in, :not_in],
        values: Enum.map(test_matching_modes(), &Atom.to_string/1),
        label: "Test Matching Mode"
      },
      "test_kind" => %{
        type: :enum,
        operators: [:eq, :not_eq],
        values: @word_fields["test_kind"],
        label: "Test Kind"
      },
      "executed_test_id" => %{
        type: :string,
        operators: [:eq, :not_eq, :contains, :not_contains],
        label: "Test ID"
      },
      "test_execution_id" => %{
        type: :string,
        operators: [:eq, :not_eq, :contains, :not_contains],
        label: "Test Execution ID"
      },
      "inbound_connection_id" => %{
        type: :string,
        operators: [:eq, :not_eq, :contains, :not_contains],
        label: "Inbound Connection ID"
      },
      "outbound_connection_id" => %{
        type: :string,
        operators: [:eq, :not_eq, :contains, :not_contains],
        label: "Outbound Connection ID"
      },
      "http2_stream_id" => %{
        type: :integer,
        operators: [:eq, :not_eq, :gt, :gte, :lt, :lte],
        label: "HTTP/2 Stream ID"
      },
      "answered_by" => %{
        type: :enum,
        operators: [:eq, :not_eq],
        values: @word_fields["answered_by"],
        value_labels: %{"pipeline" => "Pipeline", "cache" => "Cache"},
        label: "Answered By"
      },
      "upstream" => %{
        type: :enum,
        operators: [:eq, :not_eq],
        values: @word_fields["upstream"],
        value_labels: %{
          "called" => "Called",
          "not_called" => "Not called",
          "failed" => "Failed",
          "replaced" => "Replaced"
        },
        label: "Upstream"
      },
      "on_error" => %{
        type: :enum,
        operators: [:eq, :not_eq],
        values: @word_fields["on_error"],
        value_labels: %{"answered" => "Answered", "ran" => "Ran"},
        label: "On Error"
      },
      "reverse_site_id" => %{
        type: :string,
        operators: [:contains, :not_contains, :eq, :not_eq],
        label: "Reverse Site ID"
      },
      "secrets" => %{
        type: :enum,
        operators: [:eq, :not_eq],
        values: ["any" | Enum.map(ExchangeMetadata.secret_parts(), &Atom.to_string/1)],
        value_labels: %{
          "any" => "Any part",
          "url" => "URL",
          "request_headers" => "Request headers",
          "request_body" => "Request body",
          "response_headers" => "Response headers",
          "response_body" => "Response body",
          "variables" => "Variables"
        },
        label: "Secret Written To"
      },
      "parent_exchange_id" => %{
        type: :string,
        operators: [:eq, :not_eq],
        label: "Called By (Exchange ID)"
      },
      "trace_id" => %{
        type: :string,
        operators: [:eq, :not_eq],
        label: "Trace ID"
      },
      "alpn_protocol" => %{
        type: :string,
        operators: [:eq, :not_eq, :contains, :not_contains],
        label: "ALPN Protocol"
      },
      "auth_method" => %{
        type: :string,
        operators: [:eq, :not_eq, :contains, :not_contains],
        label: "Auth Method"
      },
      "auth_ip" => %{
        type: :string,
        operators: [:eq, :not_eq, :contains, :not_contains],
        label: "Auth IP"
      },
      "caller" => %{
        type: :string,
        operators: [:eq, :not_eq, :contains, :not_contains],
        label: "Caller"
      },
      "usage_plan" => %{
        type: :string,
        operators: [:eq, :not_eq, :contains, :not_contains],
        label: "Usage Plan"
      },
      "usage_plan_id" => %{
        type: :string,
        operators: [:contains, :not_contains, :eq, :not_eq],
        label: "Usage Plan ID"
      },
      "load_test_run_id" => %{
        type: :string,
        operators: [:eq, :not_eq, :contains, :not_contains],
        label: "Load Test Run ID"
      },
      "load_test_protocol" => %{
        type: :enum,
        operators: [:eq, :not_eq, :in, :not_in],
        values: AlterneraProxy.Observatory.protocols(),
        label: "Load Test Protocol"
      },
      "load_test_size" => %{
        type: :enum,
        operators: [:eq, :not_eq, :in, :not_in],
        values: AlterneraProxy.Observatory.payload_sizes(),
        label: "Load Test Size"
      },
      "load_test_scenario" => %{
        type: :string,
        operators: [:eq, :not_eq, :contains, :not_contains],
        label: "Load Test Scenario"
      },
      "load_test_door" => %{
        type: :enum,
        operators: [:eq, :not_eq, :in, :not_in],
        values: AlterneraProxy.Observatory.load_doors(),
        label: "Load Test Door"
      },
      "load_test_pipeline_profile" => %{
        type: :enum,
        operators: [:eq, :not_eq, :in, :not_in],
        values: AlterneraProxy.Observatory.pipeline_profiles(),
        label: "Load Test Pipeline"
      },
      "load_test_pipeline_mode" => %{
        type: :enum,
        operators: [:eq, :not_eq, :in, :not_in],
        values: AlterneraProxy.Observatory.pipeline_modes(),
        label: "Load Test Pipeline Mode"
      }
    }
  end
end
