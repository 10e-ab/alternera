defmodule AlterneraProxyWeb.Search.ResultCacheTest do
  @moduledoc """
  The ETS side of the Search page's results cache: keys, the two objects a
  type is stored as, the last-type marker, and the row caps.
  """

  # async: false — the cache is one named, public ETS table, and the
  # server-wide cap evicts across every user in it, so a test that lowers the
  # cap would evict what an async sibling just wrote.
  use ExUnit.Case, async: false

  alias AlterneraProxyWeb.Search.ResultCache

  setup do
    ResultCache.init_cache()
    :ok
  end

  defp key(user \\ "user-#{System.unique_integer([:positive])}", tab \\ "tab-a"),
    do: ResultCache.key(%{id: user}, "tenant-1", tab)

  defp snapshot(rows, buckets \\ %{}) do
    %{
      assigns: %{
        filters: %{"url" => "shop"},
        search_mode: "simple",
        accumulated_results: Enum.map(1..rows, &%{id: &1}),
        timeline_buckets: buckets
      },
      url_params: %{"url" => "shop"},
      rows: rows,
      cached_at: System.monotonic_time()
    }
  end

  test "an unusable key reads and writes nothing" do
    assert ResultCache.key(%{id: "u"}, "t", nil) == nil
    assert ResultCache.key(%{id: "u"}, nil, "tab") == nil
    assert ResultCache.key(nil, "t", "tab") == nil
    assert ResultCache.key(%{id: "u"}, "t", String.duplicate("x", 65)) == nil
    assert ResultCache.put(nil, "http", snapshot(1)) == :ok
    assert ResultCache.fetch(nil) == %{snapshots: %{}, last_type: nil}
  end

  test "a put comes back whole, with its buckets and as the last type" do
    key = key()
    buckets = %{"requests" => %{buckets: [%{count: 1}], complete: true, init: %{}}}
    :ok = ResultCache.put(key, "http", snapshot(3, buckets))

    assert %{snapshots: %{"http" => found}, last_type: "http"} = ResultCache.fetch(key)
    assert found.rows == 3
    assert found.url_params == %{"url" => "shop"}
    assert found.assigns.timeline_buckets == buckets
    assert length(found.assigns.accumulated_results) == 3
  end

  test "put_chart replaces the buckets and leaves the rows, and needs the rows to exist" do
    key = key()
    :ok = ResultCache.put(key, "http", snapshot(2))
    new_buckets = %{"bytes" => %{buckets: [], complete: true, init: %{}}}
    :ok = ResultCache.put_chart(key, "http", new_buckets)

    assert %{snapshots: %{"http" => found}} = ResultCache.fetch(key)
    assert found.rows == 2
    assert found.assigns.timeline_buckets == new_buckets

    # A chart for a type with no results is not stored, and is not a type.
    :ok = ResultCache.put_chart(key, "ssl_errors", new_buckets)
    assert %{snapshots: snapshots} = ResultCache.fetch(key)
    refute Map.has_key?(snapshots, "ssl_errors")
  end

  test "put_last_type marks a type without touching its rows" do
    key = key()
    :ok = ResultCache.put(key, "http", snapshot(1))
    :ok = ResultCache.put(key, "websocket_messages", snapshot(1))
    assert %{last_type: "websocket_messages"} = ResultCache.fetch(key)

    :ok = ResultCache.put_last_type(key, "http")
    assert %{last_type: "http", snapshots: snapshots} = ResultCache.fetch(key)
    assert Map.keys(snapshots) |> Enum.sort() == ["http", "websocket_messages"]
  end

  test "keys are per user, tenant and browser tab" do
    user = "user-#{System.unique_integer([:positive])}"
    key = ResultCache.key(%{id: user}, "tenant-1", "tab-a")
    :ok = ResultCache.put(key, "http", snapshot(1))

    assert ResultCache.fetch(ResultCache.key(%{id: user}, "tenant-1", "tab-b")).snapshots == %{}
    assert ResultCache.fetch(ResultCache.key(%{id: user}, "tenant-2", "tab-a")).snapshots == %{}

    assert ResultCache.fetch(ResultCache.key(%{id: "other"}, "tenant-1", "tab-a")).snapshots ==
             %{}
  end

  test "delete drops one type, drop the key, drop_tab every tenant of a tab" do
    user = "user-#{System.unique_integer([:positive])}"
    key1 = ResultCache.key(%{id: user}, "tenant-1", "tab-a")
    key2 = ResultCache.key(%{id: user}, "tenant-2", "tab-a")
    :ok = ResultCache.put(key1, "http", snapshot(1))
    :ok = ResultCache.put(key1, "ssl_errors", snapshot(1))
    :ok = ResultCache.put(key2, "http", snapshot(1))

    :ok = ResultCache.delete(key1, "http")
    assert Map.keys(ResultCache.fetch(key1).snapshots) == ["ssl_errors"]

    :ok = ResultCache.drop(key1)
    assert ResultCache.fetch(key1).snapshots == %{}
    assert Map.keys(ResultCache.fetch(key2).snapshots) == ["http"]

    :ok = ResultCache.drop_tab(user, "tab-a")
    assert ResultCache.fetch(key2).snapshots == %{}
  end

  test "the per-user cap evicts that user's least recently written type, never the one written" do
    key = key()
    :ok = ResultCache.put(key, "http", snapshot(6), max_rows_per_user: 10)
    :ok = ResultCache.put(key, "ssl_errors", snapshot(3), max_rows_per_user: 10)
    # 9 rows fit; no read in between, since a read touches every entry.
    :ok = ResultCache.put(key, "websocket_messages", snapshot(4), max_rows_per_user: 10)
    snapshots = ResultCache.fetch(key).snapshots
    # 6 + 3 + 4 = 13 over 10: http, the least recent, goes; 7 then fits.
    assert Map.keys(snapshots) |> Enum.sort() == ["ssl_errors", "websocket_messages"]
  end

  test "the server-wide cap evicts across users and is logged" do
    key_a = key("user-a-#{System.unique_integer([:positive])}")
    key_b = key("user-b-#{System.unique_integer([:positive])}")
    :ok = ResultCache.put(key_a, "http", snapshot(5), max_rows_total: 1_000_000)

    # The test build logs at :none; the warning is the point here.
    previous_level = Logger.level()
    Logger.configure(level: :warning)
    on_exit(fn -> Logger.configure(level: previous_level) end)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        :ok = ResultCache.put(key_b, "http", snapshot(5), max_rows_total: 8)
      end)

    assert log =~ "server-wide cap of 8 rows reached"
    assert ResultCache.fetch(key_a).snapshots == %{}
    assert Map.keys(ResultCache.fetch(key_b).snapshots) == ["http"]
  end
end
