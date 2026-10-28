defmodule AlterneraProxy.Search.QueryBuilderUrlPathTest do
  @moduledoc """
  The URL filter matches the URL PATH — everything before the first `?` — and
  never the query string.

  Every surface renders URLs with the query string stripped
  (`HttpExchangeComponents.display_url/1`, `FormatHelpers.strip_query_params/1`,
  `SearchLive.tree_display_url/1`), because the raw query string is not masked
  and would leak exactly the values `mask_query_params` hides. A filter that
  read the hidden half reported hits the operator could not see in the row —
  a Google omnibox request matched `application` on
  `?q=azure+application+insights`, showing a row reading `.../complete/search`.
  Query-string values have their own filter, over the parsed `query_params`
  map.

  There are FOUR implementations of this predicate — the shared
  `apply_url_path_filter/3`, `HttpExchange`'s own copy on the read action, and
  the two in-memory predicates the monitor runs on live-streamed rows — and
  they must agree. When the SQL and the in-memory halves drift, a live row is
  admitted and then vanishes on the next reload.
  """

  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.Proxy.TrafficQuery
  alias AlterneraProxy.Search.QueryBuilder

  @urls [
    "https://www.google.com/complete/search?q=azure+application+insights",
    "https://api.example.test/application/status",
    "https://api.example.test/orders?filter=application/json",
    "https://api.example.test/plain",
    "https://api.example.test/trailing?",
    "https://api.example.test/100%25?discount=100%25"
  ]

  setup do
    tenant = create_tenant()

    for url <- @urls do
      HttpExchange
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        method: "GET",
        url: url,
        status_code: 200,
        requested_at: DateTime.utc_now(),
        response_time_us: 1_000,
        client_ip: "127.0.0.1"
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)
    end

    %{tenant: tenant}
  end

  # The shared predicate, used by the search page, the MCP search tool and the
  # monitor's HTTP query.
  defp matched(filter, tenant) do
    HttpExchange
    |> QueryBuilder.apply_url_filter(filter)
    |> TrafficQuery.all_history("test assertion: every seeded row")
    |> Ash.read!(authorize?: false, tenant: tenant.id)
    |> Enum.map(& &1.url)
    |> Enum.sort()
  end

  # `HttpExchange`'s own copy, reached through the read actions that carry the
  # argument: `:search` (the LiveView/MCP surface) and `:api_read` (JSON:API).
  defp matched_via_action(filter, tenant, action \\ :search) do
    HttpExchange
    |> Ash.Query.for_read(action, %{tenant_id: tenant.id, url_contains: filter})
    |> Ash.read!(authorize?: false, tenant: tenant.id, page: [limit: 250])
    |> then(& &1.results)
    |> Enum.map(& &1.url)
    |> Enum.sort()
  end

  describe "url_path/1" do
    test "keeps everything before the first ?" do
      assert QueryBuilder.url_path("https://example.test/a?q=b") == "https://example.test/a"
    end

    test "a URL with no query string is unchanged" do
      assert QueryBuilder.url_path("https://example.test/a") == "https://example.test/a"
    end

    test "a bare ? leaves the path" do
      assert QueryBuilder.url_path("https://example.test/a?") == "https://example.test/a"
    end

    test "only the FIRST ? splits — a second one is already inside the query" do
      assert QueryBuilder.url_path("https://example.test/a?q=b?c") == "https://example.test/a"
    end

    test "a nil url is the empty path, never a crash" do
      assert QueryBuilder.url_path(nil) == ""
    end
  end

  describe "apply_url_filter/2" do
    test "a term only in the query string does not match", %{tenant: tenant} do
      assert matched("azure", tenant) == []
    end

    test "the term the operator can actually see matches", %{tenant: tenant} do
      assert matched("complete/search", tenant) == [
               "https://www.google.com/complete/search?q=azure+application+insights"
             ]
    end

    test "a term in the path matches while the same term in another row's query string does not",
         %{tenant: tenant} do
      # `application` sits in one row's PATH, and in two others' query strings.
      assert matched("application", tenant) == ["https://api.example.test/application/status"]
    end

    test "OR terms each match path-only", %{tenant: tenant} do
      assert matched("application|azure", tenant) == [
               "https://api.example.test/application/status"
             ]

      assert matched("application|complete", tenant) == [
               "https://api.example.test/application/status",
               "https://www.google.com/complete/search?q=azure+application+insights"
             ]
    end

    test "a host still matches — the query string is the only thing dropped", %{tenant: tenant} do
      assert matched("www.google.com", tenant) == [
               "https://www.google.com/complete/search?q=azure+application+insights"
             ]
    end

    test "LIKE wildcards in the filter are literal", %{tenant: tenant} do
      # `%` and `_` are escaped, so this matches the one path containing `100%`
      # and not every row.
      assert matched("100%", tenant) == ["https://api.example.test/100%25?discount=100%25"]
    end

    test "no filter is no filter", %{tenant: tenant} do
      assert matched(nil, tenant) == Enum.sort(@urls)
      assert matched("", tenant) == Enum.sort(@urls)
    end
  end

  describe "the read action's url_contains argument" do
    test "agrees with the shared predicate", %{tenant: tenant} do
      for filter <- ["azure", "application", "complete/search", "www.google.com", "plain"] do
        assert matched_via_action(filter, tenant) == matched(filter, tenant),
               "url_contains disagreed with apply_url_filter/2 on #{inspect(filter)}"
      end
    end

    test "a term only in the query string does not match", %{tenant: tenant} do
      assert matched_via_action("azure", tenant) == []
      assert matched_via_action("azure", tenant, :api_read) == []
    end

    test "the JSON:API action carries the same narrowing", %{tenant: tenant} do
      assert matched_via_action("application", tenant, :api_read) ==
               ["https://api.example.test/application/status"]
    end
  end

  describe "the advanced query builder" do
    defp advanced(operator, value, tenant) do
      {:ok, query} =
        QueryBuilder.build_query(QueryBuilder.search_stored_values(HttpExchange), %{
          "combinator" => "and",
          "conditions" => [%{"field" => "url", "operator" => operator, "value" => value}]
        })

      query
      |> TrafficQuery.all_history("test assertion: every seeded row")
      |> Ash.read!(authorize?: false, tenant: tenant.id)
      |> Enum.map(& &1.url)
      |> Enum.sort()
    end

    test "contains is path-only, like the filter box", %{tenant: tenant} do
      assert advanced("contains", "azure", tenant) == []

      assert advanced("contains", "application", tenant) == [
               "https://api.example.test/application/status"
             ]
    end

    test "not_contains is the exact complement of contains", %{tenant: tenant} do
      for term <- ["azure", "application", "complete"] do
        assert advanced("not_contains", term, tenant) ==
                 Enum.sort(@urls -- advanced("contains", term, tenant)),
               "not_contains was not the complement of contains for #{inspect(term)}"
      end
    end

    test "eq still addresses the whole stored URL, query string included", %{tenant: tenant} do
      # The exact-match operator is not a search; narrowing it would make a
      # stored URL unmatchable by its own value.
      url = "https://www.google.com/complete/search?q=azure+application+insights"
      assert advanced("eq", url, tenant) == [url]
      assert advanced("eq", "https://www.google.com/complete/search", tenant) == []
    end
  end

  describe "SQL and in-memory halves agree" do
    # The monitor filters live-streamed rows in the BEAM with `url_path/1` and
    # reloaded rows in Postgres with `split_part(url, '?', 1)`. A row must not
    # appear live and then disappear on reload, so the two must return the
    # same verdict for every URL.
    test "for every seeded URL and a range of filters", %{tenant: tenant} do
      for filter <- ["azure", "application", "complete", "plain", "example.test", "json"] do
        in_memory =
          @urls
          |> Enum.filter(fn url ->
            url |> QueryBuilder.url_path() |> String.downcase() |> String.contains?(filter)
          end)
          |> Enum.sort()

        assert matched(filter, tenant) == in_memory,
               "SQL and in-memory disagreed on #{inspect(filter)}"
      end
    end
  end
end
