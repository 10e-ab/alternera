defmodule AlterneraProxyWeb.LiveUserAuthUnknownTenantTest do
  @moduledoc """
  When `current_tenant` could not be loaded, the mount gets no tenant rather
  than the benefit of the doubt.

  A failed load leaves `%Ash.NotLoaded{}`, which the disabled check used to read
  as "not disabled" — so a user parked on a disabled tenant kept mounting into
  it. The fix must not re-home instead: that PERSISTS a new default tenant, and
  a transient read failure would move users off their own tenant for good.

  No DB is touched here on purpose. The user struct below is not in the
  database, so any read or write on this path would fail the test rather than
  pass it quietly. Not async: the suite runs Logger at `:none`, so asserting on
  a log line means raising the level process-globally for the duration.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias AlterneraProxy.Accounts.User
  alias AlterneraProxyWeb.LiveUserAuth

  setup do
    previous = Logger.level()
    Logger.configure(level: :error)
    on_exit(fn -> Logger.configure(level: previous) end)
    :ok
  end

  # The empty membership list is not a fixture shortcut: the `%Ash.NotLoaded{}`
  # branch is the first one `ensure_user_has_tenant/3` tests, so it returns
  # before anything reads the list. Passing `[]` is what keeps this test off the
  # database — a list with rows in it would be the thing that never gets looked
  # at, and would only disguise that.
  defp refuse(user) do
    with_log(fn ->
      LiveUserAuth.ensure_user_has_tenant(
        Phoenix.Component.assign(%Phoenix.LiveView.Socket{}, :current_user, user),
        user,
        []
      )
    end)
  end

  defp user_with_unloaded_tenant(tenant_id) do
    %User{
      id: Ash.UUID.generate(),
      current_tenant_id: tenant_id,
      current_tenant: %Ash.NotLoaded{type: :relationship, field: :current_tenant}
    }
  end

  test "an unloadable tenant yields no tenant context, as an explicit nil" do
    tenant_id = Ash.UUID.generate()
    user = user_with_unloaded_tenant(tenant_id)

    {socket, _log} = refuse(user)

    # Explicit nil, not an absent key: `effective_tenant_id/1` only falls back
    # to the user's stored default when the assign is absent, so an absent key
    # would hand back the very tenant this branch refused.
    assert Map.has_key?(socket.assigns, :current_tenant)
    assert Map.has_key?(socket.assigns, :current_tenant_id)
    assert socket.assigns.current_tenant == nil
    assert socket.assigns.current_tenant_id == nil

    # The stored default is untouched — the refusal is for this mount only, and
    # nothing was written back to the user.
    assert socket.assigns.current_user.current_tenant_id == tenant_id
  end

  test "the refusal is logged with the user and the tenant" do
    tenant_id = Ash.UUID.generate()
    user = user_with_unloaded_tenant(tenant_id)

    {_socket, log} = refuse(user)

    assert log =~ user.id
    assert log =~ tenant_id
    assert log =~ "could not be loaded"
  end
end
