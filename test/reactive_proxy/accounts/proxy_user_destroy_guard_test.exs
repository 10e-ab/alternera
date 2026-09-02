defmodule ReactiveProxy.Accounts.ProxyUserDestroyGuardTest do
  @moduledoc """
  `ProxyUser.destroy` refuses to delete a user that has served traffic, so the
  audit trail survives (callers deactivate instead).

  Pins HOW that is asked. It used to COUNT every exchange the tenant owns,
  which on a busy tenant scans the whole partitioned traffic table — on the
  load-test instance that blew the 15s DB checkout timeout, 500ed the
  identity-rotation endpoint, and failed every mtls load run before it sent a
  single request. The check is now an existence probe bounded to the
  partitions covering the user's own lifetime (an exchange cannot predate the
  user that authenticated it), with a minute of slack for clock skew.
  """

  use ReactiveProxy.DataCase, async: false

  import ReactiveProxy.TestHelpers

  require Ash.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias ReactiveProxy.Accounts.ProxyUser
  alias ReactiveProxy.TrafficRepo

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

  test "a proxy user that served a request is refused", %{tenant: tenant} do
    user =
      create_proxy_user(tenant, %{
        display_name: "Destroy Guard #{System.unique_integer([:positive])}"
      })

    record_exchange!(tenant, user)

    assert {:error, error} = Ash.destroy(user, authorize?: false, tenant: tenant.id)
    assert Exception.message(error) =~ "Cannot delete proxy user that has been used"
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

  defp record_exchange!(tenant, user) do
    ReactiveProxy.Proxy.HttpExchange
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
    ReactiveProxy.Repo.query!(
      "UPDATE proxy_users SET inserted_at = inserted_at + ($1 || ' seconds')::interval WHERE id = $2",
      [to_string(seconds), Ecto.UUID.dump!(user.id)]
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
