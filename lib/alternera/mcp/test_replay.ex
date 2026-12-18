defmodule Alternera.Mcp.TestReplay do
  @max 200

  @moduledoc """
  A change set of mocks and spies (`Mcp.TestChangeSet`) replayed on recent
  recorded exchanges (`replay_test_changes`): which test each exchange's
  request would reach, with the tests as they are and as the change leaves
  them, and the exchanges where that differs.

  The exchanges are the tenant's newest (`exchanges`, at most #{@max}) in
  the last `hours`, optionally only those whose URL's host (and port)
  contains `host`, read as the caller; the path and query are not
  compared, so the count tells nothing about them. Each request is
  matched as the matcher matches it (`TestMatcher.matches?/2`: the host
  pattern, then every enabled condition row, variables substituted): the
  first enabled mock in priority order, else the first enabled spy. A
  request's test-id header is not followed, and neither a body nor the
  signed-in client's groups and scopes are read, nor the connection's key
  exchange: a change whose rows compare a request body, a client, a client
  group, a client scope or a key exchange is refused.

  Only what differs is reported, and by name: the exchange's id, the test
  it reached before and after, and for the same mock the answer fields the
  change alters (status, which response headers, whether the body, script
  or delay differ). No recorded value is returned. A caller who reads the
  tenant's traffic masked (`MaskingAccess`) cannot replay a change whose
  rows compare a header or query value the tenant masks, or a URL's query
  string: whether such a row matches would tell them the value. An
  enabled test the change leaves alone but whose rows replay cannot
  evaluate so is left out of both sides and named under `left_out_tests`.
  """

  require Ash.Query
  require Logger

  alias Alternera.Mcp.ErrorLog
  alias Alternera.Partition.UUIDv7
  alias Alternera.Proxy.HttpExchange
  alias Alternera.Testing.Explore
  alias Alternera.Testing.TestDocument
  alias Alternera.Testing.TestMasking
  alias Alternera.Testing.TestMatcher

  @answer_fields ~w(status_code response_headers response_text_body response_binary_body
                    response_script response_delay_ms response_content_type)a

  @doc "The most exchanges one replay reads."
  @spec max_exchanges() :: pos_integer()
  def max_exchanges, do: @max

  @doc """
  `entries` replayed on the newest `count` exchanges of the last `hours`
  (`host`: only URLs containing it). `{:ok, result}` or `{:error, message}`.
  """
  @spec compare([map()], map(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def compare(entries, context, opts) do
    count = opts |> Keyword.get(:count, 50) |> max(1) |> min(@max)
    hours = opts |> Keyword.get(:hours, 24) |> max(1) |> min(24 * 7)
    scope = Explore.scope(Map.get(context, :actor), to_string(context.tenant))
    changed = Enum.filter(entries, & &1.changed)

    with :ok <- host_filter(Keyword.get(opts, :host)),
         :ok <- readable(changed, scope),
         {:ok, stored} <- Explore.read_tests(to_string(context.tenant), Map.get(context, :actor)),
         {:ok, exchanges} <- exchanges(context, count, hours, Keyword.get(opts, :host)) do
      {tests, left_out} = leave_out_unreadable(stored, changed, scope)
      before = candidates(tests)
      later = candidates(apply_entries(tests, changed, to_string(context.tenant)))
      old_by_id = Map.new(tests, &{to_string(&1.id), &1})
      new_by_id = Map.new(later, &{to_string(&1.id), &1})

      replayed = Enum.map(exchanges, &replay_one(&1, before, later, old_by_id, new_by_id))
      differ = for {:differ, row, _broken} <- replayed, do: row
      skipped = for {:skipped, id} <- replayed, do: id

      broken =
        for {_kind, _row, broken} <- replayed, {id, error} <- broken, reduce: %{} do
          acc -> Map.put_new(acc, id, error)
        end

      log_unevaluable(broken)
      read = length(exchanges) - length(skipped)

      {:ok,
       %{replayed: read, same: read - length(differ), differ: differ}
       |> put_unless_empty(:skipped_exchanges, skipped)
       |> put_unless_empty(:left_out_tests, left_out)
       |> put_unless_empty(
         :unevaluable_tests,
         unevaluable(Map.keys(broken), old_by_id, new_by_id)
       )
       |> none(exchanges, hours)}
    end
  end

  # One exchange: `{:differ, row, broken}`, `{:same, nil, broken}` (broken:
  # the ids of tests that raised on it), or `{:skipped, id}` when its
  # recorded URL cannot be read back as a request.
  defp replay_one(exchange, before, later, old_by_id, new_by_id) do
    case request(exchange) do
      {:ok, request} ->
        {old, broken_before} = winner(before, request)
        {new, broken_after} = winner(later, request)
        broken = broken_before ++ broken_after

        case differences(old, new, old_by_id, new_by_id) do
          [] ->
            {:same, nil, broken}

          found ->
            row = %{
              exchange_id: to_string(exchange.id),
              before: label(old),
              after: label(new),
              differences: found
            }

            {:differ, row, broken}
        end

      :error ->
        {:skipped, to_string(exchange.id)}
    end
  end

  defp log_unevaluable(broken) do
    for {id, error} <- broken do
      Logger.warning("replay_test_changes: test #{id} could not be evaluated: #{inspect(error)}")
    end
  end

  defp unevaluable(ids, old_by_id, new_by_id) do
    for id <- ids, test = Map.get(new_by_id, id) || Map.get(old_by_id, id), test != nil do
      %{test: Explore.label(test), test_id: id}
    end
  end

  defp put_unless_empty(map, _key, []), do: map
  defp put_unless_empty(map, key, value), do: Map.put(map, key, value)

  defp none(result, [], hours),
    do: Map.put(result, :note, "No recorded exchange in the last #{hours} hours to replay")

  defp none(result, _exchanges, _hours), do: result

  # ── what may be replayed ──────────────────────────────────────────────

  # The enabled tests the change leaves alone but replay cannot evaluate
  # faithfully (a body, a signed-in client, or for a masked reader a masked
  # key or a query string) are left out of both sides, so they neither win
  # in the wrong place nor tell a masked reader whether their row matched,
  # and named under `left_out_tests`. The changed tests were checked by
  # `readable/2`, which refuses the change instead.
  defp leave_out_unreadable(tests, changed, scope) do
    changed_ids = MapSet.new(changed, & &1.id)

    reasons =
      for test <- tests,
          test.enabled == true,
          not MapSet.member?(changed_ids, to_string(test.id)),
          reason = test_unreadable(test, scope),
          reason != nil,
          into: %{},
          do: {to_string(test.id), reason}

    kept = Enum.reject(tests, &Map.has_key?(reasons, to_string(&1.id)))

    left_out =
      for test <- tests, reason = reasons[to_string(test.id)], reason != nil do
        %{test: Explore.label(test), test_id: to_string(test.id), reason: reason}
      end

    {kept, left_out}
  end

  defp test_unreadable(test, scope) do
    test
    |> TestDocument.from_stored()
    |> Map.get("conditions", [])
    |> List.wrap()
    |> Enum.find_value(&(is_map(&1) && unreadable(&1, scope)))
  end

  defp readable(entries, scope) do
    rows =
      for entry <- entries,
          doc <- [entry.doc, entry.stored && TestDocument.from_stored(entry.stored)],
          doc != nil,
          row <- doc["conditions"] || [],
          is_map(row),
          reason = unreadable(row, scope),
          reason != nil,
          uniq: true,
          do: "#{label_of(entry)}: #{reason}"

    case rows do
      [] -> :ok
      rows -> {:error, "This change cannot be replayed:\n" <> Enum.join(rows, "\n")}
    end
  end

  defp label_of(%{stored: nil} = entry), do: entry[:name] || entry.id
  defp label_of(entry), do: Explore.label(entry.stored)

  defp unreadable(%{"type" => "request_body" <> _rest = type}, _scope),
    do: "a #{type} row compares the request body, which replay does not read"

  defp unreadable(%{"type" => type}, _scope)
       when type in ["client", "client_group", "client_scope"],
       do: "a #{type} row compares who signed in, which a recorded exchange does not keep"

  defp unreadable(%{"type" => "key_exchange"}, _scope),
    do: "a key_exchange row compares the connection's key exchange, which replay does not read"

  defp unreadable(_row, :unmasked), do: nil

  defp unreadable(%{"type" => type} = row, scope) do
    kind = TestMasking.keyed_kind(type)
    name = kind && Explore.field_of(row, kind)

    cond do
      kind && is_binary(name) && TestMasking.masked_key?(kind, name, scope) ->
        "a #{type} row compares #{name}, whose value you read masked"

      reads_query?(type, row) ->
        "a #{type} row compares a query string, which you read masked"

      true ->
        nil
    end
  end

  defp unreadable(_row, _scope), do: nil

  # Whether a row's comparison can reach the query string. The matcher
  # builds a url row's actual value with the query (except under
  # `equals_without_query`), so only an equals or starts_with whose pattern
  # stops before any `?` is blind to its content; a contains, ends_with or
  # regex is not, `?` or no `?`. Such an equals still matches only a URL
  # without a query, so it tells a masked reader that a query exists, never
  # what it holds. A path row sees the query only under
  # `equals_with_query`.
  defp reads_query?("url", row) do
    pattern = to_string(row["pattern"] || row["value"])

    case row["operator"] || "equals" do
      "equals_without_query" -> false
      operator when operator in ["equals", "starts_with"] -> String.contains?(pattern, "?")
      _other -> true
    end
  end

  defp reads_query?("path", row) do
    row["operator"] == "equals_with_query" and
      String.contains?(to_string(row["pattern"] || row["value"]), "?")
  end

  defp reads_query?(_type, _row), do: false

  # ── the tests before and after ────────────────────────────────────────

  # The tests as the change leaves them: updates laid over the stored test,
  # creations added, deletions left out.
  defp apply_entries(tests, entries, tenant) do
    by_id = Map.new(entries, &{&1.id, &1})
    deleted = for %{op: :delete, id: id} <- entries, into: MapSet.new(), do: id

    kept =
      for test <- tests, not MapSet.member?(deleted, to_string(test.id)) do
        case Map.get(by_id, to_string(test.id)) do
          %{op: :update, doc: doc} -> Map.merge(test, TestDocument.to_stored(doc))
          _other -> test
        end
      end

    created =
      for %{op: :create, id: id, doc: doc} <- entries do
        doc
        |> TestDocument.to_stored()
        |> Map.merge(%{
          id: id,
          tenant_id: tenant,
          type: type_of(doc["type"]),
          inserted_at: DateTime.utc_now()
        })
      end

    kept ++ created
  end

  # Enabled mocks, then enabled spies, each in the matcher's order.
  defp candidates(tests) do
    enabled = Enum.filter(tests, &(&1.enabled == true))
    sorted = Enum.sort_by(enabled, &{&1.priority || 100, order(&1.inserted_at)})
    Enum.filter(sorted, &(type(&1) == :mock)) ++ Enum.filter(sorted, &(type(&1) == :spy))
  end

  defp type(test), do: type_of(test.type)

  # `TestChangeSet` refuses any type but mock or spy before a replay, and a
  # stored test's type is already an atom.
  defp type_of(type) when type in [:mock, "mock"], do: :mock
  defp type_of(type) when type in [:spy, "spy"], do: :spy
  defp order(%DateTime{} = at), do: DateTime.to_unix(at, :microsecond)
  defp order(_none), do: 0

  # The first test that matches, and the ids of the tests before it that
  # raised: a broken test is logged, skipped like a non-match, and named in
  # the result's `unevaluable_tests` so it is not mistaken for no match.
  defp winner(tests, request) do
    Enum.reduce_while(tests, {nil, []}, fn test, {nil, broken} ->
      case matches?(test, request) do
        true -> {:halt, {test, broken}}
        false -> {:cont, {nil, broken}}
        {:error, error} -> {:cont, {nil, [{to_string(test.id), error} | broken]}}
      end
    end)
  end

  # Logged once per test per replay (`log_unevaluable/1`), not once per
  # exchange: a test that raises on every request would otherwise log 200
  # lines.
  defp matches?(test, request) do
    TestMatcher.matches?(test, request) == true
  rescue
    error -> {:error, error}
  end

  defp label(nil), do: nil

  defp label(test),
    do: %{test: Explore.label(test), test_id: to_string(test.id), type: to_string(test.type)}

  defp differences(nil, nil, _old, _new), do: []

  defp differences(old, new, old_by_id, new_by_id) do
    if id(old) != id(new) do
      ["reaches #{name(new)} instead of #{name(old)}"]
    else
      answer(Map.get(old_by_id, id(old)), Map.get(new_by_id, id(new)))
    end
  end

  defp id(nil), do: nil
  defp id(test), do: to_string(test.id)

  defp name(nil), do: "no test"
  defp name(test), do: "#{test.type} #{Explore.label(test)}"

  # The same mock: which of its answer's fields the change alters, by name.
  defp answer(%{type: :mock} = old, %{} = new) do
    for field <- @answer_fields, Map.get(old, field) != Map.get(new, field) do
      case field do
        :status_code ->
          "status #{old.status_code} → #{new.status_code}"

        :response_headers ->
          "response headers differ: " <> Enum.join(header_names(old, new), ", ")

        field ->
          "#{field} differs"
      end
    end
  end

  defp answer(_old, _new), do: []

  defp header_names(old, new) do
    {a, b} = {flat(old.response_headers), flat(new.response_headers)}

    for name <- Enum.uniq(Map.keys(a) ++ Map.keys(b)),
        Map.get(a, name) != Map.get(b, name),
        do: name
  end

  defp flat(headers) when is_map(headers),
    do: Map.new(headers, fn {name, value} -> {String.downcase(to_string(name)), value} end)

  defp flat(_headers), do: %{}

  # ── the exchanges ─────────────────────────────────────────────────────

  defp exchanges(context, count, hours, host) do
    floor = DateTime.utc_now() |> DateTime.add(-hours, :hour) |> UUIDv7.from_datetime()

    HttpExchange
    |> Ash.Query.filter(id >= ^floor)
    |> by_host(host)
    |> Ash.Query.sort(id: :desc)
    |> Ash.Query.select([:id, :method, :url, :request_headers, :client_ip])
    |> Ash.Query.limit(count)
    |> Ash.read(actor: Map.get(context, :actor), tenant: to_string(context.tenant))
    |> case do
      {:ok, exchanges} ->
        {:ok, exchanges}

      {:error, error} ->
        ErrorLog.log("read the exchanges to replay test changes on", error)
        {:error, "The recorded exchanges could not be read"}
    end
  end

  defp by_host(query, blank) when blank in [nil, ""], do: query

  # Only the URL's host and port (after `://` and any `user:pass@`, up to
  # the first `/`, `?` or `#`) are compared, so the filter's count cannot
  # probe credentials, a path or a masked query value.
  defp by_host(query, host) do
    pattern = "%" <> String.replace(host, ~w(\\ % _), &("\\" <> &1)) <> "%"

    # The regex goes in as a parameter: a `?` in the fragment's text is
    # read as a placeholder.
    authority = "^[^:/?#]+://(?:[^/?#@]*@)?([^/?#]*)"

    Ash.Query.filter(
      query,
      fragment("substring(? from ?) ILIKE ?", url, ^authority, ^pattern)
    )
  end

  defp host_filter(blank) when blank in [nil, ""], do: :ok

  defp host_filter(host) do
    if String.match?(host, ~r{[/?#@\s]}),
      do: {:error, "host is a host name (and port), not a URL: leave out /, ?, # and @"},
      else: :ok
  end

  defp request(exchange) do
    {:ok, build_request(exchange)}
  rescue
    error ->
      Logger.warning(
        "replay_test_changes: exchange #{exchange.id} could not be read as a request: " <>
          inspect(error)
      )

      :error
  end

  defp build_request(exchange) do
    uri = URI.parse(exchange.url || "")
    query = uri.query

    %{
      method: exchange.method || "",
      url: exchange.url,
      path: uri.path || "/",
      host: uri.host || "",
      scheme: uri.scheme || "http",
      protocol: uri.scheme || "http",
      port: uri.port,
      headers: exchange.request_headers || %{},
      query_string: query,
      query_params: if(query, do: URI.decode_query(query), else: %{}),
      body: "",
      client_ip: exchange.client_ip || ""
    }
  end
end
