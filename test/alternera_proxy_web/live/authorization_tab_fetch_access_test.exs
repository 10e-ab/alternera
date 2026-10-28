defmodule AlterneraProxyWeb.AuthorizationTabFetchAccessTest do
  @moduledoc """
  "Fetch token now" on the Authorization tab forces a fetch with the
  profile's stored credentials at its token endpoint, so it needs the tenant
  admin or test admin role (`AlterneraProxyWeb.TestWriteAccess`), the one
  that may run a probe by hand. A `log_viewer` keeps the list and its token
  status but gets no button, and a `fetch_token_now` event pushed by hand is
  refused without a fetch.

  The tenant page admits only tenant admins and the licensed super admin
  (`AlterneraProxyWeb.AuthorizationTabTest` explains), so the tab is mounted
  in an isolated host LiveView here to put the other roles in front of it.
  The host shows the tab's notification, which the real page turns into a
  toast.

  Nothing here leaves the machine: the profiles hold a static token, which a
  fetch serves from the profile itself.
  """

  # async: false — the module-level Logger override below is process-global.
  use AlterneraProxyWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Testing.{AuthProfile, AuthTokenCache}

  @denied "You don't have permission to fetch tokens"
  @tab "#authorization-tab"
  @table "#auth-profiles-table"

  defmodule HostLive do
    @moduledoc false
    use AlterneraProxyWeb, :live_view

    alias AlterneraProxyWeb.TenantShow.AuthorizationTab

    @impl true
    def mount(_params, %{"tenant" => tenant, "user" => user, "is_admin" => is_admin}, socket) do
      {:ok, assign(socket, tenant: tenant, current_user: user, is_admin: is_admin, notice: nil)}
    end

    @impl true
    def handle_info({:authorization_tab_notify, {level, message}}, socket) do
      {:noreply, assign(socket, notice: %{level: level, message: message})}
    end

    @impl true
    def render(assigns) do
      ~H"""
      <p :if={@notice} id="tab-notice" data-level={@notice.level}>{@notice.message}</p>
      <.live_component
        module={AuthorizationTab}
        id="authorization-tab"
        tenant={@tenant}
        current_user={@current_user}
        is_admin={@is_admin}
      />
      """
    end
  end

  setup do
    # The test env runs at `level: :none`. A module-scoped level lets the
    # refusals through without unmuting anything else.
    Logger.put_module_level(AlterneraProxyWeb.TestWriteAccess, :warning)
    on_exit(fn -> Logger.delete_module_level(AlterneraProxyWeb.TestWriteAccess) end)

    tenant = create_tenant()

    profile =
      AuthProfile
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Fetchable #{System.unique_integer([:positive])}",
          host_pattern: "host-#{System.unique_integer([:positive])}.example.com",
          grant_type: :static_token,
          static_token: "tok-#{System.unique_integer([:positive])}"
        },
        tenant: tenant.id
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    {:ok, tenant: tenant, profile: profile}
  end

  # The tab as the tenant page would render it for `user`.
  defp mount_tab(tenant, user, role) do
    live_isolated(build_conn(), HostLive,
      session: %{"tenant" => tenant, "user" => user, "is_admin" => role == "tenant_admin"}
    )
  end

  defp fetch_button(profile), do: "#fetch-token-#{profile.id}"

  defp refute_fetched(view, tenant, profile) do
    # Nothing is left running that could still change the status.
    render_async(view)

    assert has_element?(view, @table, "no token")
    refute has_element?(view, @table, "valid")
    refute match?(%{state: :valid}, AuthTokenCache.status(tenant.id, profile.id, nil))
  end

  describe "a log_viewer" do
    setup %{tenant: tenant} do
      {:ok, user: MaskingFixtures.member(tenant, "log_viewer")}
    end

    test "sees the token status but no Fetch token now button", %{
      tenant: tenant,
      user: user,
      profile: profile
    } do
      {:ok, view, _html} = mount_tab(tenant, user, "log_viewer")

      assert has_element?(view, @table, profile.name)
      assert has_element?(view, @table, "no token")

      refute has_element?(view, fetch_button(profile))
      refute has_element?(view, "[phx-click='fetch_token_now']")
    end

    test "is refused when fetch_token_now is pushed by hand", %{
      tenant: tenant,
      user: user,
      profile: profile
    } do
      {:ok, view, _html} = mount_tab(tenant, user, "log_viewer")

      log =
        capture_log(fn ->
          view |> with_target(@tab) |> render_click("fetch_token_now", %{"id" => profile.id})
        end)

      assert has_element?(view, "#tab-notice[data-level='error']", @denied)
      assert log =~ "AuthorizationTab fetch_token_now refused"
      refute_fetched(view, tenant, profile)
    end
  end

  for role <- ["test_admin", "tenant_admin"] do
    describe "a #{role}" do
      setup %{tenant: tenant} do
        {:ok, user: MaskingFixtures.member(tenant, unquote(role))}
      end

      test "gets Fetch token now and the fetch updates the status", %{
        tenant: tenant,
        user: user,
        profile: profile
      } do
        {:ok, view, _html} = mount_tab(tenant, user, unquote(role))

        assert has_element?(view, @table, "no token")
        assert has_element?(view, fetch_button(profile))

        view |> element(fetch_button(profile)) |> render_click()
        render_async(view)

        assert has_element?(view, @table, "valid")

        assert has_element?(
                 view,
                 "#tab-notice[data-level='success']",
                 "Token fetched for #{profile.name}"
               )
      end
    end
  end

  describe "a test_admin demoted while the tab is open" do
    test "is refused at the click and loses the button", %{tenant: tenant, profile: profile} do
      user = MaskingFixtures.member(tenant, "test_admin")
      {:ok, view, _html} = mount_tab(tenant, user, "test_admin")
      assert has_element?(view, fetch_button(profile))

      MaskingFixtures.set_role(user, tenant, "log_viewer")

      log =
        capture_log(fn ->
          view |> element(fetch_button(profile)) |> render_click()
        end)

      assert has_element?(view, "#tab-notice[data-level='error']", @denied)
      assert log =~ "AuthorizationTab fetch_token_now refused"
      refute has_element?(view, fetch_button(profile))
      refute_fetched(view, tenant, profile)
    end
  end
end
