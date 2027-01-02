defmodule Alternera.Testing.TestMatcher do
  @moduledoc """
  Pattern matching logic for tests.
  Handles both header-based and condition-based matching.
  Reuses patterns from Pipelines.Matcher for consistency.

  Supports variable substitution in condition values using `{{VARIABLE}}` syntax.
  Variables are loaded from the test's configured environment (if any) plus global variables.

  ## Compiled Tests

  When compiled tests are enabled for a tenant, this module matches with the
  compiled BEAM module (`TestsRuntime.execute_match/3`), and the compiled
  module's answer is final: a compiled no-match is a no-match, never a second
  try through the interpreter. Interpreted matching runs only when there is no
  compiled module to ask — compiled tests disabled, no active version, a
  client pinned to version 0 or to a version that no longer exists — or when the
  compiled module raised, exited or threw. When only the mock side lacks a
  module and the compiled spy matches, `execute_match/3` asks
  `find_first_interpreted_mock/2`, and a mock it finds is served instead.

  ## Mocks and spies

  A mock answers a request whenever one matches, whatever the priorities;
  a spy is the match only for a request no mock answers. Priority orders
  the mocks among themselves and the spies among themselves. A spy that
  watches an answer a mock or a pipeline gave is looked up on its own
  (`find_matching_spy/3`).

  ## A request that carries credentials

  No test matches a request the proxy marked as carrying credentials
  (`ExecutionRedaction.carries_credentials?/1`: an auth profile's token
  fetch, a sign-in's introspection, an Authorize step's fetch). Such a
  request holds a client secret, a password or a refresh token that no
  member is shown, and whoever writes tests (a developer, below the
  tenant admin who keeps those credentials) would otherwise read it back:
  through a mock's response script, which gets the request, or through
  the verdicts of conditions and assertions that compare it, one guess at
  a time. `find_matching_test_with_mode/3`, `find_matching_spy/3` and
  `find_switched_mock/3` answer `{:error, :no_match}` for it, so it goes
  to its upstream untouched.

  ## Hosts

  A test's `host_pattern` (`Alternera.HostPattern`, `nil` = any host)
  is checked before its conditions. The enabled-test cache keeps, next to
  the list, a `HostPattern.Index` of the tests by host: each test filed
  under its `host_pattern`, or — for a test without one, written before the
  column existed or by an API client — under the host its `host` or `url`
  condition pins it to (`TestHost.index_pattern/1`, the backfill's rule),
  else under any host. Interpreted matching asks `Index.any_for?/2` first:
  a host no test can match is answered without reading the list.

  The per-host no-match cache is written only for a tenant whose index has
  pattern-tier (or any-host) entries, the only case where answering the host
  question scans regexes; for exact and `*.suffix` hosts the index is two
  map lookups and a cache entry per host would only grow.
  """

  require Logger
  alias Alternera.HostPattern
  alias Alternera.HostPattern.Index
  alias Alternera.HttpUtils
  alias Alternera.KeptReads
  alias Alternera.Matching
  alias Alternera.Proxy.Interceptors.TestHook
  alias Alternera.SingleFlight
  alias Alternera.Testing.Simulator

  alias Alternera.Testing.{
    ConditionEvaluator,
    TestHost,
    TestsRuntime,
    TestsStorage,
    VariableSubstitutor
  }

  # Header names for test identification (normalized to uppercase for comparison)
  @test_header "ALTERNERA-TEST-ID"
  @test_create_header "ALTERNERA-TEST-CREATE"
  @test_update_header "ALTERNERA-TEST-UPDATE"
  @test_delete_header "ALTERNERA-TEST-DELETE"
  @test_labels_header "ALTERNERA-TEST-LABELS"
  @test_create_include_url_header "ALTERNERA-TEST-CREATE-INCLUDE-URL"
  @test_create_exclude_url_header "ALTERNERA-TEST-CREATE-EXCLUDE-URL"
  @test_spy_url_header "ALTERNERA-TEST-SPY-URL"
  @test_mock_url_header "ALTERNERA-TEST-MOCK-URL"
  @test_spy_seq_header "ALTERNERA-TEST-SPY-SEQ"
  @test_create_max_depth_header "ALTERNERA-TEST-CREATE-MAX-DEPTH"
  @test_delay_header "ALTERNERA-TEST-DELAY"
  @test_assert_request_body_header "ALTERNERA-TEST-ASSERT-REQUEST-BODY"
  @test_assert_request_body_skip_header "ALTERNERA-TEST-ASSERT-REQUEST-BODY-SKIP"

  # Headers that are control actions, not labels
  @control_headers MapSet.new([
                     "ALTERNERA-TEST-CREATE",
                     "ALTERNERA-TEST-UPDATE",
                     "ALTERNERA-TEST-DELETE",
                     "ALTERNERA-TEST-ID",
                     "ALTERNERA-TEST-CREATE-INCLUDE-URL",
                     "ALTERNERA-TEST-CREATE-EXCLUDE-URL",
                     "ALTERNERA-TEST-SPY-URL",
                     "ALTERNERA-TEST-MOCK-URL",
                     "ALTERNERA-TEST-SPY-SEQ",
                     "ALTERNERA-TEST-CREATE-MAX-DEPTH",
                     # Consumed by the instrumenting policy (count scoping), which
                     # forwards every alternera-test-* header to in-scope
                     # backend calls — so the proxy sees it too. Never a label.
                     "ALTERNERA-TEST-EXCLUDE-PATH",
                     "ALTERNERA-TEST-LABELS",
                     "ALTERNERA-TEST-SEQ",
                     "ALTERNERA-TEST-DELAY",
                     "ALTERNERA-TEST-ASSERT-REQUEST-BODY",
                     "ALTERNERA-TEST-ASSERT-REQUEST-BODY-SKIP"
                   ])

  @doc """
  The header names the proxy treats as control actions rather than labels.

  Public so the settings page's header reference can be checked against the
  real list — a header that ships undocumented is a header nobody finds.
  """
  @spec control_headers() :: [String.t()]
  def control_headers, do: MapSet.to_list(@control_headers)

  # ETS table for host no-match cache
  @no_match_cache :test_no_match_cache

  # ETS table for the enabled-test cache: {tenant_id, tests, host_index}. The
  # index is its own tuple element so a request that only asks the host
  # question copies the index out of ETS (`:ets.lookup_element/4`), not every
  # test with its bodies.
  @test_list_cache :test_list_cache

  @doc """
  Initializes the host no-match cache.
  Should be called on application startup.
  """
  def init_no_match_cache do
    case :ets.info(@no_match_cache) do
      :undefined ->
        :ets.new(@no_match_cache, [:set, :public, :named_table, read_concurrency: true])
        :ok

      _ ->
        :ok
    end

    case :ets.info(@test_list_cache) do
      :undefined ->
        :ets.new(@test_list_cache, [:set, :public, :named_table, read_concurrency: true])
        :ok

      _ ->
        :ok
    end
  end

  @doc """
  Invalidates every matcher cache for a tenant, in the only safe order.

  Three things live in ETS per tenant and all three must move together:

    * a **generation counter** — bumped FIRST, so a loader whose DB read began
      before this call (and would otherwise re-insert the pre-commit list a
      moment later) sees a changed generation and declines to cache;
    * the cached **enabled test list** and its host index — the source, one
      row, so they move together;
    * the **host no-match cache** — DERIVED from the list, so it is deleted
      after the list, never before: deleting it first opens a gap in which a
      request re-derives a stale no-match entry from the still-cached list,
      and that entry survives the list delete.

  `invalidate_test_list_cache/1` and `invalidate_host_no_match_cache/1` both
  route here, so no call site can get the order wrong.

  Tolerates a non-binary tenant id — a destroy hook must not crash because
  `tenant_id` was not selected back onto the record — but LOUDLY: silently
  doing nothing here is how the proxy came to serve disabled mocks for a whole
  working session.
  """
  def invalidate_for_tenant(tenant_id) when is_binary(tenant_id) do
    ensure_test_list_cache()
    _ = bump_generation(tenant_id)

    :ets.delete(@test_list_cache, tenant_id)
    :ets.delete(@test_list_cache, {:switched, tenant_id})

    case :ets.info(@no_match_cache) do
      :undefined ->
        :ok

      _ ->
        # Every entry for this tenant (cache key is {tenant_id, host, version})
        :ets.select_delete(@no_match_cache, [
          {{{:"$1", :_, :_}, :_}, [{:==, :"$1", tenant_id}], [true]}
        ])

        :ok
    end
  end

  def invalidate_for_tenant(other) do
    Logger.warning(
      "[TestMatcher] caches NOT invalidated: expected a tenant id, got #{inspect(other)} — " <>
        "the write hook could not determine the tenant; the matcher may serve stale tests"
    )

    :ok
  end

  @doc "See `invalidate_for_tenant/1`; kept for its many call sites."
  def invalidate_host_no_match_cache(tenant_id), do: invalidate_for_tenant(tenant_id)

  @doc "See `invalidate_for_tenant/1`; kept for its many call sites."
  def invalidate_test_list_cache(tenant_id), do: invalidate_for_tenant(tenant_id)

  # The generation counter shares the test-list table under a tuple key so it
  # exists exactly when the cache does. A missing row reads as 0.
  @doc false
  def current_generation(tenant_id) do
    case :ets.info(@test_list_cache) do
      :undefined ->
        0

      _ ->
        case :ets.lookup(@test_list_cache, {:gen, tenant_id}) do
          [{_, gen}] -> gen
          [] -> 0
        end
    end
  end

  defp bump_generation(tenant_id) do
    :ets.update_counter(@test_list_cache, {:gen, tenant_id}, 1, {{:gen, tenant_id}, 0})
  end

  # Store only if nothing invalidated the tenant since `gen` was read. The
  # caller still gets its freshly-read list either way — it is correct for the
  # request in hand; it just must not become the cache when it may be stale.
  @doc false
  # Takes the `{tests, host_index}` pair `fetch_test_list/1` reads, or a
  # bare list, whose index is built here.
  def store_test_list_if_current(tenant_id, gen, entry) do
    if current_generation(tenant_id) == gen do
      {tests, host_index} =
        if is_list(entry), do: {entry, build_host_index(entry)}, else: entry

      :ets.insert(@test_list_cache, {tenant_id, tests, host_index})
      :ok
    else
      :stale
    end
  end

  @doc """
  The host index over `tests`: each test (its id) filed under its
  `host_pattern`, else the pattern its conditions pin it to, else any host
  (see the moduledoc).
  """
  @spec build_host_index([map()]) :: Index.t()
  def build_host_index(tests) do
    tests
    |> Enum.map(fn test -> {TestHost.index_pattern(test), Map.get(test, :id)} end)
    |> Index.build()
  end

  @doc """
  Whether `host_pattern` (a test's column; `nil` = any host) admits the
  request's host and port. The request host is read as the conditions read
  it (`HttpUtils.get_host_from_request/1`), the port from `:port`, else the
  URL or scheme.

  Compiled test modules call it from a clause body when the head could not
  prove the pattern. Stored modules call it by name: do not rename it or
  change its arguments.
  """
  @spec host_pattern_matches?(String.t() | nil, map()) :: boolean()
  def host_pattern_matches?(nil, _request), do: true

  def host_pattern_matches?(host_pattern, request) do
    port = request[:port] || HttpUtils.extract_port_from_request(request)
    HostPattern.match?(host_pattern, HttpUtils.get_host_from_request(request), port)
  end

  # Check if host is cached as "no tests match"
  # effective_version is included in the key so users with different version overrides
  # don't share cache entries
  defp check_host_no_match_cache(tenant_id, host, effective_version) when is_binary(host) do
    case :ets.info(@no_match_cache) do
      :undefined ->
        :not_cached

      _ ->
        cache_key = {tenant_id, host, effective_version}

        case :ets.lookup(@no_match_cache, cache_key) do
          [{^cache_key, true}] -> :no_match
          [] -> :not_cached
        end
    end
  end

  defp check_host_no_match_cache(_tenant_id, _host, _effective_version), do: :not_cached

  # Cache that a host has no matching tests — unless the tenant was
  # invalidated while this request was deriving the verdict, in which case
  # the verdict may describe a list that no longer exists.
  defp cache_host_no_match(tenant_id, host, effective_version, gen) when is_binary(host) do
    case :ets.info(@no_match_cache) do
      :undefined ->
        :ok

      _ ->
        if current_generation(tenant_id) == gen and claim_no_match_slot(tenant_id) do
          :ets.insert(@no_match_cache, {{tenant_id, host, effective_version}, true})
        end

        :ok
    end
  end

  defp cache_host_no_match(_tenant_id, _host, _effective_version, _gen), do: :ok

  # The entries are keyed by the host the client asked for, so without a
  # bound a client sending a new host name per request grew the table until
  # the tenant's next test write. A tenant keeps at most @max_no_match_hosts
  # of them, as `Pipelines.Evaluator` bounds its host verdicts; past that the
  # answer is still computed and right, it is just not written down. The
  # count sits under `{tenant_id, :count, :count}`, the shape of the entries'
  # keys, so the `select_delete` in `invalidate_for_tenant/1` resets it.
  @max_no_match_hosts 10_000

  @doc false
  def max_no_match_hosts, do: @max_no_match_hosts

  defp claim_no_match_slot(tenant_id) do
    key = {tenant_id, :count, :count}

    # A read first: past the bound a new host would otherwise still take the
    # table's write lock to count itself.
    case :ets.lookup(@no_match_cache, key) do
      [{^key, count}] when count >= @max_no_match_hosts -> false
      _under -> :ets.update_counter(@no_match_cache, key, {2, 1}, {key, 0}) <= @max_no_match_hosts
    end
  end

  # Ensure the test list cache ETS table exists (lazy creation for hot-reload)
  defp ensure_test_list_cache do
    case :ets.info(@test_list_cache) do
      :undefined ->
        try do
          :ets.new(@test_list_cache, [:set, :public, :named_table, read_concurrency: true])
        rescue
          ArgumentError -> :ok
        end

      _ ->
        :ok
    end
  end

  @doc """
  Reads the tenant's enabled tests and their compilation status into the caches
  unless they are there. A failure is logged.
  """
  @spec warm(String.t()) :: :ok
  def warm(tenant_id) do
    TestsStorage.compiled_enabled?(tenant_id)
    load_test_list(tenant_id)
    :ok
  rescue
    error ->
      Logger.error(
        "[TestMatcher] Could not read the tests of tenant #{tenant_id} ahead: #{inspect(error)}"
      )

      :ok
  end

  # The tenant's host index, loading the list first when it is not cached.
  # Only the index is copied out of ETS.
  defp load_host_index(tenant_id) do
    ensure_test_list_cache()

    case cached_host_index(tenant_id) do
      nil -> tenant_id |> load_test_list() |> elem(1)
      index -> index
    end
  end

  defp cached_host_index(tenant_id) do
    :ets.lookup_element(@test_list_cache, tenant_id, 3, nil)
  rescue
    # A row of another shape (a hot reload over the old `{tenant, tests}`).
    ArgumentError -> nil
  end

  @doc """
  Whether no enabled mock or spy of the tenant exists for a client's request
  to match: its cached test list is empty and it runs no compiled version.

  Read from the row `load_host_index/1` reads, which every write of a test
  deletes (`invalidate_for_tenant/1`), and from the cached active versions,
  so a test made a moment ago is asked for by the next request. False when
  that is not known: a list that is not cached (the matcher then loads it),
  a client pinned to a version of its own, a simulated request (its mocks
  come from its run) and one that carries credentials.
  """
  @spec no_tests?(map() | nil, binary()) :: boolean()
  def no_tests?(%{simulation: %{}}, _tenant_id), do: false
  def no_tests?(%{redact_credentials: true}, _tenant_id), do: false
  def no_tests?(%{mock_version: version}, _tenant_id) when version != nil, do: false
  def no_tests?(%{spy_version: version}, _tenant_id) when version != nil, do: false

  def no_tests?(_auth_info, tenant_id) do
    case cached_host_index(tenant_id) do
      nil -> false
      index -> Index.empty?(index) and no_compiled_tests?(tenant_id)
    end
  end

  defp no_compiled_tests?(tenant_id),
    do:
      TestsStorage.get_active_version_by_type(tenant_id, :mock) == {:ok, nil} and
        TestsStorage.get_active_version_by_type(tenant_id, :spy) == {:ok, nil}

  # Load the test list and its host index with thundering herd protection.
  # Only one process per tenant queries the DB (it claims `{:loading,
  # tenant_id}` through `SingleFlight`); the others wait for the cached
  # result. A claimer killed mid-read (a step timeout kills the task a
  # request runs in) leaves its claim behind, since its `after` does not
  # run; `SingleFlight` hands such a claim to the next waiter that finds its
  # owner dead. A waiter whose claimer finished without caching (its list
  # went stale) finds no claim and loads itself. Every waiter keeps the one
  # deadline it started with, 500 ms on, however often it tries to claim:
  # past it, it reads the list itself.
  @test_list_wait_ms 500

  defp load_test_list(tenant_id) do
    ensure_test_list_cache()
    load_test_list(tenant_id, System.monotonic_time(:millisecond) + @test_list_wait_ms)
  end

  defp load_test_list(tenant_id, deadline) do
    case :ets.lookup(@test_list_cache, tenant_id) do
      [{^tenant_id, tests, index}] when is_list(tests) ->
        {tests, index}

      _ ->
        case SingleFlight.claim(@test_list_cache, {:loading, tenant_id},
               label: "tenant #{tenant_id}'s test list"
             ) do
          {:ok, claim} ->
            try do
              fetch_and_store_test_list(tenant_id)
            after
              SingleFlight.release(@test_list_cache, claim)
            end

          :held ->
            await_test_list_cache(tenant_id, deadline)
        end
    end
  end

  # The generation is read BEFORE the read: if a write invalidates the tenant
  # while the query runs, this list predates the commit and must not become
  # the cache.
  defp fetch_and_store_test_list(tenant_id) do
    gen = current_generation(tenant_id)
    entry = fetch_test_list(tenant_id)
    _ = store_test_list_if_current(tenant_id, gen, entry)
    entry
  end

  # Wait for the claimer to cache the list, until `deadline`.
  defp await_test_list_cache(tenant_id, deadline) do
    Process.sleep(2)

    case :ets.lookup(@test_list_cache, tenant_id) do
      [{^tenant_id, tests, index}] when is_list(tests) ->
        {tests, index}

      _ ->
        cond do
          System.monotonic_time(:millisecond) >= deadline ->
            fetch_and_store_test_list(tenant_id)

          SingleFlight.claimed?(@test_list_cache, {:loading, tenant_id}) ->
            await_test_list_cache(tenant_id, deadline)

          true ->
            load_test_list(tenant_id, deadline)
        end
    end
  end

  defp fetch_test_list(tenant_id) do
    read = fn ->
      Alternera.Testing.Test
      |> Ash.Query.for_read(:list_enabled, %{}, actor: Alternera.SystemActor.new())
      |> Ash.read!(tenant: tenant_id)
    end

    tests =
      {:tests, tenant_id}
      |> KeptReads.read(read)
      |> Enum.reject(fn test -> test.type == :probe end)

    {tests, build_host_index(tests)}
  end

  @doc """
  Checks if a request has test/mock headers.

  Returns:
  - `{:auto_create, test_id, opts}` — CREATE present + TEST-ID present, forward to upstream then create mock/spy
  - `{:auto_update, test_id, labels}` — UPDATE present + TEST-ID present, forward to upstream then update
  - `{:auto_delete, test_id, types}` — DELETE present + TEST-ID present, delete matching tests
  - `{:test_id, test_id}` — TEST-ID present (normal mock matching)
  - `:no_header` — no test headers

  The CREATE/UPDATE/DELETE header values can be:
  - `"true"`, `"TRUE"`, `"1"` — backward-compatible, defaults to `[:mock]`
  - `"mock"` — create/update/delete only mocks
  - `"spy"` — create/update/delete only spies
  - `"mock,spy"` — create/update/delete both mocks and spies

  The opts map for `:auto_create` may contain:
  - `:types` — list of types to create, e.g. `[:mock]`, `[:spy]`, `[:mock, :spy]`
  - `:include_url` — regex; only create for URLs matching this
  - `:exclude_url` — regex; skip creation for URLs matching this (wins over include)
  - `:spy_url` — regex; URLs matching this become spies (when types includes :spy)
  - `:mock_url` — regex; URLs matching this become mocks (when types includes :mock)
  - `:spy_seq` — comma-separated list of `ALTERNERA-TEST-SEQ` values (or
    `null` for the entry request, which carries no seq) whose calls become spies
  - `:create_max_depth` — the raw header value; skip creation for calls nested
    deeper than this. Depth is the number of dot-separated components in
    `ALTERNERA-TEST-SEQ`: a request with no seq is 0, `22` is 1, `22.1`
    is 2. Absent = no limit. Validated in `AutoMockCreator`, not here.
  - `:delay` — either `:real` (use observed upstream response time) or a
    non-negative integer (explicit milliseconds) to set `response_delay_ms`

  The `ALTERNERA-TEST-DELAY` header accepts:
  - `real` or `auto` — match the observed upstream response time
  - a non-negative integer — explicit delay in milliseconds

  The `ALTERNERA-TEST-ASSERT-REQUEST-BODY` header accepts:
  - `auto` (the default when the header is absent) — mirror the observed
    request: no payload asserts `is_empty`, a payload asserts `equals` against
    the exact bytes that were sent
  - `presence` — assert only WHETHER a payload was sent (`is_empty` /
    `not_empty`), never its content
  - `off` — create no request-body assertion at all

  `ALTERNERA-TEST-ASSERT-REQUEST-BODY-SKIP` takes the same
  `mock`/`spy`/`mock,spy` list the CREATE header does, and suppresses the
  assertion for those types only.
  """
  def check_test_header(headers) when is_map(headers) do
    normalized_headers = control_headers(headers)
    test_id = Map.get(normalized_headers, @test_header)

    if is_nil(test_id) do
      :no_header
    else
      delete_types = parse_types(Map.get(normalized_headers, @test_delete_header))
      create_types = parse_types(Map.get(normalized_headers, @test_create_header))
      update_types = parse_types(Map.get(normalized_headers, @test_update_header))

      cond do
        delete_types != nil ->
          {:auto_delete, test_id, delete_types}

        create_types != nil ->
          include_url = Map.get(normalized_headers, @test_create_include_url_header)
          exclude_url = Map.get(normalized_headers, @test_create_exclude_url_header)
          spy_url = Map.get(normalized_headers, @test_spy_url_header)
          mock_url = Map.get(normalized_headers, @test_mock_url_header)
          spy_seq = Map.get(normalized_headers, @test_spy_seq_header)
          # Carried RAW: this function runs on the hot path (twice per request on
          # the H1 leg — `auto_mock_mutation?/1` and then the post-emit
          # dispatch), so a malformed value must not cost a parse or a log line
          # here. `AutoMockCreator` validates it once, on the CREATE it governs.
          max_depth = Map.get(normalized_headers, @test_create_max_depth_header)
          labels = extract_labels(normalized_headers)
          delay = parse_delay(Map.get(normalized_headers, @test_delay_header))

          opts =
            %{labels: labels, types: create_types}
            |> maybe_put(:include_url, include_url)
            |> maybe_put(:exclude_url, exclude_url)
            |> maybe_put(:spy_url, spy_url)
            |> maybe_put(:mock_url, mock_url)
            |> maybe_put(:spy_seq, spy_seq)
            |> maybe_put(:create_max_depth, max_depth)
            |> maybe_put(:delay, delay)
            |> put_assert_request_body(normalized_headers)

          {:auto_create, test_id, opts}

        update_types != nil ->
          labels = extract_labels(normalized_headers)
          delay = parse_delay(Map.get(normalized_headers, @test_delay_header))

          update_info =
            %{labels: labels, types: update_types}
            |> maybe_put(:delay, delay)
            |> put_assert_request_body(normalized_headers)

          {:auto_update, test_id, update_info}

        true ->
          {:test_id, test_id}
      end
    end
  end

  def check_test_header(_), do: :no_header

  @doc """
  True when the request carries a ALTERNERA-TEST-{CREATE,UPDATE,DELETE}
  header, i.e. it is an auto-mock MUTATION. Such requests must reach the
  upstream so the post-emit `AutoMockDispatch` hook captures the REAL
  response — never short-circuit them on an existing mock (an UPDATE would
  otherwise re-record the stale mock's own answer as the "real" one, and the
  upstream route would never be hit). Shared by the H1 and H2 codecs so the
  two doors cannot disagree; accepts the header list form both decode into.
  """
  @spec auto_mock_mutation?([{String.t(), String.t()}] | map()) :: boolean()
  def auto_mock_mutation?(headers) when is_list(headers) do
    headers |> control_headers() |> auto_mock_mutation?()
  end

  def auto_mock_mutation?(headers) when is_map(headers) do
    case check_test_header(headers) do
      {:auto_create, _, _} -> true
      {:auto_update, _, _} -> true
      {:auto_delete, _, _} -> true
      _ -> false
    end
  end

  def auto_mock_mutation?(_), do: false

  @doc false
  # The `alternera-*` headers, keys uppercased: the only ones
  # `check_test_header/1` reads (the TEST-* controls and the auto-labels).
  # Every request passes through here, and almost none carries one, so the
  # other keys are skipped on their first byte without being copied.
  @spec control_headers([{String.t(), String.t()}] | map()) :: map()
  def control_headers(headers) do
    for {key, value} <- headers, TestHook.control_header_key?(key), into: %{} do
      {String.upcase(key), value}
    end
  end

  @doc false
  # `key` starts with `alternera-`, in any case.
  @spec control_header_key?(term()) :: boolean()
  defdelegate control_header_key?(key), to: TestHook

  # Resolves the request-body assertion headers into the opts every create /
  # update carries. Absent means `:auto` — the assertion is on by default, so
  # a mock records what the request looked like without anyone asking.
  defp put_assert_request_body(opts, normalized_headers) do
    mode = parse_assert_mode(Map.get(normalized_headers, @test_assert_request_body_header))
    skip = parse_types(Map.get(normalized_headers, @test_assert_request_body_skip_header)) || []

    opts
    |> Map.put(:assert_request_body, mode)
    |> Map.put(:assert_request_body_skip, skip)
  end

  defp parse_assert_mode(nil), do: :auto

  defp parse_assert_mode(value) when is_binary(value) do
    case value |> String.trim() |> String.downcase() do
      mode when mode in ["off", "none", "false", "no"] ->
        :off

      mode when mode in ["presence", "empty_only"] ->
        :presence

      mode when mode in ["auto", "equals", "exact", "value", "on", "true", "yes", ""] ->
        :auto

      other ->
        Logger.warning(
          "[TestMatcher] unknown #{@test_assert_request_body_header} value #{inspect(other)} " <>
            "— using the default (auto)"
        )

        :auto
    end
  end

  defp parse_assert_mode(_value), do: :auto

  # Parses the ALTERNERA-TEST-DELAY header.
  #
  # Returns:
  # - `:real` — use the observed upstream response time
  # - a non-negative integer — explicit delay in milliseconds
  # - `nil` — header absent or invalid (no change to default behavior)
  defp parse_delay(nil), do: nil

  defp parse_delay(value) when is_binary(value) do
    trimmed = value |> String.trim() |> String.downcase()

    if trimmed in ["real", "auto"] do
      :real
    else
      case Integer.parse(trimmed) do
        {n, ""} when n >= 0 -> n
        _ -> nil
      end
    end
  end

  defp parse_delay(_), do: nil

  # Parses CREATE/UPDATE/DELETE header values into a list of types.
  # Returns nil if the header is not set or has an invalid value.
  defp parse_types(nil), do: nil

  defp parse_types(value) when value in ["true", "TRUE", "1"], do: [:mock]

  defp parse_types(value) when is_binary(value) do
    types =
      value
      |> String.downcase()
      |> String.split(",", trim: true)
      |> Enum.map(&String.trim/1)
      # Safety: filter above ensures only "mock"/"spy"/"pipeline" reach
      # to_existing_atom. `pipeline` captures a pipeline test (spec 067).
      |> Enum.filter(&(&1 in ["mock", "spy", "pipeline"]))
      |> Enum.map(&String.to_existing_atom/1)

    if types == [], do: nil, else: types
  end

  # Extract labels from alternera-* headers:
  # 1. All ALTERNERA-* headers (excluding control headers) → strip prefix, use as key:value
  # 2. ALTERNERA-TEST-LABELS header → parse comma-separated key:value pairs
  @max_label_count 20
  @max_label_key_length 64
  @max_label_value_length 256

  defp extract_labels(normalized_headers) do
    # Auto-labels from alternera-* headers (capped to prevent abuse)
    auto_labels =
      normalized_headers
      |> Enum.filter(fn {k, _v} ->
        String.starts_with?(k, "ALTERNERA-") and not MapSet.member?(@control_headers, k)
      end)
      |> Enum.take(@max_label_count)
      |> Map.new(fn {k, v} ->
        key = k |> String.replace_prefix("ALTERNERA-", "") |> String.downcase()

        {String.slice(key, 0, @max_label_key_length),
         String.slice(to_string(v), 0, @max_label_value_length)}
      end)

    # Extra labels from ALTERNERA-TEST-LABELS header (comma-separated key:value)
    labels_header = Map.get(normalized_headers, @test_labels_header, "")

    extra_labels =
      labels_header
      |> String.split(",", trim: true)
      |> Enum.map(&String.trim/1)
      |> Enum.take(@max_label_count)
      |> Map.new(fn tag ->
        case String.split(tag, ":", parts: 2) do
          [key, value] ->
            {String.slice(String.downcase(key), 0, @max_label_key_length),
             String.slice(value, 0, @max_label_value_length)}

          [key] ->
            {String.slice(String.downcase(key), 0, @max_label_key_length), "true"}
        end
      end)

    auto_labels
    |> Map.merge(extra_labels)
    |> Enum.sort_by(fn {k, _} -> k end)
    |> Enum.take(@max_label_count)
    |> Map.new()
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  @doc """
  Finds matching tests for a request.

  First checks the host no-match cache (written only for tenants with
  pattern-tier hosts, see the moduledoc). Then matches with the compiled
  tests when there is a compiled module to ask — its `has_tests_for_host?/1`
  answers the host question — and with interpreted matching when there is
  not, which asks the host index before reading the list.
  For mock tests, compiled matches include inline response data for fast responses.
  Returns {:ok, test, match_info} or {:error, reason}
  """
  def find_matching_test(request, tenant_id) do
    {result, _mode} = find_matching_test_with_mode(request, tenant_id)
    result
  end

  @doc """
  `find_matching_test/2` plus how the answer was reached:

    * `:no_host_tests` — the host no-match cache, the compiled module's host
      index or the interpreted host index said no before any test was
      evaluated (also a tenant without tests)
    * `:compiled` — the compiled module evaluated the request
    * `:interpreted` — the tests were evaluated one by one

  The mode is recorded on the exchange (`test_matching_mode`) next to the
  time the lookup took.

  `prepare:` is applied to the request only when a test could match it:
  after the host no-match cache said nothing, and when the tenant's host
  index names a test for the request's host. Both read the host (and the
  version overrides) alone, so a request whose host has no tests is never
  prepared, and preparing it could not change the answer: no test matches
  either way. `TestExecutor` passes the strip of the request's secret
  stamps (`WireSecrets.unstamp_request/1`), which allocates.
  """
  @spec find_matching_test_with_mode(map(), term(), keyword()) ::
          {{:ok, map(), map()} | {:error, term()}, :compiled | :interpreted | :no_host_tests}
  def find_matching_test_with_mode(request, tenant_id, opts \\ [])

  # A simulation run's request is answered by the mocks its rule chose, on
  # or off, and by no other test of the tenant (`Testing.Simulator`).
  def find_matching_test_with_mode(
        %{auth_info: %{simulation: %{} = simulated}} = request,
        _,
        opts
      ) do
    prepare = Keyword.get(opts, :prepare) || (& &1)

    # A rule that answers from the recording has the call's answer already
    # (`Proxy.Simulated`): it is served as a mock with no conditions to ask.
    with nil <- Simulator.recorded_mock(simulated),
         {:ok, test, matched} <-
           simulated |> Simulator.mocks() |> find_simulated(request, prepare) do
      {{:ok, test, %{match_type: :conditions, matched_conditions: matched}}, :interpreted}
    else
      %{} = recorded ->
        {{:ok, recorded, %{match_type: :conditions, matched_conditions: []}}, :interpreted}

      :no_match ->
        {{:error, :no_match}, :interpreted}
    end
  end

  def find_matching_test_with_mode(%{auth_info: %{redact_credentials: true}}, tenant_id, _opts) do
    log_credentials_request(tenant_id)
    {{:error, :no_match}, :no_host_tests}
  end

  def find_matching_test_with_mode(request, tenant_id, opts) do
    host = request[:host] || ""

    # Extract version overrides from auth_info (if present)
    auth_info = request[:auth_info] || %{}

    version_overrides =
      case {Map.get(auth_info, :mock_version), Map.get(auth_info, :spy_version)} do
        {nil, nil} -> nil
        {mv, sv} -> %{mock: mv, spy: sv}
      end

    # Include effective version in cache key so different users don't share cache
    effective_mock_version =
      if version_overrides, do: version_overrides[:mock], else: :default

    # Check host no-match cache first
    case check_host_no_match_cache(tenant_id, host, effective_mock_version) do
      :no_match ->
        # Host is cached as having no matching tests
        {{:error, :no_match}, :no_host_tests}

      :not_cached ->
        # Not cached, do full evaluation
        do_find_matching_test(
          prepared(request, tenant_id, Keyword.get(opts, :prepare)),
          tenant_id,
          host,
          version_overrides,
          effective_mock_version
        )
    end
  end

  @doc """
  The spy that watches a request a mock or a pipeline answered: the first
  enabled spy, in priority order, whose conditions match, with mocks left
  out. `find_matching_test_with_mode/3` never returns a spy for a request a
  mock matches, and a pipeline's answer ends the request before that lookup,
  so the codecs ask this for those answers instead.

  Asks the compiled spy module when there is one (with the client's spy
  version), the interpreted scan over the spies otherwise. Reads the host
  no-match cache, whose entries mean no test of either type, but never
  writes it: a host with no spies may still have mocks. `prepare:` works as
  in `find_matching_test_with_mode/3`.
  """
  @spec find_matching_spy(map(), term(), keyword()) ::
          {:ok, map(), map()} | {:error, term()}
  def find_matching_spy(request, tenant_id, opts \\ [])

  # No spy watches a simulation run.
  def find_matching_spy(%{auth_info: %{simulation: %{}}}, _tenant_id, _opts),
    do: {:error, :no_match}

  def find_matching_spy(%{auth_info: %{redact_credentials: true}}, tenant_id, _opts) do
    log_credentials_request(tenant_id)
    {:error, :no_match}
  end

  def find_matching_spy(request, tenant_id, opts) do
    host = request[:host] || ""
    auth_info = request[:auth_info] || %{}
    mock_version = Map.get(auth_info, :mock_version)
    spy_version = Map.get(auth_info, :spy_version)

    effective_mock_version =
      if is_nil(mock_version) and is_nil(spy_version), do: :default, else: mock_version

    case check_host_no_match_cache(tenant_id, host, effective_mock_version) do
      :no_match ->
        {:error, :no_match}

      :not_cached ->
        request = prepared(request, tenant_id, Keyword.get(opts, :prepare))

        case TestsRuntime.execute_spy_match(tenant_id, request, spy_version) do
          {:ok, test_data, match_info} ->
            compiled_match(test_data, tenant_id, Map.put(match_info, :test_type, :spy))

          {:error, _miss} ->
            {:error, :no_match}

          {:fallback, :interpreted} ->
            {result, _cacheable?} = find_test_by_conditions(request, tenant_id, :spy)
            result
        end
    end
  end

  # See "A request that carries credentials" in the moduledoc.
  defp log_credentials_request(tenant_id) do
    Logger.debug(
      "[TestMatcher] Tenant #{inspect(tenant_id)}: a request that carries credentials " <>
        "is matched by no test"
    )
  end

  # The request `prepare` makes, when a test of the tenant could match its
  # host; as it came otherwise. An index that cannot be read prepares it.
  defp prepared(request, _tenant_id, nil), do: request

  defp prepared(request, tenant_id, prepare) do
    index = load_host_index(tenant_id)

    if not Index.empty?(index) and Index.any_for?(index, HttpUtils.get_host_from_request(request)),
      do: prepare.(request),
      else: request
  rescue
    error ->
      Logger.error(
        "[TestMatcher] Could not load the host index for tenant #{tenant_id}: " <>
          "#{inspect(error)}; the request is prepared"
      )

      prepare.(request)
  end

  defp do_find_matching_test(request, tenant_id, host, version_overrides, effective_mock_version) do
    Logger.debug("[TestMatcher] Finding matching test for request")

    # Read before any lookup: a no-match verdict derived from this point on is
    # only cacheable if no write invalidates the tenant while deriving it.
    gen = current_generation(tenant_id)

    # Try compiled tests first if enabled
    case TestsRuntime.execute_match(tenant_id, request, version_overrides) do
      {:ok, test, %{match_type: :conditions} = match_info} ->
        # An interpreted mock served instead of the compiled spy: already the
        # full record, exactly what the interpreted scan returns, and found by
        # that scan, so the recorded mode is :interpreted.
        {{:ok, test, match_info}, :interpreted}

      {:ok, test_data, match_info} when is_map(test_data) ->
        {compiled_match(test_data, tenant_id, match_info), :compiled}

      {:error, :no_host_tests} ->
        # Compiled module confirmed: this host has no tests at all. Safe to
        # cache, and worth it only when the host question scans patterns.
        Logger.debug("[TestMatcher] No compiled tests for host #{host}")

        if host_misses_cacheable?(tenant_id),
          do: cache_host_no_match(tenant_id, host, effective_mock_version, gen)

        {{:error, :no_match}, :no_host_tests}

      {:error, :no_match} ->
        # Compiled tests exist for this host but this specific request didn't match.
        # Do NOT cache — a different request (path/method/headers) could still match.
        Logger.debug("[TestMatcher] No compiled test match")
        {{:error, :no_match}, :compiled}

      {:fallback, :interpreted} ->
        # No compiled module — use interpreted matching.
        Logger.debug("[TestMatcher] Using interpreted test matching")
        interpreted_match(request, tenant_id, host, effective_mock_version, gen)
    end
  end

  # Serve straight from the compiled module when it baked everything
  # the downstream path needs; otherwise fall back to a DB read.
  defp compiled_match(test_data, tenant_id, match_info) do
    if servable_from_compiled_data?(test_data) do
      Logger.debug("[TestMatcher] Using inline compiled data for test #{test_data.id}")
      {:ok, test_data, Map.put(match_info, :inline_response, true)}
    else
      Logger.debug("[TestMatcher] Compiled match found, fetching full test #{test_data.id}")
      fetch_test_by_id(test_data.id, tenant_id, match_info)
    end
  end

  defp interpreted_match(request, tenant_id, host, effective_mock_version, gen) do
    {result, cacheable?} = find_test_by_conditions(request, tenant_id)

    case result do
      {:error, miss} when miss in [:no_host_tests, :no_tests] and cacheable? ->
        Logger.debug("[TestMatcher] No interpreted tests for host #{host}")
        cache_host_no_match(tenant_id, host, effective_mock_version, gen)
        {result, :no_host_tests}

      {:error, miss} when miss in [:no_host_tests, :no_tests] ->
        # Nothing was evaluated, but the index answers this host in map
        # lookups: report the mode, cache nothing.
        {result, :no_host_tests}

      _ ->
        {result, :interpreted}
    end
  end

  # Whether a host miss is worth a no-match cache entry: only when the host
  # question scans the pattern tier (an any-host entry makes every host a
  # candidate, so it never yields a miss to cache in the first place). The
  # compiled module's answer is cached by the tenant's enabled tests' index,
  # which a compiled version normally mirrors; the cache is only a shortcut,
  # invalidated with the list and on activation, so a mismatch costs a scan
  # or an entry, never a wrong answer.
  defp host_misses_cacheable?(tenant_id) do
    index = load_host_index(tenant_id)
    Index.pattern_tier?(index) or index.any != []
  rescue
    error ->
      Logger.error(
        "[TestMatcher] Could not load the host index for tenant #{tenant_id}: " <>
          "#{inspect(error)}; the host miss is not cached"
      )

      false
  end

  # Check if the compiled test data has inline response data
  # Mock tests with status_code have inline response data
  @doc false
  # Whether a compiled module's baked data is enough to serve the match
  # without loading the Ash record.
  #
  #   * mock — needs the inline response (status_code), the
  #     `response_storage_type` KEY, which tells file-backed bodies from
  #     inline ones (its value may legitimately be nil), and the `assertions`
  #     KEY: a mock's request assertions were not baked at all before, so
  #     serving those modules inline evaluated NONE of them
  #   * spy  — needs assertions AND environment_id. The environment_id KEY
  #     must be present (its value may legitimately be nil): modules compiled
  #     before it was baked lack the key entirely, and serving those inline
  #     would silently drop variable substitution in their assertions.
  #
  # Everything the spy path actually consumes is id/name/assertions/
  # environment_id — see Streaming.SpyInjection, which rebuilds exactly that
  # map from spy_info rather than using the struct.
  def servable_from_compiled_data?(test_data) do
    case Map.get(test_data, :type) do
      type when type in ["mock", :mock] ->
        # `response_storage_type` gates the same way `environment_id` does for
        # spies: modules compiled before it was baked lack the KEY entirely,
        # and serving those inline silently drops file-backed response bodies
        # (the compiled map has no file path, so the mock answers 200 with an
        # empty body). Missing key ⇒ fall back to the Ash record. So does
        # `response_script`: an older module would serve a scripted mock's
        # stored body without running its script. And `concurrency_limit`:
        # it would serve past the limit.
        Map.has_key?(test_data, :status_code) and
          Map.has_key?(test_data, :response_storage_type) and
          Map.has_key?(test_data, :response_script) and
          Map.has_key?(test_data, :concurrency_limit) and
          Map.has_key?(test_data, :path_template) and
          Map.has_key?(test_data, :assertions)

      type when type in ["spy", :spy] ->
        Map.has_key?(test_data, :assertions) and Map.has_key?(test_data, :environment_id)

      _ ->
        false
    end
  end

  # Fetch full test record by ID after compiled match (for spy tests)
  defp fetch_test_by_id(test_id, tenant_id, match_info) do
    require Ash.Query

    case Alternera.Testing.Test
         |> Ash.Query.for_read(:read, %{}, actor: Alternera.SystemActor.new())
         |> Ash.Query.filter(id: test_id)
         |> Ash.read!(tenant: tenant_id) do
      [test] ->
        {:ok, test, match_info}

      [] ->
        Logger.warning("[TestMatcher] Compiled test #{test_id} not found in database")
        {:error, :not_found}
    end
  rescue
    error ->
      Logger.error("[TestMatcher] Failed to fetch test #{test_id}: #{inspect(error)}")
      {:error, :fetch_failed}
  end

  @doc """
  Checks if a test matches the given request.
  Evaluates all conditions - ALL must match.

  Uses the same evaluation path as runtime matching (enabled/shape filtering,
  variable substitution, shared `ConditionEvaluator`).
  """
  def matches?(test, request) do
    case evaluate_host_and_conditions(test, request) do
      {:match, _details} -> true
      :no_match -> false
    end
  end

  @doc """
  Evaluates a single condition and returns detailed match information.
  Returns {:match, details} or {:no_match, details} where details contains
  expected and actual values.
  """
  def evaluate_condition_with_details(condition, request) do
    # Guard against invalid condition structures
    if is_map(condition) and Map.has_key?(condition, "type") do
      case ConditionEvaluator.evaluate_condition(condition, request) do
        {:match, details} ->
          {:match, details}

        :no_match ->
          # Re-evaluate to get the actual value for mismatch details
          details = extract_condition_details(condition, request)
          {:no_match, details}
      end
    else
      {:no_match, %{type: "invalid", error: "Condition missing required 'type' field"}}
    end
  end

  defp extract_condition_details(condition, request) do
    type = Map.get(condition, "type")
    dispatch_extract_details(type, condition, request)
  end

  defp dispatch_extract_details("method", condition, request) do
    %{type: "method", expected: Map.get(condition, "value"), actual: request.method}
  end

  defp dispatch_extract_details("url", condition, request) do
    extract_url_details(condition, request)
  end

  defp dispatch_extract_details("host", condition, request) do
    %{
      type: "host",
      expected: ConditionEvaluator.host_pattern(condition),
      actual: request.host
    }
  end

  defp dispatch_extract_details("path", condition, request) do
    actual =
      case {Map.get(condition, "operator"), detail_query_string(request)} do
        {"equals_with_query", query} when query != "" -> request.path <> "?" <> query
        _ -> request.path
      end

    %{type: "path", expected: Map.get(condition, "pattern"), actual: actual}
  end

  defp dispatch_extract_details("header", condition, request) do
    field = Map.get(condition, "field")

    %{
      type: "header",
      field: field,
      expected: Map.get(condition, "value"),
      actual: get_header_value(request.headers, field)
    }
  end

  defp dispatch_extract_details("query", condition, request) do
    field = Map.get(condition, "field")

    %{
      type: "query",
      field: field,
      expected: Map.get(condition, "value"),
      actual: Map.get(request.query_params, field)
    }
  end

  defp dispatch_extract_details("request_body", condition, request) do
    %{
      type: "request_body",
      expected: Map.get(condition, "value"),
      actual: ConditionEvaluator.get_request_body_as_string(request)
    }
  end

  defp dispatch_extract_details("request_body_json", condition, request) do
    extract_json_body_details(condition, request)
  end

  defp dispatch_extract_details("request_body_xml", condition, request) do
    extract_xml_body_details(condition, request)
  end

  defp dispatch_extract_details("port", condition, request) do
    %{
      type: "port",
      expected: Map.get(condition, "value"),
      actual: HttpUtils.extract_port_from_request(request)
    }
  end

  defp dispatch_extract_details("client_ip", condition, request) do
    %{
      type: "client_ip",
      expected: Map.get(condition, "pattern") || Map.get(condition, "value"),
      actual: request[:client_ip]
    }
  end

  defp dispatch_extract_details("client", condition, request) do
    %{
      type: "client",
      expected: Map.get(condition, "value"),
      actual: Matching.request_client_id(request)
    }
  end

  defp dispatch_extract_details("client_group", condition, request) do
    %{
      type: "client_group",
      expected: Map.get(condition, "value"),
      actual: Matching.request_client_groups(request)
    }
  end

  defp dispatch_extract_details("client_scope", condition, request) do
    %{
      type: "client_scope",
      expected: Map.get(condition, "value"),
      actual: Matching.request_client_scopes(request)
    }
  end

  defp dispatch_extract_details(_, _condition, _request) do
    %{type: "unknown", expected: nil, actual: nil}
  end

  # The query string as the request sent it, which `equals_with_query`
  # compares; rebuilt from the parsed params only for a request without one.
  defp detail_query_string(request) do
    case {Map.get(request, :query_string), Map.get(request, :query_params)} do
      {query, _params} when is_binary(query) and query != "" -> query
      {_query, params} when is_map(params) -> URI.encode_query(params)
      _ -> ""
    end
  end

  defp extract_url_details(condition, request) do
    pattern = Map.get(condition, "pattern")
    operator = Map.get(condition, "operator", "equals")
    raw_actual = build_url_from_request(request, operator)

    normalized_actual = ConditionEvaluator.normalize_url(raw_actual)
    normalized_pattern = ConditionEvaluator.normalize_url(pattern)

    {final_actual, final_pattern} =
      if operator == "equals_without_query" do
        {ConditionEvaluator.strip_query_params(normalized_actual),
         ConditionEvaluator.strip_query_params(normalized_pattern)}
      else
        {normalized_actual, normalized_pattern}
      end

    %{type: "url", expected: String.trim(final_pattern), actual: final_actual}
  end

  defp extract_json_body_details(condition, request) do
    json_path = Map.get(condition, "json_path", "$")
    expected = Map.get(condition, "expected_value")
    body = ConditionEvaluator.get_request_body_as_string(request)

    actual =
      with {:ok, json_data} <- ConditionEvaluator.parse_json_body(body),
           {:ok, value} <- Warpath.query(json_data, json_path) do
        value
      else
        _ -> nil
      end

    %{type: "json", path: json_path, expected: expected, actual: serialize_for_display(actual)}
  end

  defp extract_xml_body_details(condition, request) do
    xpath = Map.get(condition, "xpath", "//root")
    expected = Map.get(condition, "expected_value")
    body = ConditionEvaluator.get_request_body_as_string(request)

    actual = extract_xml_value(body, xpath, expected)

    %{type: "xml", path: xpath, expected: expected, actual: actual}
  end

  defp extract_xml_value(body, xpath, expected) do
    case ConditionEvaluator.parse_xml_body(body) do
      {:ok, xml_doc} -> query_xml_value(xml_doc, xpath, expected)
      {:error, _} -> nil
    end
  end

  defp query_xml_value(xml_doc, xpath, expected) do
    # A refused or unparsable expression extracts nothing (`SafeXml.xpath/3`
    # has logged why).
    raw_result =
      case Alternera.SafeXml.xpath(xml_doc, xpath) do
        {:ok, result} -> result
        {:error, _reason} -> []
      end

    if String.starts_with?(expected || "", ["<?xml", "<"]) do
      raw_result
      |> Enum.map(&ConditionEvaluator.serialize_xml_element/1)
      |> Enum.reject(&is_nil/1)
      |> List.first()
    else
      raw_result
      |> Enum.map(&ConditionEvaluator.extract_xml_node_value/1)
      |> Enum.reject(&(&1 == nil || &1 == ""))
      |> List.first()
    end
  rescue
    _ -> nil
  end

  defp build_url_from_request(request, operator) do
    # Build URL from request components
    scheme = if Map.get(request, :protocol) == "https", do: "https", else: "http"
    host = request.host || ""

    # Handle empty string path
    path =
      case request.path do
        nil -> "/"
        "" -> "/"
        p -> p
      end

    Logger.debug(
      "[TestMatcher] Building URL - host: #{inspect(host)}, path: #{inspect(path)}, query_params: #{inspect(request.query_params)}, operator: #{operator}"
    )

    # Only include query params if operator is not "equals_without_query"
    query_string =
      if operator == "equals_without_query" do
        ""
      else
        case request.query_params do
          params when params == %{} or is_nil(params) ->
            ""

          params ->
            "?" <> Enum.map_join(params, "&", fn {k, v} -> "#{k}=#{v}" end)
        end
      end

    url = "#{scheme}://#{host}#{path}#{query_string}"
    Logger.debug("[TestMatcher] Built URL: #{inspect(url)}")
    url
  end

  defp get_header_value(headers, field) when is_map(headers) and is_binary(field) do
    # Try exact match first, then case-insensitive
    headers[field] || headers[String.downcase(field)] ||
      Enum.find_value(headers, fn {k, v} ->
        if String.downcase(k) == String.downcase(field), do: v
      end)
  end

  defp get_header_value(_, _), do: nil

  defp serialize_for_display(value) when is_map(value) or is_list(value) do
    case Jason.encode(value) do
      {:ok, json} -> json
      {:error, _} -> inspect(value)
    end
  end

  defp serialize_for_display(value), do: value

  @doc false
  # The first enabled mock the interpreted scan matches, in the scan's own
  # order (priority asc, inserted_at asc), with the scan's list cache, host
  # pre-check and variable handling. `TestsRuntime.execute_match/3` asks
  # this when the mock side has no compiled module to ask but the compiled
  # spy matched: a mock that matches answers instead of the spy.
  #
  # Writes nothing to the host no-match cache: the answer covers mocks only,
  # and only `do_find_matching_test/5` may turn a verdict into a cache entry.
  @spec find_first_interpreted_mock(map(), binary()) ::
          {:ok, map(), map()}
          | {:error, :no_match | :no_host_tests | :no_tests | :list_failed}
  def find_first_interpreted_mock(request, tenant_id) do
    {result, _cacheable?} = find_test_by_conditions(request, tenant_id, :mock)
    result
  end

  @doc """
  Whether the tenant has an enabled mock with `answer_over_pipeline` on:
  one that also answers a request a pipeline answers itself. The codecs
  ask it before every pipeline answer, so it is one ETS read, kept in the
  enabled-test cache under `{:switched, tenant_id}`, derived from the list
  and invalidated with it (`invalidate_for_tenant/1`). A flag derived from
  a list a write invalidated meanwhile is returned but not kept.

  False for no tenant, and when the list cannot be read (logged).
  """
  @spec switched_mocks?(binary() | nil) :: boolean()
  def switched_mocks?(nil), do: false

  def switched_mocks?(tenant_id) do
    ensure_test_list_cache()

    case :ets.lookup(@test_list_cache, {:switched, tenant_id}) do
      [{_key, flag}] ->
        flag

      [] ->
        gen = current_generation(tenant_id)
        {tests, _index} = load_test_list(tenant_id)
        flag = Enum.any?(tests, &switched_mock?/1)

        if current_generation(tenant_id) == gen,
          do: :ets.insert(@test_list_cache, {{:switched, tenant_id}, flag})

        flag
    end
  rescue
    error ->
      Logger.error(
        "[TestMatcher] Could not read the switched mocks of tenant #{tenant_id}: " <>
          "#{inspect(error)}; no mock answers over a pipeline"
      )

      false
  end

  @doc """
  The first enabled mock with `answer_over_pipeline` on whose host and
  conditions match the request, in priority order, as the interpreted
  scan matches (`{:ok, test, match_info}`, else `{:error, :no_match}`).
  Mock matching is otherwise unchanged: the codecs pass the request the
  tests see at that point, with its identity restored. The scan reads the
  enabled list, not a compiled version, so a client's pinned mock
  version does not apply to it. Writes nothing to the host no-match
  cache. `prepare:` works as in `find_matching_test_with_mode/3`.
  """
  @spec find_switched_mock(map(), binary() | nil, keyword()) ::
          {:ok, map(), map()} | {:error, :no_match | :list_failed}
  def find_switched_mock(request, tenant_id, opts \\ [])

  def find_switched_mock(_request, nil, _opts), do: {:error, :no_match}

  # A mock that takes a pipeline's place does so for ordinary traffic.
  def find_switched_mock(%{auth_info: %{simulation: %{}}}, _tenant_id, _opts),
    do: {:error, :no_match}

  def find_switched_mock(%{auth_info: %{redact_credentials: true}}, tenant_id, _opts) do
    log_credentials_request(tenant_id)
    {:error, :no_match}
  end

  def find_switched_mock(request, tenant_id, opts) do
    index = load_host_index(tenant_id)

    if Index.empty?(index) or
         not Index.any_for?(index, HttpUtils.get_host_from_request(request)) do
      {:error, :no_match}
    else
      request = prepared(request, tenant_id, Keyword.get(opts, :prepare))
      {tests, _index} = load_test_list(tenant_id)

      case tests |> Enum.filter(&switched_mock?/1) |> find_first_match(request) do
        {:ok, test, matched_conditions} ->
          {:ok, test, %{match_type: :conditions, matched_conditions: matched_conditions}}

        :no_match ->
          {:error, :no_match}
      end
    end
  rescue
    error ->
      Logger.error(
        "[TestMatcher] Switched mock lookup failed for tenant #{tenant_id}: #{inspect(error)}"
      )

      {:error, :list_failed}
  end

  defp switched_mock?(test),
    do: test.type == :mock and Map.get(test, :answer_over_pipeline) == true

  # Private functions

  # `{result, cacheable?}`: whether a host miss may go into the no-match
  # cache (`host_misses_cacheable?/1`). `only_type` narrows the scan to one
  # test type; nil scans the whole list. The index covers every type, so a
  # narrowed scan can pass the host check and still match nothing.
  defp find_test_by_conditions(request, tenant_id, only_type \\ nil) do
    # The enabled tests (probes excluded: they run manually, never by
    # matching traffic), ordered by priority, and their host index; ETS
    # cached with thundering herd protection to avoid DB pool exhaustion.
    # The index is asked first, so a host no test can match never copies
    # the list.
    index = load_host_index(tenant_id)
    cacheable? = Index.pattern_tier?(index) or index.any != []

    cond do
      Index.empty?(index) ->
        {{:error, :no_tests}, cacheable?}

      not Index.any_for?(index, HttpUtils.get_host_from_request(request)) ->
        {{:error, :no_host_tests}, cacheable?}

      true ->
        {tests, _index} = load_test_list(tenant_id)

        case first_match(tests, only_type, request) do
          {:ok, test, matched_conditions} ->
            {{:ok, test, %{match_type: :conditions, matched_conditions: matched_conditions}},
             false}

          :no_match ->
            {{:error, :no_match}, false}
        end
    end
  rescue
    error ->
      Logger.error("Failed to list tests: #{inspect(error)}")
      {{:error, :list_failed}, false}
  end

  # A mock answers whenever one matches, so the whole scan tries the mocks
  # before the spies, each in priority order; a spy is chosen only for a
  # request no mock answers.
  defp first_match(tests, nil, request) do
    case first_match(tests, :mock, request) do
      :no_match -> first_match(tests, :spy, request)
      hit -> hit
    end
  end

  defp first_match(tests, type, request),
    do: tests |> Enum.filter(&(&1.type == type)) |> find_first_match(request)

  defp find_simulated([], _request, _prepare), do: :no_match
  defp find_simulated(mocks, request, prepare), do: find_first_match(mocks, prepare.(request))

  defp find_first_match([], _request), do: :no_match

  # The rescue lives in `evaluate_readable_test/2`, not here: around this
  # clause it would also wrap the recursive call, costing a stack frame per
  # non-matching test on every proxied request.
  defp find_first_match([test | rest], request) do
    case evaluate_readable_test(test, request) do
      {:match, matched_conditions} ->
        {:ok, test, matched_conditions}

      :no_match ->
        find_first_match(rest, request)
    end
  end

  # `Test.conditions` is an unvalidated `:map`, so a JSON write can store a
  # value no operator can read. That used to reach the rescue around the whole
  # listing and answer `:list_failed` for the request, which stopped every mock
  # and spy in the tenant from matching until someone found the offending test.
  # Skip it; the rest of the list still runs.
  defp evaluate_readable_test(test, request) do
    evaluate_host_and_conditions(test, request)
  rescue
    error ->
      if first_report_of_unreadable?(:full_match, test) do
        Logger.error(
          "Skipping test #{inspect(Map.get(test, :id))} (#{inspect(Map.get(test, :name))}): " <>
            "its conditions could not be evaluated: #{inspect(error)} " <>
            "(reported once per version of the test on this node)"
        )
      end

      :no_match
  end

  # A test that cannot be read stays unreadable until someone edits it, and it
  # is met on every request, so it is reported once per node per version of its
  # conditions: an edit that is still unreadable is reported again. `where`
  # names the reporting site in the key. The marker shares the test-list table under a tuple key, like the
  # generation counter.
  defp first_report_of_unreadable?(where, test) do
    key =
      {:unreadable_conditions_reported, where, Map.get(test, :id),
       :erlang.phash2(Map.get(test, :conditions))}

    :ets.insert_new(@test_list_cache, {key, true})
  rescue
    ArgumentError -> true
  end

  # The test's host pattern first (`nil` admits every host), then its
  # conditions.
  defp evaluate_host_and_conditions(test, request) do
    if host_pattern_matches?(Map.get(test, :host_pattern), request),
      do: evaluate_test_conditions(test, request),
      else: :no_match
  end

  # Evaluates a test's conditions against a request via the shared
  # ConditionEvaluator — the same implementation compiled test modules use.
  defp evaluate_test_conditions(test, request) do
    conditions = Map.get(test, :conditions) || %{}

    if conditions == %{} or conditions == [] do
      # No conditions means it doesn't match (unless matched by header)
      :no_match
    else
      # Load variables for this test's environment (if configured). The
      # secret ones are named so that the details kept with the execution
      # hold none of their values (`Matching.evaluate_with_details/4`).
      {variables, secret_keys} = load_test_variables(test)
      enabled = ConditionEvaluator.enabled_conditions(conditions)

      ConditionEvaluator.evaluate_conditions_with_details(
        enabled,
        request,
        variables,
        secret_keys
      )
    end
  end

  # Load variables for a test based on its environment_id
  defp load_test_variables(test) do
    tenant_id = Map.get(test, :tenant_id)
    environment_id = Map.get(test, :environment_id)

    if tenant_id do
      VariableSubstitutor.load_variables_with_secrets(tenant_id, environment_id)
    else
      {%{}, []}
    end
  end
end
