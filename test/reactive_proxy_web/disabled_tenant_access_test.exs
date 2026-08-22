defmodule ReactiveProxyWeb.DisabledTenantAccessTest do
  @moduledoc """
  A disabled tenant is not a context anyone works in: it is hidden from the
  tenant switcher, refused as a `?tenant_id=` URL context, and never picked as
  a user's default tenant.
  """
  use ReactiveProxyWeb.ConnCase, async: false

  import ReactiveProxy.TestHelpers
  require Ash.Query

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxyWeb.LiveUserAuth

  defp user_with_membership(tenant, attrs \\ %{}) do
    user = create_user(attrs)
    create_membership(user, tenant)
    Ash.get!(ReactiveProxy.Accounts.User, user.id, authorize?: false)
  end

  defp disable!(tenant) do
    Ash.update!(tenant, %{disabled: true}, action: :update, authorize?: false)
  end

  describe "resolve_tenant_from_params/2" do
    test "resolves an enabled tenant the user belongs to" do
      tenant = create_tenant()
      user = user_with_membership(tenant)

      assert {:ok, resolved} =
               LiveUserAuth.resolve_tenant_from_params(%{"tenant_id" => tenant.id}, user)

      assert resolved.id == tenant.id
    end

    test "refuses a disabled tenant the user belongs to" do
      tenant = create_tenant()
      user = user_with_membership(tenant)
      disable!(tenant)

      assert {:error, :disabled} =
               LiveUserAuth.resolve_tenant_from_params(%{"tenant_id" => tenant.id}, user)
    end

    test "refuses a disabled tenant for a super admin too" do
      tenant = create_tenant()
      user = user_with_membership(tenant, %{is_super_admin: true})
      disable!(tenant)

      assert {:error, :disabled} =
               LiveUserAuth.resolve_tenant_from_params(%{"tenant_id" => tenant.id}, user)
    end

    test "membership is still refused before the disabled check for a stranger" do
      tenant = create_tenant()
      stranger = create_user(%{})
      disable!(tenant)

      assert {:error, :no_access} =
               LiveUserAuth.resolve_tenant_from_params(%{"tenant_id" => tenant.id}, stranger)
    end
  end

  describe "default tenant selection on mount" do
    test "a user with no current tenant is parked in an enabled membership, not a disabled one" do
      disabled = create_tenant()
      enabled = create_tenant()
      user = create_user(%{})
      create_membership(user, disabled)
      create_membership(user, enabled)
      disable!(disabled)

      user = Ash.get!(ReactiveProxy.Accounts.User, user.id, authorize?: false)
      assert is_nil(user.current_tenant_id)

      socket = mount_socket(user)

      assert socket.assigns.current_tenant_id == enabled.id
    end

    test "a user parked in a tenant that gets disabled is re-homed to an enabled one" do
      disabled = create_tenant()
      enabled = create_tenant()
      user = create_user(%{})
      create_membership(user, disabled)
      create_membership(user, enabled)

      user =
        Ash.update!(user, %{current_tenant_id: disabled.id},
          action: :set_current_tenant,
          authorize?: false
        )

      disable!(disabled)

      socket = mount_socket(Ash.load!(user, [:current_tenant], authorize?: false))

      assert socket.assigns.current_tenant_id == enabled.id
    end

    test "a user whose only tenant is disabled gets no tenant context" do
      tenant = create_tenant()
      user = create_user(%{})
      create_membership(user, tenant)
      disable!(tenant)

      socket = mount_socket(Ash.get!(ReactiveProxy.Accounts.User, user.id, authorize?: false))

      refute Map.has_key?(socket.assigns, :current_tenant_id)
    end
  end

  # Exercises the on_mount tenant resolution without a full LiveView mount:
  # :live_user_required runs load_user_with_tenant + ensure_user_has_tenant,
  # which is the code under test here.
  defp mount_socket(user) do
    socket = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, current_user: user}}

    {:cont, socket} = LiveUserAuth.on_mount(:live_user_required, %{}, %{}, socket)
    socket
  end

  describe "cache invalidation" do
    test "a disable takes effect immediately, without waiting out the cache TTL" do
      tenant = create_tenant()
      user = user_with_membership(tenant)

      # Warm the cache the way a mount does — this is what used to keep the
      # tenant resolvable as enabled for the rest of its five-minute TTL.
      assert {:ok, _} = LiveUserAuth.resolve_tenant_from_params(%{"tenant_id" => tenant.id}, user)

      disable!(tenant)

      assert {:error, :disabled} =
               LiveUserAuth.resolve_tenant_from_params(%{"tenant_id" => tenant.id}, user)
    end

    test "an unrelated tenant update re-warms rather than poisons the entry" do
      tenant = create_tenant()
      user = user_with_membership(tenant)

      assert {:ok, _} = LiveUserAuth.resolve_tenant_from_params(%{"tenant_id" => tenant.id}, user)

      renamed =
        Ash.update!(tenant, %{name: "Renamed #{Ecto.UUID.generate()}"},
          action: :update_basic,
          authorize?: false
        )

      assert {:ok, resolved} =
               LiveUserAuth.resolve_tenant_from_params(%{"tenant_id" => tenant.id}, user)

      assert resolved.name == renamed.name
    end
  end

  describe "tenant list used by the switcher" do
    test "disabled tenants are loaded with their flag so the switcher can filter them" do
      tenant = create_tenant()
      user = user_with_membership(tenant)
      disable!(tenant)

      {:ok, [membership]} =
        ReactiveProxy.Accounts.UserTenantMembership
        |> Ash.Query.filter(user_id == ^user.id)
        |> Ash.Query.load(tenant: Ash.Query.select(Tenant, [:id, :name, :disabled]))
        |> Ash.read(actor: user)

      assert membership.tenant.disabled
    end
  end
end
