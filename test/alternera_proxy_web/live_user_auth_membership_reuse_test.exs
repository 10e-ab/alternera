defmodule AlterneraProxyWeb.LiveUserAuthMembershipReuseTest do
  @moduledoc """
  `LiveUserAuth.on_mount/4` reads the user's memberships ONCE per mount and
  answers every tenant question from that one list. The list is uncapped; the
  Free-tier "one tenant" cap applies to the switcher's `:user_tenants` list
  alone.

  That split is the whole point of this module. The cap used to live inside the
  single loader both the access check and the switcher list called, so on the
  Free tier a user holding more than one membership — which a licence lapse
  leaves behind — was refused every tenant but whichever one came back first.
  `config/test.exs` sets `pro: true`, so nothing in the suite exercised that
  path; these tests turn the feature off explicitly.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Licensing
  alias AlterneraProxyWeb.LiveUserAuth

  # Two memberships, parked on the SECOND one — so a cap that keeps only the
  # first list entry cannot accidentally pass.
  defp user_with_two_tenants do
    first = create_tenant()
    second = create_tenant()
    user = create_user(%{})
    create_membership(user, first)
    create_membership(user, second)

    user =
      Ash.update!(reload_user(user), %{current_tenant_id: second.id},
        action: :set_current_tenant,
        authorize?: false
      )

    {user, first, second}
  end

  defp reload_user(user), do: Ash.get!(AlterneraProxy.Accounts.User, user.id, authorize?: false)

  # Replaces the features map rather than merging into it, so this turns off
  # every non-free feature for the calling process, not just `:multi_tenant`.
  # The fixtures here are ordinary tenant users, so nothing else is in play.
  defp free_tier! do
    Licensing.put_test_override(:pro, false)
    Licensing.put_test_override(:features, %{multi_tenant: false})
  end

  # Mounts through `on_mount/4` without a LiveView process, so the
  # process-dictionary licensing override above is in scope for the code under
  # test.
  defp mount_socket(user, params \\ %{}) do
    socket = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, current_user: user}}

    {:cont, socket} = LiveUserAuth.on_mount(:live_user_required, params, %{}, socket)
    socket
  end

  describe "the Free-tier cap applies to the switcher list, not to access" do
    test "a second membership is still accessible" do
      free_tier!()
      {user, first, second} = user_with_two_tenants()
      user = Ash.load!(user, [:current_tenant], authorize?: false)

      assert LiveUserAuth.has_tenant_access?(user, first.id)
      assert LiveUserAuth.has_tenant_access?(user, second.id)
    end

    test "a `?tenant_id=` context resolves for either membership" do
      free_tier!()
      {user, first, second} = user_with_two_tenants()

      assert {:ok, resolved_first} =
               LiveUserAuth.resolve_tenant_from_params(%{"tenant_id" => first.id}, user)

      assert resolved_first.id == first.id

      assert {:ok, resolved_second} =
               LiveUserAuth.resolve_tenant_from_params(%{"tenant_id" => second.id}, user)

      assert resolved_second.id == second.id
    end

    test "mount honours a `?tenant_id=` for the membership the cap would drop" do
      free_tier!()
      {user, first, _second} = user_with_two_tenants()
      user = Ash.load!(user, [:current_tenant], authorize?: false)

      socket = mount_socket(user, %{"tenant_id" => first.id})

      assert socket.assigns.current_tenant_id == first.id
      assert socket.assigns.tenant_from_url
    end

    test "mount leaves the user on their stored default rather than re-homing" do
      free_tier!()
      {user, _first, second} = user_with_two_tenants()
      user = Ash.load!(user, [:current_tenant], authorize?: false)

      socket = mount_socket(user)

      assert socket.assigns.current_tenant_id == second.id
    end

    test "the switcher list is capped to one entry" do
      free_tier!()
      {user, _first, _second} = user_with_two_tenants()
      user = Ash.load!(user, [:current_tenant], authorize?: false)

      socket = mount_socket(user)

      assert length(socket.assigns.user_tenants) == 1
    end
  end

  describe "with multi_tenant licensed" do
    test "the switcher list carries every membership" do
      Licensing.put_test_override(:pro, true)
      Licensing.put_test_override(:features, %{multi_tenant: true})

      {user, first, second} = user_with_two_tenants()
      user = Ash.load!(user, [:current_tenant], authorize?: false)

      socket = mount_socket(user)

      assert MapSet.new(socket.assigns.user_tenants, & &1.tenant_id) ==
               MapSet.new([first.id, second.id])
    end
  end
end
