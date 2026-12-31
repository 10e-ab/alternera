defmodule Alternera.Accounts.ConvertRetentionTest do
  @moduledoc """
  A retention number is counted in the tenant's partition interval. It keeps
  its length when the interval changes, whichever way the change came, and
  while the licence for other intervals than a week is gone.
  """

  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Accounts.Tenant
  alias Alternera.ExportImport.{Exporter, Importer}
  alias Alternera.Licensing
  alias Alternera.Partition.Period

  @fields Tenant.retention_period_fields()

  defp write(tenant, attrs, action \\ :update),
    do: Ash.update(tenant, attrs, action: action, authorize?: false)

  defp tenant_with(attrs) do
    {:ok, tenant} = write(create_tenant(), attrs)
    tenant
  end

  defp all(value), do: Map.new(@fields, &{&1, value})
  defp numbers(tenant), do: tenant |> Map.take(@fields) |> Map.values() |> Enum.uniq()

  defp without_licence, do: Licensing.put_test_override(:features, %{advanced_retention: false})
  defp with_licence, do: Licensing.delete_test_override(:features)

  test "a converted retention keeps at least as much" do
    for {value, from, to, result} <- [
          {4, :week, :hour, 672},
          {168, :hour, :week, 1},
          {169, :hour, :week, 2},
          {10, :day, :week, 2},
          {25, :hour, :day, 2},
          {1, :month, :day, 30},
          {30, :day, :month, 1},
          {0, :week, :hour, 0},
          {5, :day, :day, 5}
        ] do
      assert Period.convert_retention(value, from, to) == result
    end
  end

  describe "a change of the interval alone" do
    test "converts every retention" do
      tenant = tenant_with(all(2))
      assert {:ok, tenant} = write(tenant, %{partition_interval: :hour})
      assert numbers(tenant) == [336]

      assert {:ok, tenant} = write(tenant, %{partition_interval: :day})
      assert numbers(tenant) == [14]
    end

    test "is refused when a retention is too long for it, naming the field" do
      tenant = tenant_with(all(4))
      assert {:error, error} = write(tenant, %{partition_interval: :hour})

      message = Exception.message(error)
      assert message =~ "must be at most 336 period(s)"
      assert message =~ "the 4 week(s) kept now are 672 hour(s)"
      assert Ash.reload!(tenant, authorize?: false).partition_interval == :week
    end

    test "leaves the retentions given with it, one that is the same number too" do
      tenant = tenant_with(all(2))

      assert {:ok, tenant} =
               write(tenant, %{partition_interval: :hour, http_exchanges_retention: 2})

      assert tenant.http_exchanges_retention == 2
      assert tenant.websocket_sessions_retention == 336
    end

    test "keeps forever what is kept forever" do
      tenant = tenant_with(all(0))
      assert {:ok, tenant} = write(tenant, %{partition_interval: :hour})
      assert numbers(tenant) == [0]
    end
  end

  describe "without the licence" do
    test "the stored hours are applied as the weeks they come to" do
      tenant = tenant_with(Map.put(all(168), :partition_interval, :hour))
      assert Tenant.effective_retention(tenant, :http_exchanges_retention) == 168

      without_licence()
      assert Tenant.effective_partition_interval(tenant) == :week
      for field <- @fields, do: assert(Tenant.effective_retention(tenant, field) == 1)
    end

    test "weeks saved are still weeks when the licence is back" do
      tenant = tenant_with(Map.put(all(168), :partition_interval, :hour))
      without_licence()

      for action <- [:update, :update_retention] do
        with_licence()
        without_licence()
        assert {:ok, saved} = write(tenant, %{http_exchanges_retention: 4}, action)
        assert Tenant.effective_retention(saved, :http_exchanges_retention) == 4

        with_licence()
        assert Tenant.effective_partition_interval(saved) == :week
        assert Tenant.effective_retention(saved, :http_exchanges_retention) == 4
        assert Tenant.effective_retention(saved, :websocket_sessions_retention) == 1
        {:ok, _} = write(saved, Map.put(all(168), :partition_interval, :hour))
      end
    end

    test "a tenant admin may save them" do
      tenant = tenant_with(Map.put(all(168), :partition_interval, :hour))
      admin = create_user()
      create_membership(admin, tenant, "tenant_admin")
      without_licence()

      assert {:ok, saved} =
               Ash.update(tenant, %{http_exchanges_retention: 4},
                 action: :update,
                 actor: admin,
                 tenant: tenant.id
               )

      assert {saved.partition_interval, saved.http_exchanges_retention} == {:week, 4}
    end

    test "the form saved as it was opened changes nothing" do
      tenant = tenant_with(Map.put(all(168), :partition_interval, :hour))
      without_licence()

      assert {:ok, saved} =
               write(tenant, %{http_exchanges_retention: 1, compiled_versions_to_keep: 7})

      assert {saved.partition_interval, saved.http_exchanges_retention} == {:hour, 168}
      assert saved.compiled_versions_to_keep == 7
    end

    test "a retention too long in weeks is refused" do
      tenant = tenant_with(Map.put(all(168), :partition_interval, :hour))
      without_licence()
      assert {:error, error} = write(tenant, %{http_exchanges_retention: 168})
      assert Exception.message(error) =~ "must be at most 12 period(s)"
    end
  end

  describe "an import" do
    defp import_into(document, tenant) do
      {:ok, results} =
        Importer.apply_import(Exporter.to_yaml(document), tenant.id, :update_existing)

      {results, Ash.reload!(tenant, authorize?: false)}
    end

    test "converts the retentions to the destination's interval" do
      document = 2 |> all() |> tenant_with() |> Exporter.export_settings()
      hourly = tenant_with(Map.put(all(24), :partition_interval, :hour))

      {_results, hourly} = import_into(document, hourly)
      assert hourly.partition_interval == :hour
      assert numbers(hourly) == [336]
    end

    test "refuses the retentions that are too long there, and keeps the others" do
      document = 4 |> all() |> tenant_with() |> Exporter.export_settings()
      hourly = tenant_with(Map.put(all(24), :partition_interval, :hour))

      {results, hourly} = import_into(document, hourly)
      assert numbers(hourly) == [24]
      assert Enum.any?(results.settings.errors, &(&1 =~ "must be at most 336"))
    end

    test "a file that does not say its interval is read as weeks by an hourly tenant" do
      document =
        2
        |> all()
        |> tenant_with()
        |> Exporter.export_settings()
        |> update_in(["retention"], &Map.delete(&1, "partition_interval"))

      hourly = tenant_with(Map.put(all(24), :partition_interval, :hour))
      {_results, hourly} = import_into(document, hourly)
      assert numbers(hourly) == [336]

      daily = tenant_with(Map.put(all(30), :partition_interval, :day))
      {_results, daily} = import_into(document, daily)
      assert numbers(daily) == [2]
    end
  end
end
