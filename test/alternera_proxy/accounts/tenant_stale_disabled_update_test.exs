defmodule AlterneraProxy.Accounts.TenantStaleDisabledUpdateTest do
  @moduledoc """
  Pins what happens when a tenant is re-enabled from a STALE struct: one loaded
  before the tenant was disabled, so it still says `disabled: false` while the
  database row says `true`.

  It matters because Ash diffs the requested value against the struct in hand,
  not against the row. `disabled: false` over a struct that already says
  `false` is "no change": no UPDATE is issued, so the tenant stays disabled
  while the call returns `{:ok, _}`. Any code path that re-enables from a
  struct it did not just read from the database has this hazard. The
  `RefreshAuthCachesOnDisabledChange` hook compares `changeset.data.disabled`
  with the result, so it does not fire either.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Accounts.Tenant

  defp create_tenant do
    Tenant
    |> Ash.Changeset.for_create(:create, %{name: "Stale Disabled #{System.unique_integer()}"})
    |> Ash.create!(authorize?: false)
  end

  defp disabled_in_db?(id), do: Ash.get!(Tenant, id, authorize?: false).disabled

  for action <- [:update, :update_basic] do
    describe "action #{inspect(action)}" do
      test "re-enabling from a stale struct is a silent no-op" do
        stale = create_tenant()
        assert stale.disabled == false

        fresh = Ash.get!(Tenant, stale.id, authorize?: false)
        Ash.update!(fresh, %{disabled: true}, action: unquote(action), authorize?: false)
        assert disabled_in_db?(stale.id)

        changeset =
          Ash.Changeset.for_update(stale, unquote(action), %{disabled: false}, authorize?: false)

        # Nothing to write: the requested value equals the stale struct's.
        assert changeset.attributes == %{}
        refute Map.has_key?(changeset.attributes, :disabled)

        assert {:ok, result} = Ash.update(changeset)
        assert result.disabled == false

        # ... yet the row is still disabled.
        assert disabled_in_db?(stale.id)
      end

      test "re-enabling from a freshly read struct works" do
        tenant = create_tenant()

        Ash.update!(tenant, %{disabled: true}, action: unquote(action), authorize?: false)
        assert disabled_in_db?(tenant.id)

        fresh = Ash.get!(Tenant, tenant.id, authorize?: false)

        assert {:ok, %{disabled: false}} =
                 Ash.update(fresh, %{disabled: false}, action: unquote(action), authorize?: false)

        refute disabled_in_db?(tenant.id)
      end
    end
  end

  test "the stale no-op does not run the auth-cache refresh hook" do
    stale = create_tenant()
    fresh = Ash.get!(Tenant, stale.id, authorize?: false)
    Ash.update!(fresh, %{disabled: true}, action: :update, authorize?: false)

    # The hook only reloads caches when changeset.data.disabled != result.disabled.
    {:ok, result} = Ash.update(stale, %{disabled: false}, action: :update, authorize?: false)
    assert result.disabled == stale.disabled
  end
end
