defmodule AlterneraProxy.Proxy.HttpExchangeDbRecordTest do
  @moduledoc """
  `HttpExchangeRecorder.attrs_to_db_record/3` leaves out the columns that
  carry no value, so the insert writes their DEFAULT: a nil where the
  default is NULL, an empty map where it is `'{}'`. That is only the same
  row while the recorder's list of columns with a default matches the
  table, which the first test checks against the migrated schema.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Proxy.HttpExchangeRecorder
  alias AlterneraProxy.Proxy.RecordingRetry
  alias AlterneraProxy.Repo

  test "the recorder's columns with a default are the table's" do
    %{rows: rows} =
      Repo.query!(
        "SELECT column_name FROM information_schema.columns " <>
          "WHERE table_name = 'http_exchanges' AND column_default IS NOT NULL"
      )

    table = rows |> Enum.map(fn [column] -> column end) |> Enum.sort()
    recorder = HttpExchangeRecorder.columns_with_default() |> Enum.map(&to_string/1)

    assert Enum.sort(recorder) == table
  end

  test "a nil or an empty map is left out, a nil for a column with a default is kept" do
    record =
      HttpExchangeRecorder.attrs_to_db_record(
        %{
          method: "GET",
          forwarded_url: nil,
          query_params: %{},
          request_headers: %{"accept" => "*/*"},
          upstream_protocol: nil,
          termination: nil
        },
        Uniq.UUID.uuid7(),
        DateTime.utc_now()
      )

    refute Map.has_key?(record, :forwarded_url)
    refute Map.has_key?(record, :termination)
    refute Map.has_key?(record, :query_params)
    assert record.request_headers == %{"accept" => "*/*"}
    assert Map.has_key?(record, :upstream_protocol) and record.upstream_protocol == nil
  end

  test "a nil trace_id is left out; a trace_id is dumped like the other ids" do
    trace_id = Uniq.UUID.uuid7()
    now = DateTime.utc_now()

    untraced =
      HttpExchangeRecorder.attrs_to_db_record(
        %{method: "GET", trace_id: nil},
        Uniq.UUID.uuid7(),
        now
      )

    traced =
      HttpExchangeRecorder.attrs_to_db_record(
        %{method: "GET", trace_id: trace_id},
        Uniq.UUID.uuid7(),
        now
      )

    refute Map.has_key?(untraced, :trace_id)
    assert traced.trace_id == Ecto.UUID.dump!(trace_id)
  end

  test "rows whose keys differ insert in one batch and read back as the full rows would" do
    tenant = create_tenant(%{})
    now = DateTime.utc_now()
    base = %{method: "GET", url: "https://upstream.test/", tenant_id: tenant.id}

    with_values = Uniq.UUID.uuid7()
    without = Uniq.UUID.uuid7()

    rows = [
      HttpExchangeRecorder.attrs_to_db_record(
        Map.merge(base, %{
          forwarded_url: "https://elsewhere.test/",
          termination: :client_reset,
          query_params: %{"a" => "1"}
        }),
        with_values,
        now
      ),
      HttpExchangeRecorder.attrs_to_db_record(
        Map.merge(base, %{forwarded_url: nil, termination: nil, query_params: %{}}),
        without,
        now
      )
    ]

    assert {:ok, 2} = RecordingRetry.insert_classified("http_exchanges", rows, repo: Repo)

    %{rows: read} =
      Repo.query!(
        "SELECT id, forwarded_url, termination, query_params, metadata, direction " <>
          "FROM http_exchanges WHERE id = ANY($1)",
        [[Ecto.UUID.dump!(with_values), Ecto.UUID.dump!(without)]]
      )

    by_id = Map.new(read, fn [id | rest] -> {Ecto.UUID.load!(id), rest} end)

    assert by_id[with_values] ==
             ["https://elsewhere.test/", "client_reset", %{"a" => "1"}, %{}, "forward"]

    assert by_id[without] == [nil, nil, %{}, %{}, "forward"]
  end
end
