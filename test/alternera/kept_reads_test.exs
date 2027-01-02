defmodule Alternera.KeptReadsTest do
  @moduledoc "What a cache read, answered again without the database."
  # async: false — what is kept, and whether the database is away, are the node's.
  use Alternera.DataCase, async: false

  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]
  import Alternera.TestHelpers
  import Ecto.Query

  alias Alternera.KeptReads
  alias Alternera.Repo

  setup do
    raise_module_level(KeptReads, :error)
    KeptReads.keep(true)

    on_exit(fn ->
      Repo.wait_for_connection(true)
      KeptReads.keep(false)
    end)

    %{tenant: create_tenant()}
  end

  # Nothing may be asked: what the test's own connection would answer is a
  # wrong answer here.
  defp away(fun) do
    Repo.wait_for_connection(false)
    test = self()

    :telemetry.attach(
      "kept-reads",
      [:alternera, :repo, :query],
      fn _event, _measured, %{query: query}, _config ->
        if self() == test, do: send(test, {:queried, query})
      end,
      nil
    )

    try do
      fun.()
    after
      :telemetry.detach("kept-reads")
      Repo.wait_for_connection(true)
      refute_received {:queried, _query}
    end
  end

  defp names(id), do: Repo.all(from t in "tenants", where: t.id == ^dump(id), select: t.name)
  defp dump(id), do: Ecto.UUID.dump!(id)

  test "a read is answered as it last was, without the database", %{tenant: tenant} do
    read = fn -> KeptReads.read({:names, tenant.id}, fn -> names(tenant.id) end) end
    assert read.() == [tenant.name]

    Repo.update_all(from(t in "tenants", where: t.id == ^dump(tenant.id)), set: [name: "Later"])
    assert away(read) == [tenant.name]
    assert read.() == ["Later"]
    assert away(read) == ["Later"]
  end

  test "one, exists? and SQL of one's own are kept too", %{tenant: tenant} do
    query = from t in "tenants", where: t.id == ^dump(tenant.id), select: t.name

    read = fn ->
      KeptReads.read({:each, tenant.id}, fn ->
        {:ok, %{rows: rows}} =
          Repo.read_sql("SELECT name FROM tenants WHERE id = $1", [dump(tenant.id)])

        {Repo.one(query), Repo.exists?(query), rows}
      end)
    end

    expected = {tenant.name, true, [[tenant.name]]}
    assert read.() == expected
    assert away(read) == expected
  end

  test "a query that was not made then fails, as it does without a database", %{tenant: tenant} do
    other = create_tenant()
    KeptReads.read({:names, tenant.id}, fn -> names(tenant.id) end)

    away(fn ->
      assert_raise DBConnection.ConnectionError, ~r/was not read while it was there/, fn ->
        KeptReads.read({:names, tenant.id}, fn -> names(other.id) end)
      end
    end)
  end

  test "a query at another time, or with its conditions in another order, is the same", ctx do
    id = dump(ctx.tenant.id)

    read = fn now, first? ->
      KeptReads.read({:at, ctx.tenant.id}, fn ->
        base = from t in "tenants", select: t.name

        query =
          if first?,
            do: base |> where([t], t.id == ^id) |> where([t], t.inserted_at < ^now),
            else: base |> where([t], t.inserted_at < ^now) |> where([t], t.id == ^id)

        Repo.all(query)
      end)
    end

    assert read.(DateTime.add(DateTime.utc_now(), 60), true) == [ctx.tenant.name]
    later = DateTime.add(DateTime.utc_now(), 3_600)
    assert away(fn -> read.(later, true) end) == [ctx.tenant.name]
    assert away(fn -> read.(later, false) end) == [ctx.tenant.name]
  end

  test "two queries that only their order tells apart are not taken for one another" do
    read = fn ->
      KeptReads.read({:order}, fn ->
        for params <- [[1, 2], [2, 1]] do
          Repo.read_sql("SELECT $1::int - $2::int", params)
        end
      end)
    end

    assert [{:ok, %{rows: [[-1]]}}, {:ok, %{rows: [[1]]}}] = read.()
    assert [{:error, %DBConnection.ConnectionError{}}, {:error, _}] = away(read)
  end

  test "a read that found no database keeps nothing, and what was kept answers", %{tenant: tenant} do
    lost = fn ->
      names(tenant.id)
      Repo.wait_for_connection(false)
      raise DBConnection.ConnectionError, "gone"
    end

    scope = {:names, tenant.id}

    fails = fn ->
      KeptReads.read(scope, fn -> KeptReads.through(fn -> {:all, nil, {"x", []}} end, lost) end)
    end

    assert_raise DBConnection.ConnectionError, fails
    refute KeptReads.kept?(scope)
    Repo.wait_for_connection(true)

    KeptReads.read(scope, fn -> names(tenant.id) end)

    half_way = fn ->
      if KeptReads.replaying?(),
        do: names(tenant.id),
        else: KeptReads.through(fn -> {:all, nil, {"x", []}} end, lost)
    end

    assert KeptReads.read(scope, half_way) == [tenant.name]
  end

  test "a read in a task of the read's belongs to it", %{tenant: tenant} do
    read = fn ->
      KeptReads.read({:task, tenant.id}, fn ->
        Task.await(Task.async(fn -> names(tenant.id) end))
      end)
    end

    assert read.() == [tenant.name]
    assert away(read) == [tenant.name]
  end

  test "a task that was started before the read is no part of it", %{tenant: tenant} do
    test = self()

    task =
      Task.async(fn ->
        receive do: (:ask -> send(test, {:answer, names(tenant.id)}))
        KeptReads.replaying?()
      end)

    scope = {:other, tenant.id}

    KeptReads.read(scope, fn ->
      send(task.pid, :ask)
      assert_receive {:answer, [_name]}
      Repo.read_sql("SELECT 1", [])
    end)

    refute Task.await(task)

    away(fn ->
      assert {:ok, _one} = KeptReads.read(scope, fn -> Repo.read_sql("SELECT 1", []) end)

      assert_raise DBConnection.ConnectionError, fn ->
        KeptReads.read(scope, fn -> names(tenant.id) end)
      end
    end)
  end

  test "a read in which the server refused a query replaces nothing", %{tenant: tenant} do
    good = fn -> names(tenant.id) end
    assert KeptReads.read({:names, tenant.id}, good) == [tenant.name]
    version = KeptReads.version()
    stopping = %Postgrex.Error{postgres: %{code: :admin_shutdown, message: "terminating"}}
    query = fn -> {:query, nil, {"SELECT 1", []}} end

    assert {:error, ^stopping} =
             KeptReads.read({:names, tenant.id}, fn ->
               KeptReads.through(query, fn -> {:error, stopping} end)
             end)

    assert {:error, ^stopping} =
             KeptReads.read({:names, tenant.id}, fn ->
               try do
                 KeptReads.through(query, fn -> raise stopping end)
               rescue
                 error -> {:error, error}
               end
             end)

    assert KeptReads.version() == version
    assert away(fn -> KeptReads.read({:names, tenant.id}, good) end) == [tenant.name]
  end

  test "what is dumped is taken up, and other tenants are forgotten", %{tenant: tenant} do
    other = create_tenant()
    for id <- [tenant.id, other.id], do: KeptReads.read({:names, id}, fn -> names(id) end)
    KeptReads.read({:names, tenant.id, "old"}, fn -> names(tenant.id) end)
    KeptReads.read({:names, tenant.id, "new"}, fn -> names(tenant.id) end)

    KeptReads.retain(:names, tenant.id, [["new"]])
    refute KeptReads.kept?({:names, tenant.id, "old"})
    assert KeptReads.kept?({:names, tenant.id, "new"})
    assert KeptReads.kept?({:names, tenant.id})

    KeptReads.forget_other_tenants(MapSet.new([tenant.id]))
    refute KeptReads.kept?({:names, other.id})

    dumped = KeptReads.dump()
    KeptReads.keep(false)
    refute KeptReads.kept?({:names, tenant.id})
    KeptReads.keep(true)
    KeptReads.restore(dumped)

    assert away(fn -> KeptReads.read({:names, tenant.id}, fn -> names(tenant.id) end) end) ==
             [tenant.name]
  end

  test "with the mode off nothing is kept", %{tenant: tenant} do
    KeptReads.keep(false)
    assert KeptReads.read({:names, tenant.id}, fn -> names(tenant.id) end) == [tenant.name]
    refute KeptReads.kept?({:names, tenant.id})
  end
end
