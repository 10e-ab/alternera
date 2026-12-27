defmodule Alternera.FilterGenerators do
  @moduledoc """
  `StreamData` generators for the monitor's filterable rows and filter sets.

  The vocabularies are deliberately tiny and deliberately overlapping. Rows
  drawn from a wide random space almost never match a randomly drawn filter,
  so the property degenerates into "empty == empty == empty" and proves
  nothing. Here four methods, five hosts and six path words are shared
  between the row generator and the filter generator, and the query strings
  reuse the path words, so a `url` filter and a `query_params` filter can
  disagree about the same row — which is exactly the kind of drift the oracle
  is looking for.
  """

  use ExUnitProperties

  alias Alternera.Partition.UUIDv7

  @doc """
  `max_runs` for a filter-oracle property: `ci_runs` on CI (GitHub Actions
  sets `CI`), half of it, at least ten, everywhere else.

  Every oracle run mounts its LiveView more than once, so the full count is
  seconds per property. Locally the lower count still catches a filter that
  drifts on most inputs, and CI keeps the search that finds the rare ones.
  Not lower than ten: at five, one run in ten had no generated filter match
  any generated row, which fails the properties' coverage assertion.
  `ORACLE_MAX_RUNS` overrides both.
  """
  def oracle_max_runs(ci_runs) do
    case System.get_env("ORACLE_MAX_RUNS") do
      nil -> if System.get_env("CI"), do: ci_runs, else: max(div(ci_runs, 2), 10)
      runs -> String.to_integer(runs)
    end
  end

  @methods ~w(GET POST PUT DELETE)
  @hosts ~w(api.example.com erp.local eu1.ingest.example.com cdn.example.net auth.example.org)
  # Path words that also appear in the generated query strings, so that `url`
  # (path-only, by design) and `query_params` can disagree about a row.
  @path_words ~w(metrics ping v1 v2 export session)
  @statuses [200, 201, 302, 404, 500]
  @terminations [nil, :client_aborted, :upstream_aborted, :proxy_refused, :proxy_error]
  # As stored on the row; NULL on a row recorded before the columns, or one
  # the client or the proxy ended otherwise. The upstream filter offers the
  # four values; the On error filter "any", "answered" and "ran".
  @upstreams [nil, "called", "not_called", "failed", "replaced"]
  @on_errors [nil, "answered", "ran"]
  # As stored on the row. The proxy writes the wire version.
  @protocols ["HTTP/1.0", "HTTP/1.1", "HTTP/2"]
  # As offered by the two protocol selects, which is a different vocabulary
  # from the stored value: the select sends "http2", the row says "HTTP/2".
  @protocol_filters ~w(http1 http2 none)
  # Either side of the size thresholds the filter generator uses.
  @body_sizes [0, 99, 100, 101, 1_024, 10_000]
  # Mixed case on purpose: header matching lowercases both sides, and header
  # case is stored as sent.
  @header_keys ["Content-Type", "x-request-id", "X-Load-Test-Run", "authorization"]
  # Shared between the row generator and the connection_id filter, so the
  # filter can actually select a subset. `nil` models an exchange recorded
  # without a connection on that leg.
  @connection_ids [
    "019ff1b3-d09b-791e-86d1-4f9145fd58b5",
    "019ff1b3-d09b-791e-86d1-4f9145fd58b6",
    "019ff1b3-d09b-791e-86d1-4f9145fd58b7",
    nil
  ]
  # The simulation runs a row can belong to; nil is ordinary traffic.
  @simulation_runs [
    "019ff1b3-d09b-791e-86d1-4f9145fd58c1",
    "019ff1b3-d09b-791e-86d1-4f9145fd58c2",
    nil
  ]
  # A well-formed uuid that is never put on a row.
  @unused_connection_id "019ff1b3-d09b-791e-86d1-4f9145fd58ff"

  @doc """
  Generates the attribute map for one HTTP exchange row.

  Returned as a plain map for `Alternera.ListFixtures.create_http_exchange/2`.
  """
  def exchange_gen do
    gen all(
          method <- member_of(@methods),
          host <- member_of(@hosts),
          path_a <- member_of(@path_words),
          path_b <- member_of(@path_words),
          query_word <- member_of(@path_words),
          status <- member_of(@statuses),
          termination <- member_of(@terminations),
          upstream <- member_of(@upstreams),
          on_error <- member_of(@on_errors),
          client_protocol <- member_of(@protocols),
          upstream_protocol <- member_of(@protocols),
          request_body_size <- member_of(@body_sizes),
          response_body_size <- member_of(@body_sizes),
          header_key <- member_of(@header_keys),
          body_word <- member_of(@path_words),
          inbound_connection_id <- member_of(@connection_ids),
          outbound_connection_id <- member_of(@connection_ids),
          simulation_run_id <- member_of(@simulation_runs),
          response_time_ms <- member_of([1, 50, 250, 1_000])
        ) do
      %{
        method: method,
        url: "https://#{host}/#{path_a}/#{path_b}?scope=#{query_word}",
        status_code: status,
        termination: termination,
        termination_phase: if(termination, do: :response_body),
        upstream: upstream,
        on_error: on_error,
        client_protocol: client_protocol,
        upstream_protocol: upstream_protocol,
        request_body_size: request_body_size,
        response_body_size: response_body_size,
        request_headers: %{header_key => "test-#{body_word}"},
        response_headers: %{"content-type" => "application/json"},
        query_params: %{"scope" => query_word},
        inbound_connection_id: inbound_connection_id,
        outbound_connection_id: outbound_connection_id,
        simulation_run_id: simulation_run_id,
        request_text_body: "request body mentioning #{body_word}",
        response_text_body: "response body mentioning #{body_word}",
        response_time_us: response_time_ms * 1_000
      }
    end
  end

  @doc """
  Generates a filter map with 0-3 active fields, drawn from the row vocabularies.

  Excluded on purpose:

  `direction` is excluded: the tab blanks it unless the reverse-proxy
  installation flag is on, and that flag is global application config, which
  would force the oracle to `async: false`.

  An `"id"` value may come back as a `{:row_id, index}` placeholder — row ids
  are only known once the rows are inserted. Run the result through
  `resolve_filters/2` before using it.
  """
  def http_filters_gen do
    gen all(
          fields <-
            uniq_list_of(member_of(filter_fields()), min_length: 0, max_length: 3, max_tries: 100),
          values <- fixed_map(Map.new(fields, fn field -> {field, value_gen(field)} end))
        ) do
      values
    end
  end

  defp filter_fields do
    ~w(methods url status protocol client_protocol termination upstream on_error query_params headers body
       response_time_min response_time_max request_body_size response_body_size
       id connection_id simulation)
  end

  # Only whole uuids: `FilterHelpers.validate_uuid_field/4` rejects anything
  # else for both id fields, and an invalid value stops the tab loading at all
  # rather than narrowing — a different behaviour from filtering, and not what
  # this property is about. (`QueryBuilder.apply_id_filter/2` matches no row
  # for anything but one full uuid, the same rule.)
  #
  # Row ids are assigned by the database, so a literal cannot select one. The
  # placeholder is resolved against the inserted rows by `resolve_filters/2`.
  defp value_gen("id") do
    one_of([
      constant(@unused_connection_id),
      map(integer(0..20), fn index -> {:row_id, index} end)
    ])
  end

  defp value_gen("connection_id") do
    one_of([
      member_of(Enum.reject(@connection_ids, &is_nil/1)),
      constant(@unused_connection_id)
    ])
  end

  # `max_tries`: drawing 3 unique values from 4 hits 10 duplicates in a row,
  # StreamData's default give-up, often enough to fail a run now and then.
  defp value_gen("methods"),
    do: uniq_list_of(member_of(@methods), min_length: 1, max_length: 3, max_tries: 100)

  defp value_gen("url") do
    one_of([
      member_of(@path_words),
      # OR terms, and mixed case: matching is case-insensitive.
      map({member_of(@path_words), member_of(@path_words)}, fn {a, b} ->
        String.upcase(a) <> "|" <> b
      end)
    ])
  end

  defp value_gen("status") do
    one_of([
      member_of(~w(2xx 3xx 4xx 5xx)),
      map(member_of(@statuses), &to_string/1),
      constant("200|404")
    ])
  end

  defp value_gen("protocol"), do: member_of(@protocol_filters)
  defp value_gen("client_protocol"), do: member_of(@protocol_filters)

  defp value_gen("termination"),
    do:
      member_of(
        ~w(completed terminated client_aborted upstream_aborted proxy_refused proxy_error)
      )

  defp value_gen("upstream"), do: member_of(~w(called not_called failed replaced))
  defp value_gen("on_error"), do: member_of(~w(any answered ran))

  # A run's id, and values that are none of the filter's, which it ignores.
  # The tab ignores the filter unless the tenant has the simulator on.
  defp value_gen("simulation") do
    member_of(
      ["only", "without", "sometimes", "019ff1b3", @unused_connection_id] ++
        Enum.reject(@simulation_runs, &is_nil/1)
    )
  end

  defp value_gen("query_params"), do: member_of(@path_words)
  defp value_gen("headers"), do: member_of(["content-type", "X-Request-Id", "x-load-test-run"])
  defp value_gen("body"), do: member_of(@path_words)
  defp value_gen("response_time_min"), do: map(member_of([1, 50, 250]), &to_string/1)
  defp value_gen("response_time_max"), do: map(member_of([50, 250, 1_000]), &to_string/1)

  defp value_gen(size) when size in ["request_body_size", "response_body_size"] do
    map({member_of([">", "<", "="]), member_of([0, 100, 1_024])}, fn {op, n} -> "#{op}#{n}" end)
  end

  @doc """
  Generates the tab's time range as `{from, to}` DateTimes, or `nil`.

  `nil` means "leave the time range alone", which is the default relative
  lookback of the last 60 minutes — always wide enough for rows a test has
  just inserted. A non-nil range is absolute and goes into the URL as
  `time_range=custom`, so both a cold mount and a live push resolve it to the
  same bounds.

  Both ends are truncated to the minute, because that is all a
  `datetime-local` control carries and all that survives the round trip
  through `parse_custom_dates/3`.

  Both ends are always set, and `from` is always before `to`:
  `FilterHelpers.validate_date_range_fields/3` rejects anything else, and a
  rejected range stops the tab loading rather than narrowing it — a different
  behaviour from filtering, and not what the oracle is measuring.
  """
  def http_window_gen do
    one_of([
      constant(nil),
      map(
        member_of([
          # Entirely in the past: the query returns nothing, so neither may
          # the live table. This is the case the predicate used to get wrong.
          {-120, -1},
          {-120, 120},
          {-5, 120},
          # Entirely in the future: nothing matches either.
          {5, 120}
        ]),
        fn {from_minutes, to_minutes} ->
          now = DateTime.utc_now()
          {shift_to_minute(now, from_minutes), shift_to_minute(now, to_minutes)}
        end
      )
    ])
  end

  defp shift_to_minute(now, minutes) do
    now
    |> DateTime.add(minutes, :minute)
    |> Map.merge(%{second: 0, microsecond: {0, 0}})
  end

  @doc """
  Replaces a `{:row_id, index}` placeholder with a real row's id.

  The index wraps, so it selects one of the rows whatever length the list
  came out at.
  """
  def resolve_filters(filters, records) do
    Map.new(filters, fn
      {"id", {:row_id, index}} ->
        {"id", records |> Enum.at(rem(index, length(records))) |> Map.fetch!(:id) |> to_string()}

      other ->
        other
    end)
  end

  @doc """
  Encodes a filter map and time range as the monitor's URL query string.

  Mirrors `FilterHelpers.load_http_filters_from_params/2`: every field is a
  flat param, and `methods` is comma-separated. A non-nil `window` adds the
  `time_range=custom` triplet the tab reads at mount.
  """
  def encode_filters(filters, window \\ nil) do
    filters
    |> Enum.map(fn
      {"methods", methods} -> {"methods", Enum.join(methods, ",")}
      {key, value} -> {key, value}
    end)
    |> Enum.concat(window_params(window))
    |> URI.encode_query()
  end

  defp window_params(nil), do: []

  defp window_params({from, to}) do
    [
      {"time_range", "custom"},
      {"date_from", encode_datetime_local(from)},
      {"date_to", encode_datetime_local(to)}
    ]
  end

  defp encode_datetime_local(nil), do: ""

  defp encode_datetime_local(%DateTime{} = dt) do
    dt |> DateTime.to_naive() |> NaiveDateTime.to_iso8601() |> String.slice(0, 16)
  end

  # ---------------------------------------------------------------------------
  # WebSocket messages tab
  # ---------------------------------------------------------------------------

  @ws_paths ~w(socket stream events notify)
  @ws_directions ~w(client_to_server server_to_client)
  @ws_message_types ~w(text binary)
  # Words shared with the payload filter so a filter can select a subset.
  @ws_payload_words ~w(heartbeat subscribe publish ack error)
  @ws_payload_sizes [0, 99, 100, 101, 4_096]

  @doc """
  Generates the attributes for one WebSocket message.

  `session_index` picks which of the test's sessions the message belongs to;
  the URL filter matches the *session's* url, so a test needs several.
  """
  def ws_message_gen(session_count) do
    gen all(
          session_index <- integer(0..(session_count - 1)),
          direction <- member_of(@ws_directions),
          message_type <- member_of(@ws_message_types),
          payload_size <- member_of(@ws_payload_sizes),
          word <- member_of(@ws_payload_words),
          opcode <- member_of([1, 2])
        ) do
      %{
        session_index: session_index,
        attrs: %{
          direction: direction,
          message_type: message_type,
          opcode: opcode,
          payload_size: payload_size,
          payload_text: "payload mentioning #{word}",
          payload_preview: "payload mentioning #{word}"
        }
      }
    end
  end

  @doc """
  The session urls the message generator draws from, one per path word.
  """
  def ws_session_urls, do: Enum.map(@ws_paths, &"wss://app.example.test/#{&1}")

  @doc """
  Generates a WebSocket message filter map with 0-3 active fields.

  `"session_id"` may come back as a `{:ws_session, index}` placeholder, since
  session ids are only known once the sessions are inserted; run the result
  through `resolve_ws_message_filters/2`. Whole uuids only — the tab
  validates the field and refuses to load at all on anything else.
  """
  def ws_message_filters_gen do
    gen all(
          fields <-
            uniq_list_of(member_of(ws_message_filter_fields()),
              min_length: 0,
              max_length: 3,
              max_tries: 100
            ),
          values <- fixed_map(Map.new(fields, fn field -> {field, ws_value_gen(field)} end))
        ) do
      values
    end
  end

  defp ws_message_filter_fields,
    do: ~w(url direction message_type payload size_min size_max session_id)

  defp ws_value_gen("url"), do: member_of(@ws_paths)
  defp ws_value_gen("direction"), do: member_of(["all" | @ws_directions])
  defp ws_value_gen("message_type"), do: member_of(["all" | @ws_message_types])

  defp ws_value_gen("payload") do
    one_of([
      member_of(@ws_payload_words),
      map({member_of(@ws_payload_words), member_of(@ws_payload_words)}, fn {a, b} ->
        String.upcase(a) <> "|" <> b
      end)
    ])
  end

  defp ws_value_gen("size_min"), do: map(member_of([0, 100, 4_096]), &to_string/1)
  defp ws_value_gen("size_max"), do: map(member_of([99, 100, 4_096]), &to_string/1)

  defp ws_value_gen("session_id") do
    one_of([
      constant(@unused_connection_id),
      map(integer(0..20), fn index -> {:ws_session, index} end)
    ])
  end

  @doc """
  Replaces a `{:ws_session, index}` placeholder with a real session id.
  """
  def resolve_ws_message_filters(filters, sessions) do
    Map.new(filters, fn
      {"session_id", {:ws_session, index}} ->
        {"session_id",
         sessions |> Enum.at(rem(index, length(sessions))) |> Map.fetch!(:id) |> to_string()}

      other ->
        other
    end)
  end

  @doc """
  Encodes WebSocket message filters as the monitor's URL query string.

  Mirrors `FilterHelpers.load_ws_message_filters_from_params/2`: flat params,
  and a non-nil `window` becomes the `time_range=custom` triplet.
  """
  def encode_ws_message_filters(filters, window \\ nil) do
    # `url` and `direction` are the HTTP tab's; this tab reads its own under
    # a `msg_` prefix.
    filters
    |> Enum.map(fn
      {"url", value} -> {"msg_url", value}
      {"direction", value} -> {"msg_direction", value}
      {key, value} -> {key, value}
    end)
    |> Enum.concat(window_params(window))
    |> URI.encode_query()
  end

  # ---------------------------------------------------------------------------
  # WebSocket sessions tab
  # ---------------------------------------------------------------------------

  @ws_hosts ~w(chat.example.test api.example.test edge.example.net)
  # "connecting" and "connected" are both the Active bucket; "closed" is
  # Disconnected. The filter select offers all/active/disconnected.
  @ws_statuses ~w(connecting connected closed)

  @doc """
  Generates the attributes for one WebSocket session.

  `connection_index` picks one of `@connection_ids`, shared with the
  inbound-connection filter so it can select a subset.
  """
  def ws_session_gen do
    gen all(
          host <- member_of(@ws_hosts),
          path <- member_of(@ws_paths),
          status <- member_of(@ws_statuses),
          connection_id <- member_of(@connection_ids)
        ) do
      %{
        upstream_url: "wss://#{host}/#{path}?token=secret",
        upstream_host: host,
        status: status,
        inbound_connection_id: connection_id,
        disconnected_at: if(status == "closed", do: DateTime.utc_now())
      }
    end
  end

  @doc """
  Generates a WebSocket session filter map with 0-3 active fields.

  `inbound_connection_id` is drawn from the same pool the rows use, plus one
  uuid that is never assigned. Whole uuids only: the tab validates the field
  and refuses to load on anything else.
  """
  def ws_session_filters_gen do
    gen all(
          fields <-
            uniq_list_of(member_of(ws_session_filter_fields()),
              min_length: 0,
              max_length: 3,
              max_tries: 100
            ),
          values <-
            fixed_map(Map.new(fields, fn field -> {field, ws_session_value_gen(field)} end))
        ) do
      values
    end
  end

  defp ws_session_filter_fields, do: ~w(url status upstream_host inbound_connection_id)

  defp ws_session_value_gen("url") do
    one_of([
      member_of(@ws_paths),
      # The row renders the path only, so a term that occurs solely in the
      # query string must not match — "token" is in every generated url's
      # query string and nowhere else.
      constant("token")
    ])
  end

  defp ws_session_value_gen("status"), do: member_of(~w(all active disconnected))
  defp ws_session_value_gen("upstream_host"), do: member_of(@ws_hosts)

  defp ws_session_value_gen("inbound_connection_id") do
    one_of([
      member_of(Enum.reject(@connection_ids, &is_nil/1)),
      constant(@unused_connection_id)
    ])
  end

  @doc """
  Encodes WebSocket session filters as the monitor's URL query string.
  """
  def encode_ws_session_filters(filters, window \\ nil) do
    # `url` and `status` are the HTTP tab's; this tab reads its own under a
    # `ws_` prefix.
    filters
    |> Enum.map(fn
      {"url", value} -> {"ws_url", value}
      {"status", value} -> {"ws_status", value}
      {key, value} -> {key, value}
    end)
    |> Enum.concat(window_params(window))
    |> URI.encode_query()
  end

  # ---------------------------------------------------------------------------
  # SSL errors tab
  # ---------------------------------------------------------------------------

  @ssl_hosts ~w(api.example.test cdn.example.net auth.example.org)
  @ssl_directions [:upstream, :client_handshake]
  @ssl_error_types [:unknown_ca, :hostname_mismatch, :expired, :handshake_timeout]
  # Words shared with the message filter so a filter can select a subset.
  @ssl_message_words ~w(issuer hostname expired timeout)

  @doc """
  Generates the attributes for one certificate error.
  """
  def certificate_error_gen do
    gen all(
          host <- member_of(@ssl_hosts),
          direction <- member_of(@ssl_directions),
          error_type <- member_of(@ssl_error_types),
          word <- member_of(@ssl_message_words),
          connection_id <- member_of(@connection_ids)
        ) do
      %{
        host: host,
        error_direction: direction,
        error_type: error_type,
        error_message: "certificate problem: #{word}",
        inbound_connection_id: connection_id
      }
    end
  end

  @doc """
  Generates an SSL error filter map with 0-3 active fields.

  Keys are the tab's internal ones (`host`, `message`, `direction`,
  `inbound_connection_id`); `encode_certificate_error_filters/1` renames them
  to the `error_*` params the monitor's URL uses.
  """
  def certificate_error_filters_gen do
    gen all(
          fields <-
            uniq_list_of(member_of(ssl_filter_fields()),
              min_length: 0,
              max_length: 3,
              max_tries: 100
            ),
          values <- fixed_map(Map.new(fields, fn field -> {field, ssl_value_gen(field)} end))
        ) do
      values
    end
  end

  defp ssl_filter_fields, do: ~w(host message direction inbound_connection_id)

  defp ssl_value_gen("host") do
    one_of([
      member_of(@ssl_hosts),
      map({member_of(@ssl_hosts), member_of(@ssl_hosts)}, fn {a, b} ->
        String.upcase(a) <> "|" <> b
      end)
    ])
  end

  defp ssl_value_gen("message"), do: member_of(@ssl_message_words)

  # Only the two the select offers: the query ignores anything else while the
  # predicate compares it exactly, which is a divergence no user can reach.
  defp ssl_value_gen("direction"), do: member_of(~w(upstream client_handshake))

  defp ssl_value_gen("inbound_connection_id") do
    one_of([
      member_of(Enum.reject(@connection_ids, &is_nil/1)),
      constant(@unused_connection_id)
    ])
  end

  @doc """
  Encodes SSL error filters as the monitor's URL query string.

  The tab holds `host`/`message`/`direction` but the URL spells them
  `error_host`/`error_message`/`error_direction`; `inbound_connection_id` is
  shared with the other tabs and keeps its name.
  """
  def encode_certificate_error_filters(filters, window \\ nil) do
    filters
    |> Enum.map(fn
      {"inbound_connection_id", value} -> {"inbound_connection_id", value}
      {key, value} -> {"error_" <> key, value}
    end)
    |> Enum.concat(window_params(window))
    |> URI.encode_query()
  end

  # ---------------------------------------------------------------------------
  # Connections tab (inbound subtab)
  # ---------------------------------------------------------------------------

  @conn_hosts ~w(api.example.test cdn.example.net auth.example.org)
  @conn_types ~w(http https http2 websocket passthrough)
  # Words shared with the close-reason filter.
  @conn_close_reasons ["client closed", "idle timeout", "upstream reset"]
  # {tls_version, key_exchange} as the doors record them: both version
  # spellings, a post-quantum and a classical group, TLS 1.2, a TLS 1.3 row
  # with no group (claims nothing), and no TLS.
  @conn_key_exchanges [
    {"TLS 1.3", "X25519MLKEM768"},
    {"TLSv1.3", "SecP256r1MLKEM768"},
    {"TLS 1.3", "x25519"},
    {"TLSv1.3", "secp384r1"},
    {"TLS 1.2", "secp256r1"},
    {"TLSv1.2", nil},
    {"TLS 1.3", nil},
    {nil, nil}
  ]

  @doc """
  Generates the attributes for one inbound connection.

  Roughly half are closed, since the status and close-reason filters only
  mean anything when both kinds are present.
  """
  def inbound_connection_gen do
    gen all(
          host <- member_of(@conn_hosts),
          type <- member_of(@conn_types),
          closed? <- boolean(),
          close_reason <- member_of(@conn_close_reasons),
          {tls_version, key_exchange} <- member_of(@conn_key_exchanges)
        ) do
      tls = %{tls_version: tls_version, key_exchange: key_exchange}

      if closed? do
        Map.merge(tls, %{
          target_host: host,
          connection_type: type,
          close_reason: close_reason,
          disconnected_at: DateTime.utc_now()
        })
      else
        Map.merge(tls, %{target_host: host, connection_type: type})
      end
    end
  end

  @doc """
  Generates a connections filter map with 0-3 active fields.

  `client_id` is excluded: it needs a real client per value, which
  would make every run insert accounts to filter on. `connection_id` is
  excluded because the filter matches either the row uuid or the numeric
  per-connection id, and resolving that against generated rows would
  reimplement the very branch under test.
  """
  def inbound_connection_filters_gen do
    gen all(
          fields <-
            uniq_list_of(member_of(conn_filter_fields()),
              min_length: 0,
              max_length: 3,
              max_tries: 100
            ),
          values <- fixed_map(Map.new(fields, fn field -> {field, conn_value_gen(field)} end))
        ) do
      values
    end
  end

  defp conn_filter_fields, do: ~w(host connection_type status close_reason key_exchange)

  defp conn_value_gen("host") do
    one_of([
      member_of(@conn_hosts),
      map({member_of(@conn_hosts), member_of(@conn_hosts)}, fn {a, b} ->
        String.upcase(a) <> "|" <> b
      end)
    ])
  end

  # "all_http" is its own bucket in both the query and the predicate.
  defp conn_value_gen("connection_type"), do: member_of(["all_http" | @conn_types])
  defp conn_value_gen("status"), do: member_of(~w(active closed))
  defp conn_value_gen("key_exchange"), do: member_of(~w(post_quantum classical tls12 none))

  defp conn_value_gen("close_reason"),
    do: member_of(["client", "timeout", "reset", "upstream reset"])

  @doc """
  Encodes connections filters as the monitor's URL query string.

  The params are flat and two of them are renamed on the way in:
  `build_initial_filters/2` reads `conn_type` into `"connection_type"` and
  `client` into `"as_client_id"`. The rest keep their names.
  """
  def encode_inbound_connection_filters(filters, window \\ nil) do
    filters
    |> Enum.map(fn
      {"connection_type", value} -> {"conn_type", value}
      {"client_id", value} -> {"client", value}
      {"host", value} -> {"conn_host", value}
      {"status", value} -> {"conn_status", value}
      {key, value} -> {key, value}
    end)
    |> Enum.concat([{"connection_subtab", "inbound"}])
    |> Enum.concat(window_params(window))
    |> URI.encode_query()
  end

  # ---------------------------------------------------------------------------
  # Pipeline executions tab
  # ---------------------------------------------------------------------------

  @pipeline_hosts ~w(orders.example.test billing.example.net)
  @pipeline_paths ~w(v1 v2 invoices orders)
  # Shared with the exchange_id filter so it can select a subset; nil models an
  # execution recorded without an exchange.
  @pipeline_exchange_ids [
    "019ff1b3-d09b-791e-86d1-4f9145fd58b5",
    "019ff1b3-d09b-791e-86d1-4f9145fd58b6",
    nil
  ]

  @doc """
  Generates the attributes for one pipeline execution.

  `pipeline_index` picks one of the test's pipelines; the pipeline-name filter
  matches the pipeline's name, so a test needs more than one.
  """
  def pipeline_execution_gen(pipeline_count) do
    gen all(
          pipeline_index <- integer(0..(pipeline_count - 1)),
          host <- member_of(@pipeline_hosts),
          path <- member_of(@pipeline_paths),
          success <- boolean(),
          exchange_id <- member_of(@pipeline_exchange_ids),
          method <- member_of(~w(GET POST))
        ) do
      %{
        pipeline_index: pipeline_index,
        attrs: %{
          original_url: "https://#{host}/#{path}/resource",
          transformed_url: "https://backend.example.test/#{path}/resource",
          method: method,
          success: success,
          exchange_id: exchange_id,
          error_message: if(not success, do: "upstream refused")
        }
      }
    end
  end

  @doc """
  The pipeline names the pipeline-name filter draws from.
  """
  def pipeline_execution_pipeline_names, do: ~w(order-router billing-router)

  @doc """
  Generates a pipeline-execution filter map with 0-3 active fields.

  `host` and `path` both match `original_url`, in the query and in the
  predicate alike, so they are interchangeable rather than complementary.
  """
  def pipeline_execution_filters_gen do
    gen all(
          fields <-
            uniq_list_of(member_of(pipeline_filter_fields()),
              min_length: 0,
              max_length: 3,
              max_tries: 100
            ),
          values <- fixed_map(Map.new(fields, fn field -> {field, pipeline_value_gen(field)} end))
        ) do
      values
    end
  end

  defp pipeline_filter_fields, do: ~w(pipeline_name host path status exchange_id)

  defp pipeline_value_gen("pipeline_name"), do: member_of(pipeline_execution_pipeline_names())
  defp pipeline_value_gen("host"), do: member_of(@pipeline_hosts)
  defp pipeline_value_gen("path"), do: member_of(@pipeline_paths)
  defp pipeline_value_gen("status"), do: member_of(~w(all success failure))

  defp pipeline_value_gen("exchange_id") do
    one_of([
      member_of(Enum.reject(@pipeline_exchange_ids, &is_nil/1)),
      constant(@unused_connection_id)
    ])
  end

  @doc """
  Encodes pipeline-execution filters as the pipelines page's query string.
  """
  def encode_pipeline_execution_filters(filters) do
    # `exec_filters_from_params/1` reads them under a `pipelines_` prefix, so the
    # executions tab's params cannot collide with the pipelines list's own.
    filters
    |> Enum.map(fn {key, value} -> {"pipelines_" <> key, value} end)
    |> Enum.concat([{"pipelines_tab", "executions"}])
    |> URI.encode_query()
  end

  # Mixed case on purpose: the test-name filter is a substring match, and the
  # query and the live predicate each decide case sensitivity on their own.
  @test_names ["Orders Mock", "orders spy", "Billing Probe"]

  @doc """
  The names of the tests a test-executions oracle creates executions against.
  """
  def test_execution_test_names, do: @test_names

  @doc """
  Generates one test execution: which of the tests it belongs to, and the two
  enumerated fields the tab filters on.

  `execution_type` is drawn independently of the test's own type. The row
  carries it as recorded, and the filter reads the row.
  """
  def test_execution_gen(test_count) do
    gen all(
          test_index <- integer(0..(test_count - 1)),
          result <- member_of([:success, :failure, :error, :timeout]),
          type <- member_of([:mock, :spy, :probe])
        ) do
      %{test_index: test_index, attrs: %{execution_result: result, execution_type: type}}
    end
  end

  @doc """
  Generates a test-executions filter map with 0-3 active fields.

  The name values differ from the stored names only by case in two of five
  draws, and `zzz` matches nothing.
  """
  def test_execution_filters_gen do
    gen all(
          # The whole vocabulary fits in `max_length`, so the last field is a
          # one-in-three draw; the default 10 tries fail ~2% of fills.
          fields <-
            uniq_list_of(member_of(~w(result type test_name)), max_length: 3, max_tries: 100),
          values <-
            fixed_map(Map.new(fields, fn field -> {field, test_execution_value_gen(field)} end))
        ) do
      values
    end
  end

  defp test_execution_value_gen("result"),
    do: member_of(~w(all success failure error timeout))

  defp test_execution_value_gen("type"), do: member_of(~w(all mock spy probe))

  defp test_execution_value_gen("test_name"),
    do: member_of(~w(Orders orders Billing billing spy zzz))

  @doc """
  Encodes test-executions filters as the tests page's query string.
  """
  def encode_test_execution_filters(filters) do
    # `ExecutionsTab.apply_url_params/2` reads these names, not the form's.
    names = %{
      "result" => "tests_result",
      "type" => "tests_exec_type",
      "test_name" => "tests_exec_name"
    }

    filters
    |> Enum.map(fn {key, value} -> {Map.fetch!(names, key), value} end)
    |> Enum.concat([{"tests_tab", "executions"}])
    |> URI.encode_query()
  end

  # A load run with no protocol is an orchestrator wrapper: listed only while
  # pending. nil is in the vocabulary so that rule is exercised.
  @load_protocols ["http", "https", nil]
  @suites ~w(h2spec-reverse autobahn-server)
  @target_names ["alpha", nil]

  @doc """
  Generates one Observatory run: its type, the fields the filters read, and
  the status it ends in. The oracle walks it there through the same
  create/start/complete actions and broadcasts the worker uses.
  """
  def observatory_run_gen do
    gen all(
          type <- member_of([:load, :system, :conformance]),
          load_protocol <- member_of(@load_protocols),
          suite <- member_of(@suites),
          payload <- member_of(~w(small large)),
          target <- member_of(@target_names),
          final_status <- member_of([:pending, :running, :passed, :failed, :error])
        ) do
      protocol =
        case type do
          :load -> load_protocol
          :conformance -> suite
          :system -> nil
        end

      %{
        attrs: %{
          type: type,
          protocol: protocol,
          payload: if(type == :load, do: payload),
          config: if(target, do: %{"target_snapshot" => %{"name" => target}}, else: %{}),
          trigger: :manual,
          git_sha: "abc1234",
          git_branch: "main"
        },
        final_status: final_status
      }
    end
  end

  @doc """
  Generates an Observatory tab and a filter map with 0-3 active fields.

  Two `run_id` values are placeholders the oracle resolves at run time:
  `:shared_prefix` is the timestamp prefix every UUIDv7 minted in the same
  minute carries, and `:shared_prefix_upcased` is the same in capitals (the
  query matches it case-insensitively). The other two match nothing: a prefix
  and a whole id.
  """
  def observatory_filters_gen do
    gen all(
          tab <- member_of(~w(load system conformance)),
          fields <-
            uniq_list_of(member_of(~w(status payload protocol suite target run_id)),
              max_length: 3
            ),
          values <-
            fixed_map(Map.new(fields, fn field -> {field, observatory_value_gen(field)} end))
        ) do
      {tab, values}
    end
  end

  defp observatory_value_gen("status"), do: member_of(~w(passed failed error running pending))
  defp observatory_value_gen("payload"), do: member_of(~w(small large))
  defp observatory_value_gen("protocol"), do: member_of(~w(http https))
  defp observatory_value_gen("suite"), do: member_of(@suites)
  defp observatory_value_gen("target"), do: member_of(["alpha", "__none__"])

  defp observatory_value_gen("run_id") do
    member_of([:shared_prefix, :shared_prefix_upcased, "ffff", @unused_connection_id])
  end

  @doc """
  Encodes an Observatory tab and filters as the page's query string.
  """
  def encode_observatory_filters(tab, filters) do
    filters
    |> Enum.map(fn {key, value} -> {"filter_" <> key, value} end)
    |> Enum.concat([{"tab", tab}])
    |> URI.encode_query()
  end

  @doc """
  The `{from_id, to_id}` UUIDv7 bounds a `window` puts on the query.

  `nil` for an unbounded window: the default relative lookback always
  contains rows a test just inserted, so it admits everything either way.
  """
  def id_bounds(nil), do: nil

  def id_bounds({from, to}) do
    {from && UUIDv7.from_datetime(from), to && UUIDv7.upper_bound(to)}
  end
end
