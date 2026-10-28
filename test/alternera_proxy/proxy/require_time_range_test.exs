defmodule AlterneraProxy.Proxy.RequireTimeRangeTest do
  @moduledoc """
  The traffic tables are partitioned on their UUIDv7 primary key, so a read
  that constrains neither the id nor a timestamp scans every partition the
  tenant owns. That defect has been found and hand-fixed three times (the
  proxy-user usage stats, the IP-address usage stats, and `ProxyUser.destroy`'s
  usage guard — which 500ed identity rotation and failed every mtls load run).

  `AlterneraProxy.Proxy.Preparations.RequireTimeRange` makes the fourth one
  impossible. These tests pin what it accepts and what it refuses; a change
  that quietly turns the check back into a no-op fails here.
  """

  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  require Ash.Query

  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.Proxy.TrafficQuery
  alias AlterneraProxy.TrafficRepo
  alias Ecto.Adapters.SQL.Sandbox

  setup do
    traffic_pid = Sandbox.start_owner!(TrafficRepo, shared: true)
    on_exit(fn -> Sandbox.stop_owner(traffic_pid) end)

    %{tenant: create_tenant()}
  end

  describe "refuses" do
    test "a read with no bound at all", %{tenant: tenant} do
      assert {:error, error} = Ash.read(HttpExchange, authorize?: false, tenant: tenant.id)
      assert Exception.message(error) =~ "partitioned traffic table"
    end

    test "a read filtered on a non-time field", %{tenant: tenant} do
      assert {:error, error} =
               HttpExchange
               |> Ash.Query.filter(method == "GET")
               |> Ash.read(authorize?: false, tenant: tenant.id)

      assert Exception.message(error) =~ "partitioned traffic table"
    end

    test "an aggregate — the shape that took down identity rotation", %{tenant: tenant} do
      # `Ash.count!` never runs before_action hooks, so this is checked on a
      # separate path from the reads above. It is also the exact query that
      # scanned ten gigabytes in ProxyUser.destroy.
      assert_raise Ash.Error.Invalid, ~r/partitioned traffic table/, fn ->
        HttpExchange
        |> Ash.Query.new()
        |> Ash.Query.do_filter(status_code: 200)
        |> Ash.count!(authorize?: false, tenant: tenant.id)
      end
    end

    test "a bound on a RELATED resource's timestamp", %{tenant: tenant} do
      # `proxy_user.inserted_at` bounds the proxy_users table, not this one —
      # only the resource's own fields can prune its partitions.
      assert {:error, error} =
               HttpExchange
               |> Ash.Query.filter(proxy_user.inserted_at > ago(1, :hour))
               |> Ash.read(authorize?: false, tenant: tenant.id)

      assert Exception.message(error) =~ "partitioned traffic table"
    end
  end

  describe "accepts" do
    test "a timestamp bound", %{tenant: tenant} do
      since = DateTime.add(DateTime.utc_now(), -3600, :second)

      assert {:ok, _} =
               HttpExchange
               |> Ash.Query.filter(created_at >= ^since)
               |> Ash.read(authorize?: false, tenant: tenant.id)
    end

    test "an id bound — ids are UUIDv7, so this prunes partitions", %{tenant: tenant} do
      assert {:ok, _} =
               HttpExchange
               |> Ash.Query.filter(id == ^Ecto.UUID.generate())
               |> Ash.read(authorize?: false, tenant: tenant.id)
    end

    test "Ash.get/3, which every FK-followed fetch uses", %{tenant: tenant} do
      assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Query.NotFound{}]}} =
               Ash.get(HttpExchange, Ecto.UUID.generate(), authorize?: false, tenant: tenant.id)
    end

    test "a deliberate all-history read that states its reason", %{tenant: tenant} do
      assert {:ok, _} =
               HttpExchange
               |> TrafficQuery.all_history("test: every exchange, whenever recorded")
               |> Ash.Query.filter(method == "GET")
               |> Ash.read(authorize?: false, tenant: tenant.id)
    end

    test "the date arguments the search actions take", %{tenant: tenant} do
      from = DateTime.utc_now() |> DateTime.add(-3600, :second) |> DateTime.to_iso8601()

      assert {:ok, _} =
               HttpExchange
               |> Ash.Query.for_read(:search, %{tenant_id: tenant.id, date_from: from},
                 authorize?: false,
                 tenant: tenant.id
               )
               |> Ash.read(authorize?: false, tenant: tenant.id)
    end
  end
end
