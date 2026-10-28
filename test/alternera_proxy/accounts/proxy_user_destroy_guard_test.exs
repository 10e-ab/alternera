defmodule AlterneraProxy.Accounts.ProxyUserDestroyGuardTest do
  @moduledoc """
  `ProxyUser.destroy` refuses to delete a user that served traffic in the last
  24 hours (callers deactivate instead).

  Pins HOW that is asked. It used to ask whether the user had EVER served a
  request — first as a COUNT over every exchange the tenant owns, then as an
  existence probe bounded only by the user's creation. Either way the window
  grew with the identity's age, and with no index on `proxy_user_id` a probe
  that finds nothing reads the whole window: 18s on the load-test tenant,
  past the 15s checkout timeout, which 500ed identity rotation and failed the
  mtls load runs in setup. Every traffic read carries a real time range, so
  the guard looks back the same 24 hours the usage calculations report.
  """

  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  require Ash.Query

  alias AlterneraProxy.Accounts.ProxyUser
  alias AlterneraProxy.Partition.UUIDv7
  alias AlterneraProxy.Repo
  alias AlterneraProxy.TrafficRepo
  alias Ecto.Adapters.SQL.Sandbox

  setup do
    traffic_pid = Sandbox.start_owner!(TrafficRepo, shared: true)
    on_exit(fn -> Sandbox.stop_owner(traffic_pid) end)

    tenant = create_tenant()
    %{tenant: tenant}
  end

  test "an unused proxy user is destroyed", %{tenant: tenant} do
    user =
      create_proxy_user(tenant, %{
        display_name: "Destroy Guard #{System.unique_integer([:positive])}"
      })

    assert :ok = Ash.destroy(user, authorize?: false, tenant: tenant.id)
    assert [] == read_users(tenant, user.id)
  end

  test "a proxy user that served a request in the window is refused", %{tenant: tenant} do
    user =
      create_proxy_user(tenant, %{
        display_name: "Destroy Guard #{System.unique_integer([:positive])}"
      })

    record_exchange!(tenant, user)

    assert {:error, error} = Ash.destroy(user, authorize?: false, tenant: tenant.id)

    assert Exception.message(error) =~
             "Cannot delete proxy user that served traffic in the last 24 hours"

    assert [_] = read_users(tenant, user.id)
  end

  test "traffic recorded just before the user's own timestamp still counts", %{tenant: tenant} do
    # Clock skew between nodes can stamp an exchange a hair earlier than the
    # user row it references. The bound carries a minute of slack for exactly
    # this; without it the guard would let a used identity be deleted.
    user =
      create_proxy_user(tenant, %{
        display_name: "Destroy Guard #{System.unique_integer([:positive])}"
      })

    record_exchange!(tenant, user)
    move_user_forward!(user, 30)

    assert {:error, _} = Ash.destroy(reload(user, tenant), authorize?: false, tenant: tenant.id)
  end

  test "traffic older than the window does not block deletion", %{tenant: tenant} do
    # The guard's question is bounded on purpose: an identity whose last
    # request is outside the window is deletable, however much it served
    # before that.
    user =
      create_proxy_user(tenant, %{
        display_name: "Destroy Guard #{System.unique_integer([:positive])}"
      })

    move_user_forward!(user, -2 * 86_400)
    exchange = record_exchange!(tenant, user)
    age_exchange!(exchange, 25 * 3600)

    assert :ok = Ash.destroy(reload(user, tenant), authorize?: false, tenant: tenant.id)
    assert [] == read_users(tenant, user.id)
  end

  test ":destroy_minted_test_identity deletes a user that served traffic", %{tenant: tenant} do
    # The test API's rotation path: no usage guard, no traffic read.
    user =
      create_proxy_user(tenant, %{
        display_name: "Destroy Guard #{System.unique_integer([:positive])}"
      })

    record_exchange!(tenant, user)

    assert :ok =
             Ash.destroy(user,
               action: :destroy_minted_test_identity,
               authorize?: false,
               tenant: tenant.id
             )

    assert [] == read_users(tenant, user.id)
  end

  defp record_exchange!(tenant, user) do
    AlterneraProxy.Proxy.HttpExchange
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      proxy_user_id: user.id,
      method: "GET",
      url: "https://example.com/guard",
      status_code: 200,
      client_ip: "203.0.113.9",
      requested_at: DateTime.utc_now()
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  # `inserted_at` is a create timestamp, so the only way to place the user
  # after its own traffic is to write the column directly.
  defp move_user_forward!(user, seconds) do
    Repo.query!(
      "UPDATE proxy_users SET inserted_at = inserted_at + ($1 || ' seconds')::interval WHERE id = $2",
      [to_string(seconds), Ecto.UUID.dump!(user.id)]
    )
  end

  # `id` and `created_at` are generated on create, so an exchange from the
  # past is made by rewriting both. `id` is the partition key; the row moves.
  # Through `Repo`, which HttpExchange writes with: the row is uncommitted in
  # that sandbox, invisible to TrafficRepo's.
  defp age_exchange!(exchange, seconds) do
    aged_at = DateTime.add(exchange.created_at, -seconds, :second)
    aged_id = UUIDv7.from_datetime(aged_at)

    %{num_rows: 1} =
      Repo.query!(
        "UPDATE http_exchanges SET id = $1, created_at = $2 WHERE id = $3",
        [Ecto.UUID.dump!(aged_id), DateTime.to_naive(aged_at), Ecto.UUID.dump!(exchange.id)]
      )
  end

  defp reload(user, tenant) do
    [reloaded] = read_users(tenant, user.id)
    reloaded
  end

  defp read_users(tenant, id) do
    ProxyUser
    |> Ash.Query.filter(id == ^id)
    |> Ash.read!(authorize?: false, tenant: tenant.id)
  end
end
