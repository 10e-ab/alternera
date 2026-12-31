defmodule Alternera.Proxy.RecordingCopyTest do
  @moduledoc """
  `RecordingCopy` writes the rows `insert_all` would, and the batches it does
  not take reach the table through `RecordingRetry.insert_classified/3`.
  """
  use Alternera.DataCase, async: true

  @moduletag :use_traffic_repo

  import Alternera.TestHelpers, only: [create_tenant: 1]
  import ExUnit.CaptureLog

  alias Alternera.Proxy.HttpExchangeRecorder
  alias Alternera.Proxy.RecordingCopy
  alias Alternera.Proxy.RecordingRetry
  alias Alternera.TrafficRepo

  @table "http_exchanges"

  setup do
    %{tenant: create_tenant(%{})}
  end

  test "stores the row insert_all stores, for rows whose columns differ", %{tenant: tenant} do
    extras = [
      %{},
      %{termination: :client_reset, query_params: %{"a" => "1", "b" => ["x", "y"]}},
      %{
        applied_pipeline_ids: [Uniq.UUID.uuid7(), Uniq.UUID.uuid7()],
        request_headers: %{"accept" => "*/*", "x-name" => "åäö \\ \t\n"},
        status_code: 200,
        response_binary_body: <<0, 255, 10>>,
        metadata: %{"nested" => %{"list" => [1, nil, true]}}
      },
      %{response_text_body: "line\r\n\\N", retry_count: 3, upstream_protocol: nil}
    ]

    rows = for extra <- extras, do: row(tenant, extra)

    assert {:ok, 4} = RecordingCopy.insert(TrafficRepo, @table, rows)
    copied = stored(rows)
    assert length(copied) == 4

    TrafficRepo.query!("DELETE FROM http_exchanges WHERE tenant_id = $1", [dump(tenant.id)])
    assert {4, _} = TrafficRepo.insert_all(@table, rows)
    assert stored(rows) == copied
  end

  test "every default but those a row always carries is a constant" do
    %{rows: rows} =
      TrafficRepo.query!(
        "SELECT column_name, column_default FROM information_schema.columns " <>
          "WHERE table_name = $1 AND table_schema = current_schema() " <>
          "AND column_default IS NOT NULL",
        [@table]
      )

    computed =
      for [name, default] <- rows, default =~ ~r/\(|CURRENT_|LOCALTIME/, do: name

    assert Enum.sort(computed) == Enum.sort(RecordingCopy.always_set())
  end

  test "a row that lacks an always-set column, or has an unknown one, is not written",
       %{tenant: tenant} do
    good = row(tenant)

    for bad <- [Map.delete(row(tenant), :created_at), Map.put(row(tenant), :no_such_column, 1)] do
      assert :not_written = RecordingCopy.insert(TrafficRepo, @table, [good, bad])
    end

    assert stored([good]) == []
  end

  test "nothing is written for a caller in a transaction", %{tenant: tenant} do
    row = row(tenant)

    assert {:ok, :not_written} =
             TrafficRepo.transaction(fn -> RecordingCopy.insert(TrafficRepo, @table, [row]) end)
  end

  test "a duplicate refuses the batch, and the insert stores the others", %{tenant: tenant} do
    [first | _] = rows = for _ <- 1..3, do: row(tenant)
    assert {:ok, 1} = RecordingCopy.insert(TrafficRepo, @table, [first])

    assert {:error, %Postgrex.Error{postgres: %{code: :unique_violation}}} =
             RecordingCopy.insert(TrafficRepo, @table, rows)

    assert length(stored(rows)) == 1

    assert {:ok, 2} = RecordingRetry.insert_classified(@table, rows, copy_min_rows: 1)
    assert length(stored(rows)) == 3
  end

  test "a rejected row is still classified by the insert", %{tenant: tenant} do
    rows = [row(tenant), %{row(tenant) | method: nil}]

    capture_log(fn ->
      assert {:error, :poison, %Postgrex.Error{}} =
               RecordingRetry.insert_classified(@table, rows, copy_min_rows: 1)
    end)

    assert stored(rows) == []
  end

  test "a value that cannot be encoded is repaired as it was", %{tenant: tenant} do
    rows = [row(tenant), row(tenant, %{query_params: %{"q" => "caf\xE9"}})]

    capture_log(fn ->
      assert {:ok, 2} = RecordingRetry.insert_classified(@table, rows, copy_min_rows: 1)
    end)

    assert length(stored(rows)) == 2
  end

  test "a refused value or a duplicate does not make the catalog be read again",
       %{tenant: tenant} do
    good = row(tenant)
    assert {:ok, 1} = RecordingCopy.insert(TrafficRepo, @table, [good])
    kept = :persistent_term.get({RecordingCopy, TrafficRepo, @table})

    for bad <- [
          good,
          %{row(tenant) | method: nil},
          row(tenant, %{query_params: %{"q" => "caf\xE9"}}),
          row(tenant, %{query_params: %{"q" => "a\0b"}})
        ] do
      assert {:error, _} = RecordingCopy.insert(TrafficRepo, @table, [bad])
      assert :persistent_term.get({RecordingCopy, TrafficRepo, @table}) == kept
    end
  end

  test "a database that is out of room does not make the catalog be read again",
       %{tenant: tenant} do
    assert {:ok, 1} = RecordingCopy.insert(TrafficRepo, @table, [row(tenant)])
    key = {RecordingCopy, TrafficRepo, @table}
    target = :persistent_term.get(key)
    old = %{target | read_at: System.monotonic_time(:millisecond) - 120_000}

    for {code, kept?} <- [{"53100", true}, {"57014", true}, {"40001", true}, {"42703", false}] do
      # COPY from a statement that raises the code, in place of the table's.
      raise_it = "DO $$ BEGIN RAISE EXCEPTION 'refused' USING ERRCODE = '#{code}'; END $$"
      :persistent_term.put(key, %{old | statement: raise_it})

      assert {:error, %Postgrex.Error{postgres: %{pg_code: ^code}}} =
               RecordingCopy.insert(TrafficRepo, @table, [row(tenant)])

      assert :persistent_term.get(key, nil) != nil == kept?
    end

    :persistent_term.put(key, target)
  end

  test "a row with pipeline ids and a byte that is not UTF-8 is stored, ids intact",
       %{tenant: tenant} do
    ids = [Uniq.UUID.uuid7(), Ecto.UUID.generate()]
    bad = row(tenant, %{applied_pipeline_ids: ids, query_params: %{"q" => "caf\xE9"}})

    for {rows, opts} <- [{[row(tenant), bad], [copy_min_rows: 1]}, {[%{bad | id: new_id()}], []}] do
      count = length(rows)
      assert {:ok, ^count} = RecordingRetry.insert_classified(@table, rows, opts)

      assert %{rows: [[stored_ids, %{"q" => "caf\\xE9"}]]} =
               TrafficRepo.query!(
                 "SELECT applied_pipeline_ids, query_params FROM http_exchanges WHERE id = $1",
                 [List.last(rows).id]
               )

      assert Enum.map(stored_ids, &Ecto.UUID.load!/1) == ids
    end
  end

  test "a column that comes or goes is read again after one batch", %{tenant: tenant} do
    assert {:ok, 1} = RecordingCopy.insert(TrafficRepo, @table, [row(tenant)])

    # What a migration under a running node leaves: a kept column that is gone.
    key = {RecordingCopy, TrafficRepo, @table}
    target = :persistent_term.get(key)
    broken = String.replace(target.statement, ~s("method"), ~s("gone"))
    :persistent_term.put(key, %{target | statement: broken})

    # Read a moment ago: kept, and the insert takes the batches.
    assert {:ok, 1} = RecordingRetry.insert_classified(@table, [row(tenant)], copy_min_rows: 1)
    assert :persistent_term.get(key).statement == broken

    a_minute_ago = System.monotonic_time(:millisecond) - 60_000
    :persistent_term.put(key, %{target | statement: broken, read_at: a_minute_ago})

    assert {:ok, 1} = RecordingRetry.insert_classified(@table, [row(tenant)], copy_min_rows: 1)
    assert {:ok, 1} = RecordingCopy.insert(TrafficRepo, @table, [row(tenant)])
    assert :persistent_term.get(key).statement == target.statement
  end

  test "COPY is used from copy_min_rows on, and not without the option", %{tenant: tenant} do
    assert statements(tenant, 3, copy_min_rows: 3) =~ "COPY"
    refute statements(tenant, 2, copy_min_rows: 3) =~ "COPY"
    refute statements(tenant, 3, []) =~ "COPY"
  end

  # The statements this process ran to insert `count` rows.
  defp statements(tenant, count, opts) do
    test = self()
    handler = "recording-copy-#{System.unique_integer()}"

    :telemetry.attach(
      handler,
      [:alternera, :traffic_repo, :query],
      fn _event, _measurements, %{query: query}, _config ->
        if self() == test, do: send(test, {:ran, query})
      end,
      nil
    )

    rows = for _ <- 1..count, do: row(tenant)
    assert {:ok, ^count} = RecordingRetry.insert_classified(@table, rows, opts)
    :telemetry.detach(handler)
    collect("")
  end

  defp collect(seen) do
    receive do
      {:ran, query} -> collect(seen <> query <> "\n")
    after
      0 -> seen
    end
  end

  defp row(tenant, attrs \\ %{}) do
    now = DateTime.utc_now()

    %{method: "GET", url: "https://upstream.test/", tenant_id: tenant.id, requested_at: now}
    |> Map.merge(attrs)
    |> HttpExchangeRecorder.attrs_to_db_record(Uniq.UUID.uuid7(), now)
  end

  defp stored(rows) do
    TrafficRepo.query!(
      "SELECT row_to_json(e)::text FROM http_exchanges e WHERE id = ANY($1) ORDER BY id",
      [Enum.map(rows, & &1.id)]
    ).rows
  end

  defp new_id, do: dump(Uniq.UUID.uuid7())
  defp dump(id), do: Ecto.UUID.dump!(id)
end
