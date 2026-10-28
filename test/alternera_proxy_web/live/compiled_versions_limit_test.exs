defmodule AlterneraProxyWeb.Live.Shared.CompiledVersionsTest do
  @moduledoc """
  The version dropdowns offer exactly what compiled-version retention keeps.

  Each dropdown used to carry its own hard cap (100 on the pipelines page, 25 per
  proxy-user row, none on the tests page) because nothing pruned compiled
  versions. Now that retention bounds them, a cap below it would hide versions
  the tenant deliberately keeps.
  """

  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Settings.Defaults
  alias AlterneraProxyWeb.Live.Shared.CompiledVersions

  defp set_keep(tenant, keep) do
    tenant
    |> Ash.Changeset.for_update(:update, %{compiled_versions_to_keep: keep})
    |> Ash.update!(authorize?: false)
  end

  describe "limit/1" do
    test "is the tenant's retention setting" do
      tenant = set_keep(create_tenant(), 50)

      assert CompiledVersions.limit(tenant) == 50
      assert CompiledVersions.limit(tenant.id) == 50
    end

    test "0 means every version, because 0 disables pruning" do
      tenant = set_keep(create_tenant(), 0)

      assert CompiledVersions.limit(tenant) == :all
      assert CompiledVersions.limit(tenant.id) == :all
    end

    test "falls back to the default rather than :all for an unknown tenant" do
      # A tenant that has never been pruned can hold thousands of versions;
      # rendering an <option> for each is what froze the browser.
      assert CompiledVersions.limit(Ash.UUID.generate()) ==
               Defaults.compiled_versions_to_keep()

      assert CompiledVersions.limit(nil) == Defaults.compiled_versions_to_keep()
    end

    test "a tenant left at the default gets the default" do
      tenant = create_tenant()

      assert %Tenant{} = tenant
      assert CompiledVersions.limit(tenant) == Defaults.compiled_versions_to_keep()
    end
  end

  describe "recent/3" do
    test "keeps the newest up to the limit, newest first" do
      assert CompiledVersions.recent([1, 5, 3, 9, 7], nil, 3) == [9, 7, 5]
    end

    test ":all keeps everything" do
      assert CompiledVersions.recent([1, 5, 3], nil, :all) == [5, 3, 1]
    end

    test "adds the pinned version back when it falls outside the window" do
      # Otherwise a tenant pinned to an old version loses it from its own
      # dropdown and cannot see what it is running.
      assert CompiledVersions.recent([1, 5, 3, 9, 7], 1, 2) == [9, 7, 1]
    end

    test "ignores a pinned version that is not an available one" do
      assert CompiledVersions.recent([5, 3], 99, 1) == [5]
      assert CompiledVersions.recent([5, 3], nil, 1) == [5]
    end

    test "tolerates a missing version list" do
      assert CompiledVersions.recent(nil, nil, 10) == []
    end
  end
end
