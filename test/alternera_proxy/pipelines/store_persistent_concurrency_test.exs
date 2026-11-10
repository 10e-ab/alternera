defmodule AlterneraProxy.Pipelines.StorePersistentConcurrencyTest do
  @moduledoc """
  Concurrent updates of one key of a persistent store, each on a real
  connection of its own (`Sandbox.unboxed_run/2`): the sandbox would put
  them all on one connection, one after another, and the row lock would
  never be tested. The rows are committed, so the test makes its own
  tenant and deletes it afterwards.
  """
  # async: false: the work is outside the sandbox, so other tests must not
  # count on an empty table meanwhile.
  use AlterneraProxy.DataCase, async: false

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Pipelines.Store
  alias AlterneraProxy.Pipelines.Store.Limits
  alias AlterneraProxy.Pipelines.StoreConfig
  alias AlterneraProxy.Repo
  alias AlterneraProxy.TestHelpers
  alias Ecto.Adapters.SQL.Sandbox

  @ref {:named, "counted"}

  setup do
    tenant =
      unboxed(fn ->
        tenant = TestHelpers.create_tenant().id

        {:ok, _config} =
          StoreConfig.create(
            %{tenant_id: tenant, name: "counted", kind: :persistent, read_cache_ms: 0},
            authorize?: false,
            tenant: tenant
          )

        tenant
      end)

    on_exit(fn ->
      unboxed(fn ->
        Repo.query!("DELETE FROM tenants WHERE id = $1", [Ecto.UUID.dump!(tenant)])
      end)
    end)

    %{tenant: tenant}
  end

  test "increments from many connections add up, and a missing key is created once",
       %{tenant: tenant} do
    features = Application.get_env(:alternera_proxy, :features, %{})
    licensed = Map.put(features, :persistent_store, true)
    limits = Limits.new(%{})

    # Six connections, ten increments each: each task holds a real
    # connection of the shared test pool (`max_cases + 4`, 12 on a 4-core CI
    # runner), and twenty at once starved it ("connection not available").
    results =
      1..6
      |> Enum.map(fn _ ->
        Task.async(fn ->
          Licensing.put_test_override(:features, licensed)

          unboxed(fn ->
            for _ <- 1..10 do
              Store.update(tenant, @ref, "n", {:increment, 1},
                limits: limits,
                create_if_missing: true
              )
            end
          end)
        end)
      end)
      |> Task.await_many(30_000)
      |> List.flatten()

    assert Enum.all?(results, &match?({:ok, _count, _meta}, &1)), inspect(results)
    assert Enum.count(results, &match?({:ok, _count, %{created: true}}, &1)) == 1

    Licensing.put_test_override(:features, licensed)
    assert {:ok, 60, _meta} = unboxed(fn -> Store.get(tenant, @ref, "n") end)
  end

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)
end
