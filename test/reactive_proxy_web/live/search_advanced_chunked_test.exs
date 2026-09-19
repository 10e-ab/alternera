defmodule ReactiveProxyWeb.SearchAdvancedChunkedTest do
  @moduledoc """
  Advanced search chunks on the same trigger as the simple form: a text scan.
  The gate used to read only the simple filter map, which the condition tree
  never fills, so an advanced `contains` on URL, headers, query params or a
  body ran as one statement under the 65 s watchdog and never offered
  "Search deeper". Indexed conditions stay single queries.
  """
  use ReactiveProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Search.QueryEncoder

  setup do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "search-adv-chunk-#{System.unique_integer([:positive])}@test.com",
        current_tenant_id: tenant.id
      })

    {:ok, user: user, tenant: tenant}
  end

  test "a URL contains condition runs the chunked scan", %{conn: conn, user: user, tenant: tenant} do
    exchange(tenant, "https://adv-chunk.example.test/one")
    exchange(tenant, "https://adv-chunk.example.test/two")

    query =
      tree([%{"field" => "url", "operator" => "contains", "value" => "adv-chunk.example.test"}])

    {:ok, view, _html} = live(log_in_user(conn, user), search_path(query))

    await(view, fn html -> html =~ "Searched all" end)
    html = render(view)
    assert html =~ "Searched all"
    assert html =~ "adv-chunk.example.test/one"
    assert html =~ "adv-chunk.example.test/two"
  end

  test "an indexed condition stays a single query", %{conn: conn, user: user, tenant: tenant} do
    exchange(tenant, "https://adv-single.example.test/one")

    query = tree([%{"field" => "status_code", "operator" => "eq", "value" => "200"}])
    {:ok, view, _html} = live(log_in_user(conn, user), search_path(query))

    await(view, fn html -> html =~ "adv-single.example.test/one" end)
    html = render(view)
    assert html =~ "adv-single.example.test/one"
    refute html =~ "Searched all"
    refute html =~ "rows scanned"
  end

  # `@initial_chunk_size` is 25_000, so the boundary query only finds a row —
  # and a second chunk only happens — past that many rows for the tenant. The
  # ONE matching row is the oldest, which puts it exactly on the boundary
  # millisecond that both chunks claim.
  @tag timeout: 120_000
  test "a scan past the chunk size runs more than one chunk and reports each row once",
       %{conn: conn, user: user, tenant: tenant} do
    boundary = exchange(tenant, "https://chunk-dup.example.test/boundary")

    # Strictly older than every filler, so it is the 25_001st newest row.
    Process.sleep(5)
    insert_filler_rows(tenant, 25_000)

    query =
      tree([%{"field" => "url", "operator" => "contains", "value" => "chunk-dup.example.test"}])

    {:ok, view, _html} = live(log_in_user(conn, user), search_path(query))

    await(view, fn html -> html =~ "Searched all" end)

    assigns = :sys.get_state(view.pid).socket.assigns

    # Without the boundary decode the first chunk reports itself as the last
    # one and the scan is a single unbounded pass.
    assert assigns.current_chunk_index > 1,
           "expected more than one chunk, got #{assigns.current_chunk_index}"

    ids = Enum.map(assigns.accumulated_results, & &1.id)

    assert ids == Enum.uniq(ids),
           "the boundary row was accumulated #{length(ids)} times: #{inspect(ids)}"

    assert boundary.id in ids
  end

  # 25k rows through Ash would dominate the test; every column this leaves out
  # either has a database default or is nullable.
  defp insert_filler_rows(tenant, count) do
    {:ok, tenant_uuid} = Ecto.UUID.dump(tenant.id)

    ReactiveProxy.Repo.query!(
      """
      INSERT INTO http_exchanges (tenant_id, method, url)
      SELECT $1::uuid, 'GET', 'https://filler.example.test/' || g
      FROM generate_series(1, $2::int) g
      """,
      [tenant_uuid, count],
      timeout: 60_000
    )
  end

  defp tree(conditions) do
    %{
      "combinator" => "and",
      "not" => false,
      "enabled" => true,
      "conditions" => Enum.map(conditions, &Map.put(&1, "enabled", true)),
      "groups" => []
    }
  end

  defp search_path(query) do
    "/search?search_tab=advanced&time_range=60&advanced_query=" <>
      URI.encode_www_form(QueryEncoder.encode(query))
  end

  defp exchange(tenant, url) do
    ReactiveProxy.Proxy.HttpExchange
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      method: "GET",
      url: url,
      status_code: 200,
      response_time_us: 1_000,
      client_ip: "127.0.0.1",
      request_headers: %{"user-agent" => "test-client"},
      response_headers: %{"content-type" => "application/json"},
      requested_at: DateTime.utc_now(),
      responded_at: DateTime.utc_now()
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  # Results and the scan status land asynchronously.
  defp await(view, pred, tries \\ 100) do
    cond do
      pred.(render(view)) ->
        :ok

      tries == 0 ->
        :ok

      true ->
        Process.sleep(20)
        await(view, pred, tries - 1)
    end
  end
end
