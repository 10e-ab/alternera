defmodule Alternera.Resources.TenantCleanupTest do
  @moduledoc """
  A tenant's resource records go with the tenant although no foreign key
  cascades them (spec 069, FR-009, T025a): the destroy cleans up after its
  transaction, and the sweeper removes what a failed cleanup left.
  """

  # async: false — the sweeper deletes across every tenant's resource tables.
  use Alternera.DataCase, async: false

  @moduletag :use_oban_repo

  import Alternera.LogLevelHelpers
  import Alternera.TestHelpers
  import Alternera.TenantDeletionFixtures
  import ExUnit.CaptureLog

  alias Alternera.Repo
  alias Alternera.ResourceFixtures.Ordering
  alias Alternera.Resources.Finance
  alias Alternera.Resources.Finance.UnitOfMeasure
  alias Alternera.Resources.Registry
  alias Alternera.Resources.TenantCleanup
  alias Alternera.Resources.TenantSweeper

  @system %{system: true}

  setup do
    enable_super_admin_bypass!()
    %{admin: create_user(%{is_super_admin: true})}
  end

  test "destroying a tenant deletes its records and versions in every resource; others stay", %{
    admin: admin
  } do
    a = create_tenant()
    b = create_tenant()
    seed!(a)
    seed!(b)

    assert counts(a) |> Map.values() |> Enum.all?(&(&1 > 0))

    assert :ok = a |> disable!() |> Ash.destroy(actor: admin)

    assert counts(a) |> Map.values() |> Enum.all?(&(&1 == 0))
    assert counts(b) |> Map.values() |> Enum.all?(&(&1 > 0))
  end

  test "tables are cleared children first, each resource's versions with it" do
    assert TenantCleanup.tables(Registry.entries([Ordering])) == [
             {"resources_ordering", "children_versions"},
             {"resources_ordering", "children"},
             {"resources_ordering", "parents_versions"},
             {"resources_ordering", "parents"}
           ]

    # Listed in the other order, the reference still decides.
    entries = Registry.entries([Ordering]) |> Enum.reverse()
    assert TenantCleanup.tables(entries) |> Enum.map(&elem(&1, 1)) |> hd() == "children_versions"
  end

  test "a failed cleanup is logged and leaves the records to the sweeper" do
    raise_module_level(TenantCleanup, :error)

    log =
      capture_log([level: :error], fn ->
        assert {:error, _} = TenantCleanup.delete_tenant("not-a-uuid")
      end)

    assert log =~ "left to the sweeper"
  end

  test "the sweeper removes the records of a tenant that no longer exists, and logs it" do
    gone = create_tenant()
    kept = create_tenant()
    seed!(gone)
    seed!(kept)

    # As if the cleanup had failed: the tenant row goes without its destroy
    # (its built-in Saved environment first, which the destroy purges).
    Repo.query!("DELETE FROM environments WHERE tenant_id = $1", [Ecto.UUID.dump!(gone.id)])
    Repo.query!("DELETE FROM tenants WHERE id = $1", [Ecto.UUID.dump!(gone.id)])

    raise_module_level(TenantSweeper, :warning)

    log =
      capture_log([level: :warning], fn ->
        assert {:ok, removed} = TenantSweeper.sweep()
        assert removed["resources_finance.units_of_measure"] == 2
        assert removed["resources_finance.currencies"] == 2
      end)

    assert log =~ "Resource sweep removed the records of 1 deleted tenant(s)"
    assert log =~ gone.id

    assert counts(gone) |> Map.values() |> Enum.all?(&(&1 == 0))
    assert counts(kept) |> Map.values() |> Enum.all?(&(&1 > 0))

    # Nothing left to sweep.
    assert {:ok, %{}} = TenantSweeper.sweep()
    assert TenantSweeper.perform(%Oban.Job{args: %{}}) == :ok
  end

  describe "without a running resource repo (no licence at boot)" do
    setup do
      # Routed to a repo that is not started, as when the licence lacked
      # :resources at boot and the application started none.
      previous = Alternera.Resource.Repo.put_dynamic_repo(:alternera_resources_not_started)
      on_exit(fn -> Alternera.Resource.Repo.put_dynamic_repo(previous) end)
      raise_module_level(TenantCleanup, :info)
      raise_module_level(TenantSweeper, :info)
      :ok
    end

    test "the cleanup and the sweep skip, logging at info and no error" do
      refute TenantCleanup.repo_running?()
      tenant_id = Ecto.UUID.generate()

      log =
        capture_log([level: :info], fn ->
          assert TenantCleanup.delete_tenant(tenant_id) == {:error, :repo_not_running}
          assert TenantSweeper.sweep() == {:ok, %{}}
          assert TenantSweeper.perform(%Oban.Job{args: %{}}) == :ok
        end)

      assert log =~ "stay for the sweep"
      assert log =~ "resource sweep skipped"
      refute log =~ "[error]"
    end
  end

  test "the sweeper is a no-op with no package registered" do
    assert TenantSweeper.sweep([]) == {:ok, %{}}
  end

  # A currency, a VAT code and two units, one the other's base unit (a
  # reference of a resource to itself).
  defp seed!(tenant) do
    create!(Finance.Currency, tenant, %{code: "SEK", name: "Krona"})
    create!(Finance.Currency, tenant, %{code: "EUR", name: "Euro"})

    # By the currencies' codes, as the API names them.
    create!(Finance.ExchangeRate, tenant, %{
      base_currency_code: "EUR",
      quote_currency_code: "SEK",
      rate: Decimal.new("11.4"),
      rate_date: ~D[2026-11-24]
    })

    create!(Finance.VatCode, tenant, %{code: "SE25", rate: Decimal.new("25"), country_code: "SE"})
    kg = create!(UnitOfMeasure, tenant, %{code: "KG", name: "Kilogram"})

    create!(UnitOfMeasure, tenant, %{
      code: "G",
      name: "Gram",
      base_unit_id: kg.id,
      factor: Decimal.new("0.001")
    })
  end

  defp create!(resource, tenant, input) do
    resource
    |> Ash.Changeset.for_create(:create, input, tenant: tenant.id, actor: @system)
    |> Ash.create!()
  end

  defp counts(tenant) do
    for {schema, table} = t <- TenantCleanup.tables(Registry.all()), into: %{} do
      %{rows: [[n]]} =
        Repo.query!("SELECT count(*) FROM #{TenantCleanup.quoted(t)} WHERE tenant_id = $1", [
          Ecto.UUID.dump!(tenant.id)
        ])

      {"#{schema}.#{table}", n}
    end
  end
end
