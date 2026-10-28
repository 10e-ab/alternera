defmodule AlterneraProxy.Proxy.ExchangeTraceTest do
  @moduledoc """
  `Proxy.ExchangeTrace`: the exchanges of one trace (`Proxy.TraceContext`),
  read within 60 minutes of the exchange in hand, and nested by
  `parent_exchange_id`.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers, only: [create_tenant: 0]

  alias AlterneraProxy.Partition.UUIDv7
  alias AlterneraProxy.Proxy.ExchangeTrace
  alias AlterneraProxy.Proxy.HttpExchange

  @adopted "4bf92f35-77b3-4da6-a3ce-929d0e0e4736"

  defp seed(tenant, attrs) do
    base = %{
      tenant_id: tenant.id,
      method: "GET",
      url: "https://api.example.com/#{System.unique_integer([:positive])}",
      status_code: 200,
      request_headers: %{},
      response_headers: %{},
      response_time_us: 1_000,
      client_ip: "127.0.0.1",
      requested_at: DateTime.utc_now()
    }

    HttpExchange
    |> Ash.Changeset.for_create(:create, Map.merge(base, attrs))
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  # A client exchange whose pipeline made a call, whose own pipeline made
  # another: the trace is the client exchange's id.
  defp chain(tenant) do
    root = seed(tenant, %{url: "https://api.example.com/root"})
    hop1 = seed(tenant, %{trace_id: root.id, parent_exchange_id: root.id})
    hop2 = seed(tenant, %{trace_id: root.id, parent_exchange_id: hop1.id})
    {root, hop1, hop2}
  end

  # An id N minutes away from now, as a UUIDv7.
  defp id_at(minutes),
    do: DateTime.utc_now() |> DateTime.add(minutes * 60, :second) |> UUIDv7.from_datetime()

  describe "window/1" do
    test "60 minutes either side of the exchange's time, as an id range" do
      id = Uniq.UUID.uuid7()
      {:ok, at} = UUIDv7.to_datetime(id)

      assert {:ok, {from, to}} = ExchangeTrace.window(id)
      assert ExchangeTrace.window_minutes() == 60

      {:ok, from_at} = UUIDv7.to_datetime(from)
      {:ok, to_at} = UUIDv7.to_datetime(to)
      assert DateTime.diff(at, from_at, :second) in 3599..3600
      assert DateTime.diff(to_at, at, :second) in 3599..3600
      assert from < id and id < to
    end

    test "an id that is not a UUIDv7 is an error" do
      assert ExchangeTrace.window("not-an-id") == :error
    end
  end

  describe "members/3" do
    test "every member, oldest first, the root included" do
      tenant = create_tenant()
      {root, hop1, hop2} = chain(tenant)
      _other = seed(tenant, %{})

      assert {:ok, %{rows: rows, more?: false}} =
               ExchangeTrace.members(tenant.id, root.id, around: hop1.id)

      assert Enum.map(rows, & &1.id) == [root.id, hop1.id, hop2.id]
    end

    test "only within 60 minutes of the exchange in hand" do
      tenant = create_tenant()
      {root, _hop1, _hop2} = chain(tenant)

      assert {:ok, %{rows: [_, _, _]}} =
               ExchangeTrace.members(tenant.id, root.id, around: id_at(59))

      assert {:ok, %{rows: []}} = ExchangeTrace.members(tenant.id, root.id, around: id_at(-180))
      assert {:ok, %{rows: []}} = ExchangeTrace.members(tenant.id, root.id, around: id_at(180))
    end

    test "an adopted trace's members, none of them its root" do
      tenant = create_tenant()
      a = seed(tenant, %{trace_id: @adopted})
      b = seed(tenant, %{trace_id: @adopted, parent_exchange_id: a.id})

      assert {:ok, %{rows: rows}} = ExchangeTrace.members(tenant.id, @adopted, around: b.id)
      assert Enum.map(rows, & &1.id) == [a.id, b.id]
    end

    test "another tenant's rows are not members" do
      tenant = create_tenant()
      other = create_tenant()
      mine = seed(tenant, %{trace_id: @adopted})
      seed(other, %{trace_id: @adopted})

      assert {:ok, %{rows: [_one]}} = ExchangeTrace.members(tenant.id, @adopted, around: mine.id)
    end

    test "capped, and says so" do
      tenant = create_tenant()
      rows = for _ <- 1..4, do: seed(tenant, %{trace_id: @adopted})

      assert {:ok, %{rows: read, more?: true}} =
               ExchangeTrace.members(tenant.id, @adopted, around: hd(rows).id, limit: 3)

      assert length(read) == 3
    end

    test "every query it builds carries both ends of the window" do
      {:ok, {from, to} = window} = ExchangeTrace.window(Uniq.UUID.uuid7())
      query = ExchangeTrace.members_query(Ecto.UUID.generate(), @adopted, window, 10)

      assert inspect(query.filter) =~ from
      assert inspect(query.filter) =~ to
    end

    test "a read without :around is refused" do
      assert_raise KeyError, fn -> ExchangeTrace.members(Ecto.UUID.generate(), @adopted, []) end
    end

    @tag :capture_log
    test "an :around that is not a UUIDv7 reads nothing" do
      assert {:error, :invalid_around} =
               ExchangeTrace.members(Ecto.UUID.generate(), @adopted, around: "nope")
    end
  end

  describe "count/3" do
    test "the number of members within the window" do
      tenant = create_tenant()
      {root, _hop1, hop2} = chain(tenant)

      assert ExchangeTrace.count(tenant.id, root.id, around: hop2.id) == 3
      assert ExchangeTrace.count(tenant.id, root.id, around: id_at(-180)) == 0
      assert ExchangeTrace.count(tenant.id, Uniq.UUID.uuid7(), around: root.id) == 0
    end
  end

  describe "tree/1" do
    test "members nest by parent_exchange_id" do
      tenant = create_tenant()
      {root, hop1, hop2} = chain(tenant)
      {:ok, %{rows: rows}} = ExchangeTrace.members(tenant.id, root.id, around: root.id)

      assert [%{exchange: %{id: root_id}, orphan?: false, children: [node1]}] =
               ExchangeTrace.tree(rows)

      assert root_id == root.id
      assert %{exchange: %{id: id1}, children: [%{exchange: %{id: id2}, children: []}]} = node1
      assert {id1, id2} == {hop1.id, hop2.id}
    end

    test "a call whose parent is gone is a top-level node, marked" do
      tenant = create_tenant()
      gone = Uniq.UUID.uuid7()
      call = seed(tenant, %{trace_id: gone, parent_exchange_id: gone})
      {:ok, %{rows: rows}} = ExchangeTrace.members(tenant.id, gone, around: call.id)

      assert [%{exchange: %{id: id}, orphan?: true, children: []}] = ExchangeTrace.tree(rows)
      assert id == call.id
    end

    test "an adopted trace's separate client requests are separate roots" do
      tenant = create_tenant()
      a = seed(tenant, %{trace_id: @adopted})
      b = seed(tenant, %{trace_id: @adopted})
      {:ok, %{rows: rows}} = ExchangeTrace.members(tenant.id, @adopted, around: a.id)

      assert ExchangeTrace.tree(rows) |> Enum.map(& &1.exchange.id) == [a.id, b.id]
    end
  end
end
