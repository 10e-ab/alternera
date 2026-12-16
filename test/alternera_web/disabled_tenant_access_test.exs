defmodule AlterneraWeb.DisabledTenantAccessTest do
  @moduledoc """
  A disabled tenant is not a context anyone works in: it is hidden from the
  tenant switcher, refused as a `?tenant_id=` URL context, and never picked as
  a user's default tenant.
  """
  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  require Ash.Query

  alias Alternera.Accounts.Tenant
  alias Alternera.Accounts.UserTenantMembership
  alias AlterneraWeb.LiveUserAuth

  defp user_with_membership(tenant, attrs \\ %{}) do
    user = create_user(attrs)
    create_membership(user, tenant)
    Ash.get!(Alternera.Accounts.User, user.id, authorize?: false)
  end

  defp disable!(tenant) do
    Ash.update!(tenant, %{disabled: true}, action: :update, authorize?: false)
  end

  defp disable_membership!(user, tenant) do
    {:ok, [membership]} =
      UserTenantMembership.by_user_and_tenant(user.id, tenant.id,
        authorize?: false,
        tenant: tenant.id
      )

    Ash.update!(membership, %{disabled: true}, authorize?: false, tenant: tenant.id)
  end

  defp reload_user(user), do: Ash.get!(Alternera.Accounts.User, user.id, authorize?: false)

  # Tenant switching outside the current tenant is licence-gated; enable it so
  # a refusal below is the membership check, not the licence check (the flash
  # text pins which one fired).
  defp enable_multi_tenant! do
    Alternera.Licensing.put_test_override(:pro, true)
    Alternera.Licensing.put_test_override(:features, %{multi_tenant: true})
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

      user = Ash.get!(Alternera.Accounts.User, user.id, authorize?: false)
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

      socket = mount_socket(Ash.get!(Alternera.Accounts.User, user.id, authorize?: false))

      assert_no_tenant_context(socket)
    end
  end

  # The verdict "no tenant" is recorded where pages read it: the assign AND the
  # user struct, whose persisted `current_tenant_id` still names the tenant
  # that was just refused.
  defp assert_no_tenant_context(socket) do
    assert Map.fetch(socket.assigns, :current_tenant_id) == {:ok, nil}
    assert socket.assigns.current_tenant == nil
    assert socket.assigns.current_user.current_tenant_id == nil
  end

  defp live_assigns(view), do: :sys.get_state(view.pid).socket.assigns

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

  # A disabled MEMBERSHIP (as opposed to a disabled tenant) is honoured by the
  # JSON:API router, the MCP session plug and Checks.ActorTenantMembership.
  # The browser used to ignore it: the user could still list, switch into and
  # work in the tenant.
  describe "disabled membership" do
    test "has_tenant_access?/2 refuses it when memberships are loaded from the DB" do
      tenant = create_tenant()
      user = user_with_membership(tenant)
      assert LiveUserAuth.has_tenant_access?(user, tenant.id)

      disable_membership!(user, tenant)

      refute LiveUserAuth.has_tenant_access?(reload_user(user), tenant.id)
    end

    test "has_tenant_access?/2 refuses it when memberships are preloaded on the user" do
      tenant = create_tenant()
      user = user_with_membership(tenant)
      disable_membership!(user, tenant)

      user = Ash.load!(reload_user(user), [:tenant_memberships], authorize?: false)
      assert [%{disabled: true}] = user.tenant_memberships

      refute LiveUserAuth.has_tenant_access?(user, tenant.id)
    end

    test "resolve_tenant_from_params/2 answers :no_access" do
      tenant = create_tenant()
      user = user_with_membership(tenant)
      disable_membership!(user, tenant)

      assert {:error, :no_access} =
               LiveUserAuth.resolve_tenant_from_params(
                 %{"tenant_id" => tenant.id},
                 reload_user(user)
               )
    end

    test "mount parks the user in an enabled membership, never a disabled one" do
      revoked = create_tenant()
      enabled = create_tenant()
      user = create_user(%{})
      create_membership(user, revoked)
      create_membership(user, enabled)
      disable_membership!(user, revoked)

      socket = mount_socket(reload_user(user))

      assert socket.assigns.current_tenant_id == enabled.id
    end

    test "mount re-homes a user already parked in the revoked tenant" do
      revoked = create_tenant()
      enabled = create_tenant()
      user = create_user(%{})
      create_membership(user, revoked)
      create_membership(user, enabled)

      user =
        Ash.update!(reload_user(user), %{current_tenant_id: revoked.id},
          action: :set_current_tenant,
          authorize?: false
        )

      disable_membership!(user, revoked)

      socket = mount_socket(Ash.load!(reload_user(user), [:current_tenant], authorize?: false))

      assert socket.assigns.current_tenant_id == enabled.id
    end

    test "mount leaves a user parked in a tenant whose membership is still enabled" do
      home = create_tenant()
      other = create_tenant()
      user = create_user(%{})
      create_membership(user, home)
      create_membership(user, other)

      user =
        Ash.update!(reload_user(user), %{current_tenant_id: home.id},
          action: :set_current_tenant,
          authorize?: false
        )

      disable_membership!(user, other)

      socket = mount_socket(Ash.load!(reload_user(user), [:current_tenant], authorize?: false))

      assert socket.assigns.current_tenant_id == home.id
    end

    test "a user whose only membership is revoked gets no tenant context" do
      revoked = create_tenant()
      user = create_user(%{})
      create_membership(user, revoked)

      user =
        Ash.update!(reload_user(user), %{current_tenant_id: revoked.id},
          action: :set_current_tenant,
          authorize?: false
        )

      disable_membership!(user, revoked)

      socket = mount_socket(Ash.load!(reload_user(user), [:current_tenant], authorize?: false))

      assert_no_tenant_context(socket)
    end

    # G15: pages read the tab's tenant off `@current_user.current_tenant_id`,
    # whose persisted value still names the revoked tenant. The monitor
    # subscribed to that tenant's live traffic and the header showed (and let
    # the ex-member acknowledge) its notifications.
    test "the monitor of a user whose only membership is revoked serves nothing of it",
         %{conn: conn} do
      revoked = create_tenant()
      user = create_user(%{timezone: "UTC"})
      create_membership(user, revoked)

      user =
        Ash.update!(reload_user(user), %{current_tenant_id: revoked.id},
          action: :set_current_tenant,
          authorize?: false
        )

      title = "Revoked tenant notice #{System.unique_integer([:positive])}"

      Alternera.Accounts.Notification
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: revoked.id,
        category: :certificate_expiry,
        severity: :warning,
        title: title,
        message: "Only members may see this.",
        reference_id: "g15_#{System.unique_integer([:positive])}"
      })
      |> Ash.create!(actor: Alternera.SystemActor.new(), tenant: revoked.id)

      conn = log_in_user(conn, user)

      # Control: while the membership holds, the notice is shown.
      {:ok, member_view, _html} = live(conn, "/monitor?monitor_tab=http")
      assert render(member_view) =~ title
      assert live_assigns(member_view).current_tenant_id == revoked.id

      disable_membership!(user, revoked)

      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=http")
      assigns = live_assigns(view)

      assert assigns.current_tenant_id == nil
      assert assigns.current_user.current_tenant_id == nil
      assert assigns.stream_buffer_ref == nil
      refute render(view) =~ title
    end

    test "the rendered tenant switcher omits it", %{conn: conn} do
      enable_multi_tenant!()
      home = create_tenant()
      revoked = create_tenant()
      user = create_user(%{timezone: "UTC"})
      create_membership(user, home)
      create_membership(user, revoked)

      user =
        Ash.update!(reload_user(user), %{current_tenant_id: home.id},
          action: :set_current_tenant,
          authorize?: false
        )

      disable_membership!(user, revoked)

      {:ok, view, _html} = live(log_in_user(conn, user), "/monitor?monitor_tab=http")

      hrefs =
        view
        |> render()
        |> Floki.parse_fragment!()
        |> Floki.find("a[data-tenant-switch]")
        |> Floki.attribute("href")

      assert Enum.any?(hrefs, &(&1 =~ home.id)),
             "the switcher rendered no links: #{inspect(hrefs)}"

      refute Enum.any?(hrefs, &(&1 =~ revoked.id)),
             "a disabled membership must not be offered by the switcher: #{inspect(hrefs)}"
    end

    test "POST /switch-tenant refuses it and leaves the current tenant alone", %{conn: conn} do
      enable_multi_tenant!()
      home = create_tenant()
      revoked = create_tenant()
      user = create_user(%{})
      create_membership(user, home)
      create_membership(user, revoked)

      user =
        Ash.update!(reload_user(user), %{current_tenant_id: home.id},
          action: :set_current_tenant,
          authorize?: false
        )

      disable_membership!(user, revoked)

      conn = conn |> log_in_user(user) |> post("/switch-tenant/#{revoked.id}")

      assert redirected_to(conn)
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "don't have access"
      assert reload_user(user).current_tenant_id == home.id
    end

    test "POST /switch-tenant still works for an enabled membership", %{conn: conn} do
      enable_multi_tenant!()
      home = create_tenant()
      other = create_tenant()
      user = create_user(%{})
      create_membership(user, home)
      create_membership(user, other)

      user =
        Ash.update!(reload_user(user), %{current_tenant_id: home.id},
          action: :set_current_tenant,
          authorize?: false
        )

      conn = conn |> log_in_user(user) |> post("/switch-tenant/#{other.id}")

      assert redirected_to(conn)
      assert is_nil(Phoenix.Flash.get(conn.assigns.flash, :error))
      assert reload_user(user).current_tenant_id == other.id
    end
  end

  describe "tenant list used by the switcher" do
    test "disabled tenants are loaded with their flag so the switcher can filter them" do
      tenant = create_tenant()
      user = user_with_membership(tenant)
      disable!(tenant)

      {:ok, [membership]} =
        Alternera.Accounts.UserTenantMembership
        |> Ash.Query.filter(user_id == ^user.id)
        |> Ash.Query.load(tenant: Ash.Query.select(Tenant, [:id, :name, :disabled]))
        |> Ash.read(actor: user)

      assert membership.tenant.disabled
    end
  end
end
