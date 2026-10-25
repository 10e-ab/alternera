defmodule ReactiveProxyWeb.SettingsUserTabAssistantTest do
  @moduledoc """
  The "Assistant" card on the user's Settings page (spec 057, D3): shown to
  whoever the assistant is offered to in their current tenant. It picks the
  user's backend (spec 059): the default or a backend offered to them, with
  a note while it is an API backend. A super admin also names the folders
  the coding agent works in, checked on save; nobody else is offered them.
  Nobody sees the card while the assistant is unavailable to them.
  """

  use ReactiveProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Accounts.User
  alias ReactiveProxy.Assistant.Backends
  alias ReactiveProxy.SystemSettings

  @moduletag :tmp_dir
  @path "/settings?settings_tab=user"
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

    test "sees the card when the assistant is available", %{conn: conn} do
      {:ok, view, _html} = live(conn, @path)
      assert has_element?(view, @card)
      assert has_element?(view, @form)
    end

    test "does not see it while the assistant is switched off", %{conn: conn} do
      SystemSettings.put_test_override(:assistant, %{enabled: false})
      {:ok, view, _html} = live(conn, @path)
      refute has_element?(view, @card)
    end

    test "saving an existing folder and extra folders persists them", %{
      conn: conn,
      user: user,
      tmp_dir: dir
    } do
      extra = Path.join(dir, "extra")
      File.mkdir_p!(extra)

      {:ok, view, _html} = live(conn, @path)

      view
      |> form(@form, %{"assistant" => %{"working_dir" => dir, "extra_dirs" => extra <> "\n"}})
      |> render_submit()

      assert_push_event(view, "notification", %{type: "success"})
      saved = reload(user)
      assert saved.assistant_working_dir == dir
      assert saved.assistant_extra_dirs == [extra]
    end

    test "a folder that does not exist shows the reason and is not stored", %{
      conn: conn,
      user: user,
      tmp_dir: dir
    } do
      missing = Path.join(dir, "missing")
      {:ok, view, _html} = live(conn, @path)

      view
      |> form(@form, %{"assistant" => %{"working_dir" => missing, "extra_dirs" => ""}})
      |> render_submit()

      assert has_element?(
               view,
               "#settings-assistant-working-dir-wrap .text-red-600",
               "does not exist"
             )

      assert reload(user).assistant_working_dir == nil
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
      refute has_element?(view, "#settings-assistant-api-backend-note")
    end

    test "choosing an API backend shows the folder note and saves the choice", %{
      conn: conn,
      user: user
    } do
      SystemSettings.put_test_override(:assistant, %{backends: @local_openai})
      {:ok, view, _html} = live(conn, @path)

      view
      |> form(@form, %{"assistant" => %{"backend" => "openai_api"}})
      |> render_change()

      assert has_element?(view, "#settings-assistant-api-backend-note")

      view
      |> form(@form, %{
        "assistant" => %{"backend" => "openai_api", "working_dir" => "", "extra_dirs" => ""}
      })
      |> render_submit()

      assert_push_event(view, "notification", %{type: "success"})
      assert reload(user).assistant_backend == "openai_api"

      assert has_element?(
               view,
               "#settings-assistant-backend option[value='openai_api'][selected]"
             )

      view
      |> form(@form, %{"assistant" => %{"backend" => "", "working_dir" => "", "extra_dirs" => ""}})
      |> render_submit()

      assert reload(user).assistant_backend == nil
    end

    test "an API installation default shows the note under the default choice", %{conn: conn} do
      SystemSettings.put_test_override(:assistant, %{
        backends: @local_openai,
        default_backend: "openai_api"
      })

      {:ok, view, _html} = live(conn, @path)

      assert has_element?(
               view,
               "#settings-assistant-backend option[value='']",
               Backends.label("openai_api")
             )

      assert has_element?(view, "#settings-assistant-api-backend-note")
    end

    test "an invalid extra folder shows the reason", %{conn: conn} do
      {:ok, view, _html} = live(conn, @path)

      view
      |> form(@form, %{"assistant" => %{"working_dir" => "", "extra_dirs" => "relative/dir"}})
      |> render_submit()

      assert has_element?(view, "#settings-assistant-extra-dirs-wrap .text-red-600", "absolute")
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
      {:ok, view, _html} = live(conn, @path)
      refute has_element?(view, @card)
    end

    test "picks a backend once one is shared, and is offered no folders", %{
      conn: conn,
      user: user
    } do
      SystemSettings.put_test_override(:assistant, %{
        backends: %{"claude_code" => %{"shared" => true}}
      })

      {:ok, view, _html} = live(conn, @path)
      assert has_element?(view, @card)
      assert has_element?(view, "#settings-assistant-backend option[value='claude_code']")
      refute has_element?(view, "#settings-assistant-working-dir-wrap")
      refute has_element?(view, "#settings-assistant-extra-dirs-wrap")

      view
      |> form(@form, %{"assistant" => %{"backend" => "claude_code"}})
      |> render_submit()

      user = reload(user)
      assert user.assistant_backend == "claude_code"
      assert user.assistant_working_dir == nil
    end
  end
end
