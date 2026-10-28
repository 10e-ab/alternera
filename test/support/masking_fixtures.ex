defmodule AlterneraProxy.MaskingFixtures do
  @moduledoc """
  Fixtures for the tests of who sees recorded data masked.

  `AlterneraProxy.TestHelpers.create_user/1` with a `:current_tenant_id`
  makes the user a tenant admin, and a tenant admin may see the recorded
  values (`AlterneraProxy.MaskingAccess`). A test that is about what a
  viewer WITHOUT that permission sees, or is allowed to find, needs a member
  in another role; `member/3` makes one, signed in to the tenant.
  """

  # Test support that serves both sides (`ref/4` is the web pages' peek
  # ref), so it is a boundary of its own that is not checked, rather than
  # part of the core's (see `AlterneraProxy`).
  use Boundary, top_level?: true, check: [in: false, out: false]

  import AlterneraProxy.TestHelpers, only: [create_user: 1, create_membership: 3]

  alias AlterneraProxy.BodyStorage
  alias AlterneraProxyWeb.Components.MaskedValue

  @doc """
  A user who is a member of `tenant` in `role` (`"tenant_admin"`,
  `"test_admin"` or `"log_viewer"`) with `tenant` as their current tenant.
  """
  def member(tenant, role, attrs \\ %{}) do
    user =
      attrs
      |> Map.new()
      |> Map.put_new(:timezone, "UTC")
      |> Map.put_new(:email, "#{role}-#{System.unique_integer([:positive])}@test.com")
      |> create_user()

    create_membership(user, tenant, role)

    Ash.update!(user, %{current_tenant_id: tenant.id},
      action: :set_current_tenant,
      authorize?: false
    )
  end

  @doc """
  Changes the role `user` holds in `tenant`, as a tenant admin editing the
  member would, while the user's pages stay open.
  """
  def set_role(user, tenant, role) do
    require Ash.Query

    AlterneraProxy.Accounts.UserTenantMembership
    |> Ash.Query.filter(user_id == ^user.id and tenant_id == ^tenant.id)
    |> Ash.read_one!(authorize?: false, tenant: tenant.id)
    |> Ash.Changeset.for_update(:update, %{role: role})
    |> Ash.update!(authorize?: false)
  end

  @doc """
  `set_role/3` as an open page sees it in the moment before the change
  reaches it: the row is changed directly, so `BroadcastAccessChanged` does
  not reload the user's pages. For tests of what an event handler does when
  the role it reads now differs from the one the page mounted with.
  """
  def set_role_unannounced(user, tenant, role) do
    require Ash.Query

    AlterneraProxy.Accounts.UserTenantMembership
    |> Ash.Query.filter(user_id == ^user.id and tenant_id == ^tenant.id)
    |> Ash.read_one!(authorize?: false, tenant: tenant.id)
    |> Ash.Seed.update!(%{role: role})
  end

  @doc """
  Grants `user`'s membership in `tenant` the "May see masked values" flag
  (`view_unmasked`), as the system actor. It counts only while the
  `:masking_access` feature is on.
  """
  def grant_view_unmasked(user, tenant) do
    require Ash.Query

    AlterneraProxy.Accounts.UserTenantMembership
    |> Ash.Query.filter(user_id == ^user.id and tenant_id == ^tenant.id)
    |> Ash.read_one!(authorize?: false, tenant: tenant.id)
    |> Ash.Changeset.for_update(:update, %{view_unmasked: true},
      actor: AlterneraProxy.SystemActor.new()
    )
    |> Ash.update!()
  end

  @doc "The ref a peek button of the monitor and the search page names a value by."
  def ref(kind, row, field, key \\ nil),
    do: MaskedValue.peek_ref(kind, row.id, record_id(kind, row), field, key)

  # A session's value shown under a message names the message as its row.
  defp record_id("wss", %AlterneraProxy.Proxy.WebSocketMessage{session_id: id}), do: id
  defp record_id(_kind, row), do: row.id

  @doc """
  Writes `content` as a body file of `tenant` inside the storage root and
  returns its path. The file is removed when the test exits.
  """
  def body_file(tenant, content, name \\ nil) do
    name = name || "masking-#{System.unique_integer([:positive])}.txt"
    dir = Path.join([BodyStorage.storage_root(), "tenants", tenant.id, "masking-fixtures"])
    File.mkdir_p!(dir)
    path = Path.join(dir, name)
    File.write!(path, content)
    ExUnit.Callbacks.on_exit(fn -> File.rm(path) end)
    path
  end
end
