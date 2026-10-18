defmodule ReactiveProxyWeb.AdminSystemTabAssistantTest do
  @moduledoc """
  The "Assistant" card on Admin → System (spec 057, C2, C6 narrowed by D5):
  what detection found, the installation switch and the retention. The tab
  shows when `:multi_user` is licensed, or when the `:assistant` gate is
  licensed and a coding agent was found; in the second case a super admin
  without `:super_admin_bypass` is admitted to that tab only. The Email card
  stays on `:multi_user`.
  """

  # async: false — the save test writes the singleton installation_settings
  # row and refreshes the shared :persistent_term cache of the assistant settings.
  use ReactiveProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Assistant.Availability
  alias ReactiveProxy.Licensing
  alias ReactiveProxy.SystemSettings

  @path "/admin?admin_tab=system"
  @card "#system-assistant-card"
  @form "#system-assistant-form"

  setup %{conn: conn} do
    admin = create_user(%{is_super_admin: true})
    {:ok, conn: log_in_user(conn, admin), admin: admin}
  end

  defp features(overrides),
    do:
      Licensing.put_test_override(
        :features,
        Map.merge(Map.new(Licensing.configured_features()), overrides)
      )

  describe "with multi_user licensed" do
    setup do
      features(%{super_admin_bypass: true, multi_user: true, assistant: true})
    end

    test "the card shows the agent's path, its version, the switch and the retention", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, @path)

      assert has_element?(view, @card)
      assert has_element?(view, "#system-email-card")
      assert has_element?(view, "#system-assistant-detection", Availability.executable())
      assert has_element?(view, "#system-assistant-enabled:not([disabled])")
      assert has_element?(view, "#system-assistant-retention-days")
    end

    test "saving the switch and the retention goes through SystemSettings", %{conn: conn} do
      on_exit(fn -> SystemSettings.clear_assistant_cache() end)
      {:ok, view, _html} = live(conn, @path)

      view
      |> form(@form, %{"assistant" => %{"enabled" => "true", "retention_days" => "12"}})
      |> render_submit()

      assert_push_event(view, "notification", %{type: "success"})
      assert %{enabled: true, retention_days: 12} = SystemSettings.assistant()
    end

    test "a retention outside 1..3650 is refused on its field", %{conn: conn} do
      {:ok, view, _html} = live(conn, @path)

      view
      |> form(@form, %{"assistant" => %{"enabled" => "true", "retention_days" => "0"}})
      |> render_submit()

      assert has_element?(view, "#system-assistant-retention-days-error")
    end

    test "no agent found: the reason, and the switch disabled", %{conn: conn} do
      Availability.put_test_override(:detection, %{found?: false, reason: :not_on_path})
      {:ok, view, _html} = live(conn, @path)

      assert has_element?(view, "#system-assistant-detection", "No coding agent found")
      assert has_element?(view, "#system-assistant-enabled[disabled]")
    end
  end

  describe "C6: without multi_user" do
    test "with the assistant licensed and an agent found, a super admin without the bypass gets the System tab",
         %{conn: conn} do
      features(%{super_admin_bypass: false, multi_user: false, assistant: true})

      {:ok, view, _html} = live(conn, @path)

      assert has_element?(view, "#system-tab")
      assert has_element?(view, @card)
      refute has_element?(view, "#system-email-card")
      refute has_element?(view, "#admin-tabs [data-tab-item][phx-value-tab='tenants']")
    end

    test "a super admin without the bypass cannot reach the other tabs", %{conn: conn} do
      features(%{super_admin_bypass: false, multi_user: false, assistant: true})

      assert {:error, {:redirect, %{to: "/"}}} = live(conn, "/admin?admin_tab=tenants")
    end

    test "with neither, /admin redirects as before", %{conn: conn} do
      features(%{super_admin_bypass: false, multi_user: false, assistant: false})

      assert {:error, {:redirect, %{to: "/"}}} = live(conn, @path)
    end

    test "with the assistant licensed but no agent found, /admin redirects", %{conn: conn} do
      features(%{super_admin_bypass: false, multi_user: false, assistant: true})
      Availability.put_test_override(:detection, %{found?: false, reason: :not_on_path})

      assert {:error, {:redirect, %{to: "/"}}} = live(conn, @path)
    end

    test "a member is still redirected", %{conn: conn} do
      features(%{super_admin_bypass: false, multi_user: false, assistant: true})
      member = create_user(%{})

      assert {:error, {:redirect, %{to: "/"}}} = live(log_in_user(conn, member), @path)
    end
  end
end
