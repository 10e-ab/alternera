defmodule Alternera.RepoOfflineTest do
  # async: false — whether a query waits for a connection is global to the node.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Alternera.Repo

  setup do
    on_exit(fn -> Repo.wait_for_connection(true) end)
  end

  # A pool of its own with nothing behind it: the suite's would answer.
  defp without_database(fun) do
    capture_log(fn ->
      {:ok, pool} =
        Repo.start_link(
          name: nil,
          hostname: "127.0.0.1",
          port: 1,
          pool: DBConnection.ConnectionPool,
          pool_size: 1
        )

      shared = Repo.put_dynamic_repo(pool)

      try do
        fun.()
      after
        Repo.put_dynamic_repo(shared)
        Supervisor.stop(pool)
      end
    end)
  end

  test "a query that gets no connection while the database is offline is noted" do
    Repo.wait_for_connection(false)
    refute Repo.asked_in_vain?()

    without_database(fn ->
      assert_raise DBConnection.ConnectionError, fn -> Repo.all("tenants" |> ids()) end
    end)

    assert Repo.asked_in_vain?()
    refute Repo.asked_in_vain?()
  end

  test "one that is answered is not, as just after an outage" do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)
    Repo.wait_for_connection(false)
    assert is_list(Repo.all("tenants" |> ids()))
    refute Repo.asked_in_vain?()
  end

  defp ids(table) do
    import Ecto.Query
    from t in table, select: t.id, limit: 1
  end
end
