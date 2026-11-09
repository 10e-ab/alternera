defmodule AlterneraProxyWeb.SettingsUserTabAssistantTest do
  @moduledoc """
  The "Assistant" card on the user's Settings page (spec 057, D3): shown to
  whoever the assistant is offered to in their current tenant. It picks the
  user's backend (spec 059): the default or a backend offered to them. The
  coding agent's folders are the installation's, not on this card. Nobody
  sees the card while the assistant is unavailable to them.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.User
  alias AlterneraProxy.Assistant.Backends
  alias AlterneraProxy.Assistant.TenantConfig
  alias AlterneraProxy.SystemSettings

  @path "/settings?settings_tab=assistant"
  @card "#settings-assistant-card"
  @form "#settings-assistant-form"

  # An OpenAI-compatible backend on the loopback: usable without a key.
  @local_openai %{
    "openai_api" => %{
      "enabled" => true,
      "base_url" => "http://127.0.0.1:11434/v1",
      "model" => "llama3"
    }
  }

  defp reload(user), do: Ash.get!(User, user.id, authorize?: false)

  describe "a super admin" do
    setup %{conn: conn} do
      tenant = create_tenant()
      user = create_user(%{is_super_admin: true, current_tenant_id: tenant.id})
      {:ok, conn: log_in_user(conn, user), user: user}
    end

    test "sees the card, without folder fields", %{conn: conn} do
      {:ok, view, _html} = live(conn, @path)
      assert has_element?(view, @card)
      assert has_element?(view, @form)
      refute has_element?(view, "#settings-assistant-working-dir-wrap")
      refute has_element?(view, "#settings-assistant-extra-dirs-wrap")
    end

    test "does not see it while the assistant is switched off", %{conn: conn} do
      SystemSettings.put_test_override(:assistant, %{enabled: false})
      # The page is not offered: the link opens Preferences.
      {:ok, view, _html} =
        conn |> live(@path) |> follow_redirect(conn, "/settings?settings_tab=preferences")

      refute has_element?(view, "#settings-nav-assistant")
      refute has_element?(view, @card)
    end

    test "the backend select lists the default and the usable backends only", %{conn: conn} do
      SystemSettings.put_test_override(:assistant, %{backends: @local_openai})
      {:ok, view, _html} = live(conn, @path)

      assert has_element?(
               view,
               "#settings-assistant-backend option[value='']",
               "Default (#{Backends.label("claude_code")})"
             )

      assert has_element?(view, "#settings-assistant-backend option[value='claude_code']")
      assert has_element?(view, "#settings-assistant-backend option[value='openai_api']")
      # Not switched on.
      refute has_element?(view, "#settings-assistant-backend option[value='anthropic_api']")
    end

    test "saves the chosen backend, and the default again", %{conn: conn, user: user} do
      SystemSettings.put_test_override(:assistant, %{backends: @local_openai})
      {:ok, view, _html} = live(conn, @path)

      view
      |> form(@form, %{"assistant" => %{"backend" => "openai_api"}})
      |> render_change()

      assert has_element?(view, "#settings-assistant-saved", "Saved")
      assert reload(user).assistant_backend == "openai_api"

      assert has_element?(
               view,
               "#settings-assistant-backend option[value='openai_api'][selected]"
             )

      view
      |> form(@form, %{"assistant" => %{"backend" => ""}})
      |> render_change()

      assert reload(user).assistant_backend == nil
    end

    test "turns the pipeline editor's Suggest off for themselves, and on again", %{
      conn: conn,
      user: user
    } do
      {:ok, view, _html} = live(conn, @path)
      assert has_element?(view, "#settings-assistant-pipeline-suggestions[checked]")

      view
      |> form(@form, %{"assistant" => %{"pipeline_suggestions" => "false"}})
      |> render_change()

      refute reload(user).pipeline_suggestions
      refute has_element?(view, "#settings-assistant-pipeline-suggestions[checked]")

      view
      |> form(@form, %{"assistant" => %{"pipeline_suggestions" => "true"}})
      |> render_change()

      assert reload(user).pipeline_suggestions
    end

    test "picks card groups to run without asking, among those the tenant allows", %{
      conn: conn,
      user: user
    } do
      {:ok, view, _html} = live(conn, @path)
      chips = "#settings-assistant-auto-approve input[type=checkbox]"
      assert has_element?(view, chips <> "[value=deletes]")
      refute has_element?(view, chips <> "[checked]")

      view
      |> form(@form, %{"assistant" => %{"auto_approve" => ["", "deletes", "writes"]}})
      |> render_change()

      assert reload(user).assistant_auto_approve == [:writes, :deletes]
      assert has_element?(view, chips <> "[value=deletes][checked]")

      # A group the tenant does not allow is not offered, and a save keeps
      # the stored choice for it (the list is one across tenants).
      {:ok, _config} =
        TenantConfig.put(
          user.current_tenant_id,
          %{auto_approve: [:writes, :settings]},
          user
        )

      {:ok, view, _html} = live(conn, @path)
      refute has_element?(view, chips <> "[value=deletes]")

      view
      |> form(@form, %{"assistant" => %{"auto_approve" => ["", "settings"]}})
      |> render_change()

      assert reload(user).assistant_auto_approve == [:deletes, :settings]

      {:ok, _config} =
        TenantConfig.put(
          user.current_tenant_id,
          %{auto_approve: []},
          user
        )

      {:ok, view, _html} = live(conn, @path)
      refute has_element?(view, "#settings-assistant-auto-approve")
      assert has_element?(view, "#settings-assistant-auto-approve-none")
    end
  end

  describe "a member" do
    setup %{conn: conn} do
      tenant = create_tenant()
      # Setting the current tenant makes the user a member of it.
      user = create_user(%{current_tenant_id: tenant.id})
      {:ok, conn: log_in_user(conn, user), user: user}
    end

    test "does not see the card while no backend is offered to them", %{conn: conn} do
      # The page is not offered: the link opens Preferences.
      {:ok, view, _html} =
        conn |> live(@path) |> follow_redirect(conn, "/settings?settings_tab=preferences")

      refute has_element?(view, "#settings-nav-assistant")
      refute has_element?(view, @card)
    end

    test "picks a backend once one is shared", %{conn: conn, user: user} do
      SystemSettings.put_test_override(:assistant, %{
        backends: %{"claude_code" => %{"shared" => true}}
      })

      {:ok, view, _html} = live(conn, @path)
      assert has_element?(view, @card)
      assert has_element?(view, "#settings-assistant-backend option[value='claude_code']")

      view
      |> form(@form, %{"assistant" => %{"backend" => "claude_code"}})
      |> render_change()

      assert reload(user).assistant_backend == "claude_code"
    end
  end
end
