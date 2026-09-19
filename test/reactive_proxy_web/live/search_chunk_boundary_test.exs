defmodule ReactiveProxyWeb.SearchChunkBoundaryTest do
  @moduledoc """
  The chunked scan's boundary arithmetic, at the seam between two chunks.

  `find_chunk_lower_boundary/4` reads the id `chunk_size` rows back and decodes
  its UUIDv7 timestamp; that timestamp becomes the next chunk's upper bound.
  Two things were wrong and both are invisible until a search actually spans
  more than one chunk:

    * The boundary query is SCHEMALESS, so without `type(e.id, :binary_id)` it
      returned the raw 16-byte binary, `UUIDv7.to_datetime/1` refused it, and
      the nil that fell out reads as "last chunk — scan everything remaining".
      Adaptive chunking therefore never chunked.
    * Chunks OVERLAP by one millisecond. The next chunk's upper bound is this
      chunk's lower boundary, and that bound has millisecond precision, so
      every row written in the boundary millisecond sits inside both windows
      and was accumulated twice.

  The fixture puts the matching rows exactly ON the boundary millisecond so the
  overlap is guaranteed rather than incidental: 25,000 non-matching filler rows
  (one per millisecond) sit above `@hits` matching rows that share a single
  millisecond, which lands the row at the chunk-size offset inside that group.

  Both assertions are load-bearing, and both were checked against the broken
  code: without the decode fix the scan stops after one chunk and reads exactly
  25,000 rows; without the dedup it reports 10 results instead of 5.
  """
  use ReactiveProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Repo
  alias ReactiveProxy.Search.QueryEncoder
  alias ReactiveProxy.UUIDv7TestHelper

  # `@initial_chunk_size` in SearchLive. The test does not read it — it asserts
  # that MORE than one chunk's worth was scanned, so it stays honest if the
  # constant changes, as long as the filler count still exceeds it.
  @filler 25_000
  @hits 5
  @marker "chunk-boundary.example.test"

  setup do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "search-chunk-#{System.unique_integer([:positive])}@test.com",
        current_tenant_id: tenant.id
      })

    {:ok, user: user, tenant: tenant}
  end

  test "a scan that spans two chunks advances the boundary and counts each row once",
       %{conn: conn, user: user, tenant: tenant} do
    seed(tenant)

    query = tree([%{"field" => "url", "operator" => "contains", "value" => @marker}])
    {:ok, view, _html} = live(log_in_user(conn, user), search_path(query))

    await(view, fn html -> html =~ "Searched all" end)
    {scanned, results} = scan_status(render(view))

    # More than one chunk ran: a single chunk scans exactly @filler rows, and a
    # nil boundary is what used to end the scan there.
    assert scanned > @filler,
           "expected the scan to continue past the first chunk, got ~#{scanned} rows scanned"

    # Every matching row sits in the boundary millisecond, so each one is
    # returned by BOTH chunks. Counting them once is the dedup.
    assert results == @hits,
           "expected #{@hits} results, got #{results} — boundary rows counted twice?"
  end

  # Ids carry the timestamps the chunk boundary is computed from, so they are
  # placed explicitly rather than left to `uuidv7()`. The matching rows share
  # one millisecond; the filler above them takes one millisecond each, which
  # keeps any single millisecond far below a chunk and the boundary advancing.
  defp seed(tenant) do
    boundary = DateTime.utc_now() |> DateTime.add(-30, :minute) |> DateTime.truncate(:millisecond)

    hits =
      for i <- 1..@hits,
          do: row(tenant, boundary, "https://#{@marker}/hit/#{i}")

    filler =
      for i <- 1..@filler,
          do:
            row(
              tenant,
              DateTime.add(boundary, i, :millisecond),
              "https://filler.example.test/#{i}"
            )

    (hits ++ filler)
    |> Enum.chunk_every(5_000)
    |> Enum.each(&Repo.insert_all("http_exchanges", &1))
  end

  defp row(tenant, %DateTime{} = at, url) do
    naive = at |> DateTime.to_naive() |> NaiveDateTime.truncate(:second)

    %{
      id: at |> UUIDv7TestHelper.uuid7_from_datetime() |> Ecto.UUID.dump!(),
      tenant_id: Ecto.UUID.dump!(tenant.id),
      method: "GET",
      url: url,
      status_code: 200,
      requested_at: naive,
      created_at: naive,
      rules_applied: false
    }
  end

  # "Searched all ~75,000 rows. 5 results found."
  defp scan_status(html) do
    [_, scanned, results] =
      Regex.run(~r/Searched all ~([\d,]+) rows\.\s*([\d,]+) results found/, html)

    {to_int(scanned), to_int(results)}
  end

  defp to_int(str), do: str |> String.replace(",", "") |> String.to_integer()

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

  # Results and the scan status land asynchronously.
  defp await(view, pred, tries \\ 200) do
    cond do
      pred.(render(view)) ->
        :ok

      tries == 0 ->
        flunk("the chunked scan never reported completion:\n" <> render(view))

      true ->
        Process.sleep(20)
        await(view, pred, tries - 1)
    end
  end
end
