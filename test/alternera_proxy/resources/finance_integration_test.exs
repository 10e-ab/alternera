defmodule AlterneraProxy.Resources.FinanceIntegrationTest do
  @moduledoc """
  The finance package's resources inside the proxy (spec 069, T028): the
  proxy's host (`AlterneraProxy.Resources.Host`) answers the package's
  policies with real users, memberships, API keys and the licence.
  """

  use AlterneraProxy.DataCase, async: true

  @moduletag :use_oban_repo

  import AlterneraProxy.TestHelpers
  import AlterneraProxy.TenantDeletionFixtures

  require Ash.Query

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Repo
  alias AlterneraProxy.Resources.Finance.Currency
  alias AlterneraProxy.Resources.Finance.VatCode

  setup do
    a = create_tenant()
    b = create_tenant()
    admin_a = member(a, "tenant_admin")
    admin_b = member(b, "tenant_admin")
    {:ok, a: a, b: b, admin_a: admin_a, admin_b: admin_b}
  end

  test "two tenants are isolated", %{a: a, b: b, admin_a: admin_a, admin_b: admin_b} do
    create_currency!(a, admin_a, "SEK")
    create_currency!(b, admin_b, "EUR")

    assert codes(a, admin_a) == ["SEK"]
    assert codes(b, admin_b) == ["EUR"]

    # A member of another tenant sees nothing of this one.
    assert codes(a, admin_b) == []

    # A code is unique per tenant, not across tenants.
    create_currency!(b, admin_b, "SEK")
    assert {:error, %Ash.Error.Invalid{}} = create_currency(a, admin_a, "SEK")
  end

  test "a member below tenant_admin reads but cannot write", %{a: a, admin_a: admin_a} do
    viewer = member(a, "log_viewer")
    currency = create_currency!(a, admin_a, "SEK")

    assert codes(a, viewer) == ["SEK"]
    assert {:error, %Ash.Error.Forbidden{}} = create_currency(a, viewer, "NOK")

    assert {:error, %Ash.Error.Forbidden{}} =
             currency
             |> Ash.Changeset.for_update(:update, %{name: "x"}, tenant: a.id, actor: viewer)
             |> Ash.update()
  end

  test "an API key acts with its effective role", %{a: a} do
    admin_key = member_with_key(a, :tenant_admin)
    viewer_key = member_with_key(a, :log_viewer)
    # A tenant_admin's key that claims only log_viewer is capped at it.
    capped_key = member_with_key(a, :tenant_admin, :log_viewer)

    create_currency!(a, admin_key, "SEK")
    assert codes(a, viewer_key) == ["SEK"]
    assert {:error, %Ash.Error.Forbidden{}} = create_currency(a, viewer_key, "NOK")
    assert {:error, %Ash.Error.Forbidden{}} = create_currency(a, capped_key, "NOK")
  end

  test "unlicensed: reads are refused, a destroy is allowed", %{a: a, admin_a: admin_a} do
    currency = create_currency!(a, admin_a, "SEK")

    features = Map.new(Licensing.configured_features())
    Licensing.put_test_override(:features, Map.put(features, :resources, false))
    refute Licensing.feature_enabled?(:resources)

    assert codes(a, admin_a) == []
    assert {:error, %Ash.Error.Forbidden{}} = create_currency(a, admin_a, "NOK")

    assert :ok =
             currency
             |> Ash.Changeset.for_destroy(:destroy, %{}, tenant: a.id, actor: admin_a)
             |> Ash.destroy()

    # The record is gone, not just hidden.
    assert %{rows: [[0]]} =
             Repo.query!(
               "SELECT count(*) FROM resources_finance.currencies WHERE tenant_id = $1",
               [
                 Ecto.UUID.dump!(a.id)
               ]
             )
  end

  test "each version row carries the actor's id", %{a: a, admin_a: admin_a} do
    vat =
      VatCode
      |> Ash.Changeset.for_create(
        :create,
        %{code: "SE25", rate: Decimal.new("25"), country_code: "SE"},
        tenant: a.id,
        actor: admin_a
      )
      |> Ash.create!()

    vat
    |> Ash.Changeset.for_update(:update, %{rate: Decimal.new("12")}, tenant: a.id, actor: admin_a)
    |> Ash.update!()
    |> Ash.Changeset.for_destroy(:destroy, %{}, tenant: a.id, actor: admin_a)
    |> Ash.destroy!()

    versions =
      VatCode.Version
      |> Ash.Query.filter(version_source_id == ^vat.id)
      |> Ash.Query.sort(version_inserted_at: :asc)
      |> Ash.read!(tenant: a.id, authorize?: false)

    assert Enum.map(versions, & &1.version_action_type) == [:create, :update, :destroy]
    assert Enum.all?(versions, &(&1.actor_id == admin_a.id))
    # Every version holds the whole record, so a deleted one can be restored.
    assert List.last(versions).changes["code"] == "SE25"
  end

  test "destroying a tenant removes its records and their versions" do
    # A tenant without members: its destroy refuses one with them.
    a = create_tenant()
    create_currency!(a, %{system: true}, "SEK")
    enable_super_admin_bypass!()
    super_admin = create_user(%{is_super_admin: true})

    assert :ok = a |> disable!() |> Ash.destroy(actor: super_admin)

    for table <- ~w(currencies currencies_versions) do
      assert %{rows: [[0]]} =
               Repo.query!(
                 "SELECT count(*) FROM resources_finance.#{table} WHERE tenant_id = $1",
                 [Ecto.UUID.dump!(a.id)]
               )
    end
  end

  defp member(tenant, role) do
    user = create_user(%{})
    create_membership(user, tenant, role)
    user
  end

  defp create_currency(tenant, actor, code) do
    Currency
    |> Ash.Changeset.for_create(:create, %{code: code, name: code},
      tenant: tenant.id,
      actor: actor
    )
    |> Ash.create()
  end

  defp create_currency!(tenant, actor, code) do
    {:ok, currency} = create_currency(tenant, actor, code)
    currency
  end

  defp codes(tenant, actor) do
    case Ash.read(Currency, tenant: tenant.id, actor: actor) do
      {:ok, records} -> records |> Enum.map(& &1.code) |> Enum.sort()
      {:error, %Ash.Error.Forbidden{}} -> []
    end
  end
end
