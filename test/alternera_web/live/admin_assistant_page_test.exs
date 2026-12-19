defmodule AlterneraWeb.AdminAssistantPageTest do
  @moduledoc """
  The "Assistant" card on Admin → Assistant (spec 057, C2, C6 narrowed by D5):
  what detection found, the installation switch, the retention and (spec
  059) the backends with their keys and the default backend. The page shows
  when `:multi_user` is licensed, or when the `:assistant` gate is licensed
  (no coding agent needed: an API backend can run without it); in the second
  case a super admin without `:super_admin_bypass` is admitted to the System pages
  only. The Email page stays on `:multi_user`.
  """

  # async: false — the save test writes the singleton installation_settings
  # row and refreshes the shared :persistent_term cache of the assistant settings.
  use AlterneraWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Assistant.Availability
  alias Alternera.Assistant.Backends
  alias Alternera.Assistant.Folders
  alias Alternera.Assistant.TenantConfig
  alias Alternera.Licensing
  alias Alternera.SystemSettings

  @path "/admin?admin_tab=assistant"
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
      assert has_element?(view, "#admin-nav-assistant[aria-current='page']")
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

      assert has_element?(view, "#system-assistant-retention-days-wrap .text-red-600")
    end

    test "no agent found: the reason, the CLI backend's status, and the switch still editable",
         %{conn: conn} do
      Availability.put_test_override(:detection, %{found?: false, reason: :not_on_path})
      {:ok, view, _html} = live(conn, @path)

      assert has_element?(view, "#system-assistant-detection", "No coding agent found")
      assert has_element?(view, "#system-assistant-enabled:not([disabled])")

      assert has_element?(
               view,
               "#system-assistant-backend-claude_code-status[data-problem='not_found']"
             )

      assert has_element?(view, "#system-assistant-enabled-note")
      refute has_element?(view, "#system-assistant-container-note")
    end

    test "in a container without an agent, the CLI backend is off and the card says why",
         %{conn: conn} do
      Availability.put_test_override(:detection, %{
        found?: false,
        reason: :not_on_path,
        container?: true
      })

      {:ok, view, _html} = live(conn, @path)

      assert has_element?(view, "#system-assistant-container-note", "host.docker.internal")

      assert has_element?(
               view,
               "#system-assistant-backend-claude_code-status[data-problem='disabled']"
             )
    end

    test "the switch is the installation's, where tenants have their own", %{conn: conn} do
      {:ok, view, _html} = live(conn, @path)

      assert has_element?(
               view,
               "#system-assistant-form",
               "Allow the assistant on this installation"
             )

      assert has_element?(view, "#system-assistant-tenants-note")
      assert has_element?(view, "#system-assistant-backend-claude_code-shared")
    end
  end

  describe "C6: a super admin without the bypass" do
    test "gets the System pages alone with multi_user", %{conn: conn} do
      features(%{super_admin_bypass: false, multi_user: true, assistant: true})

      {:ok, view, _html} = live(conn, @path)

      assert has_element?(view, @card)
      assert has_element?(view, "#admin-nav-email")
      assert has_element?(view, "#admin-nav-allowed_addresses")
      refute has_element?(view, "#admin-nav-tenants")
      refute has_element?(view, "#admin-nav-license")
      assert {:error, {:redirect, %{to: "/"}}} = live(conn, "/admin?admin_tab=tenants")
    end

    test "on a single-user install finds the card on the tenant page instead", %{
      conn: conn,
      admin: admin
    } do
      features(%{super_admin_bypass: false, multi_user: false, assistant: true})
      tenant = create_tenant()
      create_membership(admin, tenant, "tenant_admin")
      # The card's save fills the settings cache, which outlives the sandbox.
      on_exit(fn -> SystemSettings.clear_assistant_cache() end)

      assert {:error, {:redirect, %{to: "/"}}} = live(conn, @path)

      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=assistant")

      # One Assistant card: the installation's, with the tenant's data
      # access in it. No tenant card, so no second switch. Like the page's
      # other settings it is an open form that edits in place.
      refute has_element?(view, "#tenant-settings-assistant")
      assert has_element?(view, "#system-assistant-form", "Turn on the assistant")
      refute has_element?(view, "#system-assistant-backend-claude_code-shared")
      assert has_element?(view, "#system-assistant-unsaved", "No unsaved changes")

      # A change counts in the save bar, the tenant page asks before
      # leaving, and Discard puts back what was saved.
      view
      |> form("#system-assistant-form", %{"assistant" => %{"retention_days" => "abc"}})
      |> render_change()

      assert has_element?(view, "#system-assistant-unsaved", "1 unsaved change")
      view |> element("#tenant-nav-overview") |> render_click()
      assert has_element?(view, "#system-assistant-leave-question", "open Overview")
      view |> element("#system-assistant-keep-editing") |> render_click()

      view |> element("#system-assistant-discard") |> render_click()
      assert has_element?(view, "#system-assistant-unsaved", "No unsaved changes")
      refute has_element?(view, "#system-assistant-retention-days-wrap", "whole number")

      assert has_element?(
               view,
               "#system-assistant-data-access option[value='config_only'][selected]"
             )

      # A switch the tenant had turned off before counts for nothing here.
      {:ok, _} = TenantConfig.put(tenant.id, %{enabled: false}, admin)
      assert Alternera.Assistant.Access.may_use?(admin, tenant.id)

      view
      |> form("#system-assistant-form", %{"assistant" => %{"assistant_data_access" => "masked"}})
      |> render_submit()

      assert Ash.get!(Alternera.Accounts.Tenant, tenant.id, authorize?: false).assistant_data_access ==
               :masked

      # The form stays open on the saved level, with nothing unsaved.
      assert has_element?(view, "#system-assistant-unsaved", "No unsaved changes")

      assert has_element?(
               view,
               "#system-assistant-data-access option[value='masked'][selected]"
             )
    end

    test "the System tab's own card has no data access select", %{conn: conn} do
      {:ok, view, _html} = live(conn, @path)
      refute has_element?(view, "#system-assistant-data-access")
    end

    test "with neither, /admin redirects as before", %{conn: conn} do
      features(%{super_admin_bypass: false, multi_user: false, assistant: false})

      assert {:error, {:redirect, %{to: "/"}}} = live(conn, @path)
    end

    test "a member is still redirected", %{conn: conn} do
      features(%{super_admin_bypass: false, multi_user: true, assistant: true})
      member = create_user(%{})

      assert {:error, {:redirect, %{to: "/"}}} = live(log_in_user(conn, member), @path)
    end
  end

  describe "on the System tab" do
    test "the card is an open form with the save bar, like the other settings pages", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, @path)

      assert has_element?(view, "#system-assistant-form")
      assert has_element?(view, "#system-assistant-save")
    end
  end

  describe "sharing with tenants" do
    test "a backend's share box is saved with the card", %{conn: conn} do
      on_exit(fn -> Alternera.SystemSettings.clear_assistant_cache() end)
      {:ok, view, _html} = live(conn, @path)

      view
      |> form("#system-assistant-form", %{"assistant" => %{"anthropic_api_shared" => "true"}})
      |> render_submit()

      assert Backends.shared?("anthropic_api")
      refute Backends.shared?("openai_api")
      assert has_element?(view, "#system-assistant-backend-anthropic_api-shared[checked]")
    end
  end

  describe "recording the assistant's model calls" do
    setup do
      features(%{super_admin_bypass: true, multi_user: true, assistant: true})
      on_exit(fn -> SystemSettings.clear_assistant_cache() end)
      :ok
    end

    test "ticked with a tenant saves it, unticked turns recording off", %{conn: conn} do
      tenant = create_tenant()
      {:ok, view, _html} = live(conn, @path)

      assert has_element?(view, "#system-assistant-record-help")
      refute has_element?(view, "#system-assistant-record-tenant")

      view
      |> form(@form, %{"assistant" => %{"record" => "true"}})
      |> render_change()

      assert has_element?(view, "#system-assistant-record-tenant option[value='#{tenant.id}']")

      view
      |> form(@form, %{"assistant" => %{"record" => "true", "record_tenant_id" => tenant.id}})
      |> render_submit()

      assert_push_event(view, "notification", %{type: "success"})
      assert SystemSettings.assistant().record_tenant_id == tenant.id
      assert has_element?(view, "#system-assistant-record[checked]")

      view
      |> form(@form, %{"assistant" => %{"record" => "false"}})
      |> render_submit()

      assert SystemSettings.assistant().record_tenant_id == nil
      refute has_element?(view, "#system-assistant-record-tenant")
    end

    test "ticked with no tenant is refused on the select", %{conn: conn} do
      _tenant = create_tenant()
      {:ok, view, _html} = live(conn, @path)

      view
      |> form(@form, %{"assistant" => %{"record" => "true"}})
      |> render_change()

      view
      |> form(@form, %{"assistant" => %{"record" => "true", "record_tenant_id" => ""}})
      |> render_submit()

      assert has_element?(
               view,
               "#system-assistant-record-tenant-wrap",
               "choose the tenant whose conversations are recorded"
             )

      assert SystemSettings.assistant().record_tenant_id == nil
    end
  end

  describe "the coding agent folders" do
    @describetag :tmp_dir

    setup do
      on_exit(fn -> SystemSettings.clear_assistant_cache() end)
      :ok
    end

    test "are saved with the card and read by the agent", %{conn: conn, tmp_dir: dir} do
      extra = Path.join(dir, "extra")
      File.mkdir_p!(extra)
      {:ok, view, _html} = live(conn, @path)

      view
      |> form("#system-assistant-form", %{
        "assistant" => %{
          "claude_code_working_dir" => " #{dir} ",
          "claude_code_extra_dirs" => extra <> "\n\n" <> extra
        }
      })
      |> render_submit()

      assert Folders.configured() == {dir, [extra]}
      assert view |> element("#system-assistant-claude-working-dir") |> render() =~ dir
    end

    test "a folder that is not usable shows why and nothing is saved", %{
      conn: conn,
      tmp_dir: dir
    } do
      missing = Path.join(dir, "missing")
      {:ok, view, _html} = live(conn, @path)

      view
      |> form("#system-assistant-form", %{
        "assistant" => %{
          "claude_code_working_dir" => dir,
          "claude_code_extra_dirs" => "relative/dir\n" <> missing
        }
      })
      |> render_submit()

      assert has_element?(
               view,
               "#system-assistant-claude-extra-dirs-wrap",
               "must be an absolute path"
             )

      assert has_element?(view, "#system-assistant-claude-extra-dirs-wrap", "does not exist")
      assert Folders.configured() == {nil, []}
    end

    test "extra folders need a working folder", %{conn: conn, tmp_dir: dir} do
      {:ok, view, _html} = live(conn, @path)

      view
      |> form("#system-assistant-form", %{
        "assistant" => %{"claude_code_working_dir" => "", "claude_code_extra_dirs" => dir}
      })
      |> render_submit()

      assert has_element?(
               view,
               "#system-assistant-claude-extra-dirs-wrap",
               "need a working folder"
             )
    end
  end

  describe "backends (spec 059)" do
    setup do
      features(%{super_admin_bypass: true, multi_user: true, assistant: true})
      on_exit(fn -> SystemSettings.clear_assistant_cache() end)
      :ok
    end

    defp submit(view, fields) do
      params =
        Map.merge(
          %{"enabled" => "true", "retention_days" => "30", "default_backend" => "claude_code"},
          fields
        )

      view |> form(@form, %{"assistant" => params}) |> render_submit()
    end

    defp put_env_keys(keys) do
      previous = Application.fetch_env(:alternera, :assistant_api_keys)
      Application.put_env(:alternera, :assistant_api_keys, keys)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:alternera, :assistant_api_keys, value)
          :error -> Application.delete_env(:alternera, :assistant_api_keys)
        end
      end)
    end

    test "one block per backend, its fields, and the default select", %{conn: conn} do
      {:ok, view, _html} = live(conn, @path)

      for id <- Backends.ids() do
        assert has_element?(view, "#system-assistant-backend-#{id}")
        assert has_element?(view, "#system-assistant-backend-#{id}-enabled")
        assert has_element?(view, "#system-assistant-backend-#{id}-status")
        assert has_element?(view, "#system-assistant-default-backend option[value='#{id}']")
      end

      assert has_element?(
               view,
               "#system-assistant-anthropic-model[placeholder='#{Backends.default_model("anthropic_api")}']"
             )

      assert has_element?(view, "#system-assistant-anthropic-effort option[value='xhigh']")
      assert has_element?(view, "#system-assistant-anthropic-key[type='password'][value='']")
      assert has_element?(view, "#system-assistant-openai-base-url")
      assert has_element?(view, "#system-assistant-openai-model")
      assert has_element?(view, "#system-assistant-openai-effort option[value='none']")
      assert has_element?(view, "#system-assistant-openai-key[type='password'][value='']")

      # Off and keyless until configured.
      assert has_element?(
               view,
               "#system-assistant-backend-anthropic_api-status[data-problem='disabled']"
             )

      refute has_element?(view, "#system-assistant-anthropic-key-stored")
      refute has_element?(view, "#system-assistant-anthropic-clear-key")
    end

    test "a tenant on its own key is named under the key it does not use", %{
      conn: conn,
      admin: admin
    } do
      tenant = create_tenant()
      {:ok, view, _html} = live(conn, @path)
      refute has_element?(view, "#system-assistant-anthropic-own-tenants")

      {:ok, _settings} =
        TenantConfig.put(
          tenant.id,
          %{backends: %{"anthropic_api" => %{"enabled" => true}}, anthropic_api_key: "sk-tenant"},
          admin
        )

      {:ok, view, _html} = live(conn, @path)

      assert has_element?(
               view,
               "#system-assistant-anthropic-own-tenants a[href='/tenants/#{tenant.id}?tenants_tab=assistant']",
               tenant.name
             )

      refute has_element?(view, "#system-assistant-openai-own-tenants")
    end

    test "saving the backends, a key and the default in one call", %{conn: conn} do
      {:ok, view, _html} = live(conn, @path)

      submit(view, %{
        "anthropic_api_enabled" => "true",
        "anthropic_api_model" => " claude-sonnet-5-5 ",
        "anthropic_api_effort" => "high",
        "anthropic_api_key" => "sk-ant-test",
        "openai_api_enabled" => "true",
        "openai_api_base_url" => "http://127.0.0.1:11434/v1",
        "openai_api_model" => "llama3",
        "openai_api_effort" => "none",
        "default_backend" => "anthropic_api"
      })

      assert_push_event(view, "notification", %{type: "success"})
      saved = SystemSettings.assistant()
      assert saved.default_backend == "anthropic_api"
      assert saved.anthropic_api_key_set?

      assert %{"enabled" => true, "model" => "claude-sonnet-5-5", "effort" => "high"} =
               saved.backends["anthropic_api"]

      assert %{
               "enabled" => true,
               "base_url" => "http://127.0.0.1:11434/v1",
               "model" => "llama3",
               "effort" => "none"
             } = saved.backends["openai_api"]

      assert SystemSettings.assistant_api_key("anthropic_api") == "sk-ant-test"

      assert has_element?(
               view,
               "#system-assistant-backend-anthropic_api-status[data-problem='none']"
             )

      # Loopback base URL: no key needed.
      assert has_element?(
               view,
               "#system-assistant-backend-openai_api-status[data-problem='none']"
             )

      assert has_element?(view, "#system-assistant-anthropic-key-stored")
      assert has_element?(view, "#system-assistant-anthropic-key[value='']")
    end

    test "each API backend's tool list is saved, loaded back and cleared", %{conn: conn} do
      {:ok, view, _html} = live(conn, @path)
      assert has_element?(view, "#system-assistant-anthropic-tools option[value='compact']")
      assert has_element?(view, "#system-assistant-openai-tools option[value='compact']")

      submit(view, %{"anthropic_api_tools" => "compact", "openai_api_tools" => "compact"})

      assert_push_event(view, "notification", %{type: "success"})
      saved = SystemSettings.assistant()
      assert saved.backends["anthropic_api"]["tools"] == "compact"
      assert saved.backends["openai_api"]["tools"] == "compact"
      assert Backends.api_config("openai_api").tools == "compact"

      {:ok, view, _html} = live(conn, @path)

      assert has_element?(
               view,
               "#system-assistant-openai-tools option[value='compact'][selected]"
             )

      submit(view, %{
        "anthropic_api_tools" => "",
        "openai_api_tools" => "",
        "openai_api_base_url" => "http://127.0.0.1:11434/v1"
      })

      saved = SystemSettings.assistant()
      assert saved.backends["anthropic_api"]["tools"] in [nil, ""]
      assert saved.backends["openai_api"]["tools"] in [nil, ""]
      # No pick: the compact list on a local server, every tool elsewhere.
      assert Backends.api_config("openai_api").tools == "compact"
      assert Backends.api_config("anthropic_api").tools == nil

      submit(view, %{"anthropic_api_tools" => "", "openai_api_tools" => "all"})

      assert SystemSettings.assistant().backends["openai_api"]["tools"] == "all"
      assert Backends.api_config("openai_api").tools == nil
    end

    test "the OpenAI-compatible backend's context window is saved and refused when wrong", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, @path)
      refute has_element?(view, "#system-assistant-anthropic-context-window")

      submit(view, %{"openai_api_context_window" => "65536"})

      assert_push_event(view, "notification", %{type: "success"})
      assert SystemSettings.assistant().backends["openai_api"]["context_window"] == 65_536
      assert Backends.api_config("openai_api").context_window == 65_536

      {:ok, view, _html} = live(conn, @path)
      assert has_element?(view, "#system-assistant-openai-context-window[value='65536']")

      view
      |> element(@form)
      |> render_submit(%{
        "assistant" => %{
          "enabled" => "true",
          "retention_days" => "30",
          "default_backend" => "claude_code",
          "openai_api_context_window" => "64k"
        }
      })

      assert has_element?(
               view,
               "#system-assistant-openai-context-window-wrap",
               "must be a whole number of tokens"
             )

      assert SystemSettings.assistant().backends["openai_api"]["context_window"] == 65_536
    end

    test "prompt caching is on by default and can be switched off", %{conn: conn} do
      {:ok, view, _html} = live(conn, @path)
      assert has_element?(view, "#system-assistant-anthropic-prompt-caching[checked]")

      submit(view, %{"anthropic_api_prompt_caching" => "false"})

      assert SystemSettings.assistant().backends["anthropic_api"]["prompt_caching"] == false
      assert Backends.api_config("anthropic_api").prompt_caching == false

      {:ok, view, _html} = live(conn, @path)
      refute has_element?(view, "#system-assistant-anthropic-prompt-caching[checked]")

      # A save without the field keeps it.
      submit(view, %{"anthropic_api_tools" => ""})
      assert SystemSettings.assistant().backends["anthropic_api"]["prompt_caching"] == false

      submit(view, %{"anthropic_api_prompt_caching" => "true"})
      assert Backends.api_config("anthropic_api").prompt_caching == true
    end

    test "each backend suggests what to say next by default, and each can be switched off",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, @path)

      for id <- Backends.ids(),
          do: assert(has_element?(view, "#system-assistant-backend-#{id}-suggest-next[checked]"))

      submit(view, %{"claude_code_suggest_next" => "false", "openai_api_suggest_next" => "true"})

      refute Backends.suggest_next?("claude_code")
      assert Backends.suggest_next?("openai_api")
      assert Backends.suggest_next?("anthropic_api")

      {:ok, view, _html} = live(conn, @path)
      refute has_element?(view, "#system-assistant-backend-claude_code-suggest-next[checked]")

      # A save without the field keeps it.
      submit(view, %{"anthropic_api_tools" => ""})
      refute Backends.suggest_next?("claude_code")
    end

    test "an unknown tool list is refused on its field", %{conn: conn} do
      {:ok, view, _html} = live(conn, @path)

      view
      |> element(@form)
      |> render_submit(%{
        "assistant" => %{
          "enabled" => "true",
          "retention_days" => "30",
          "default_backend" => "claude_code",
          "openai_api_tools" => "everything"
        }
      })

      assert has_element?(view, "#system-assistant-openai-tools-wrap", "is not a known tool list")
      assert SystemSettings.assistant().backends["openai_api"] == nil
    end

    test "the models users may pick are saved per backend, trimmed and without repeats", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, @path)

      submit(view, %{
        "claude_code_models" => " opus, sonnet ,opus,, ",
        "anthropic_api_models" => "claude-sonnet-5-5"
      })

      assert_push_event(view, "notification", %{type: "success"})
      assert Backends.models("claude_code") == ["opus", "sonnet"]
      assert Backends.models("anthropic_api") == ["claude-sonnet-5-5"]
      assert has_element?(view, "#system-assistant-claude_code-models[value='opus, sonnet']")
    end

    test "which models read images and PDFs is saved per backend; every Claude model by default",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, @path)

      # Unset: the coding agent and the Anthropic API read both, an
      # OpenAI-compatible model neither.
      assert has_element?(view, "#system-assistant-anthropic_api-image-models[value='*']")
      assert has_element?(view, "#system-assistant-openai_api-pdf-models[value='']")

      submit(view, %{
        "anthropic_api_pdf_models" => "",
        "openai_api_image_models" => "llava*, gpt-4o"
      })

      assert_push_event(view, "notification", %{type: "success"})
      assert Backends.attachment_models("anthropic_api", :image) == ["*"]
      assert Backends.attachment_models("anthropic_api", :pdf) == []
      assert Backends.attachment_models("openai_api", :image) == ["llava*", "gpt-4o"]
      assert Backends.attachment_kinds("anthropic_api", nil) == [:image, :text]
    end

    test "Fetch models fills a backend's list from its provider, unsaved", %{conn: conn} do
      fake = Alternera.FakeModelApi.start([])
      put_env_keys(anthropic: "sk-ant-test")

      {:ok, _} =
        SystemSettings.put_assistant(%{
          backends: %{"anthropic_api" => %{"enabled" => true, "base_url" => fake.url}}
        })

      {:ok, view, _html} = live(conn, @path)
      view |> element("#system-assistant-anthropic_api-fetch-models") |> render_click()

      assert has_element?(
               view,
               "#system-assistant-anthropic_api-models[value='model-new, model-old']"
             )

      assert Backends.models("anthropic_api") == []
    end

    test "Fetch models for the coding agent without an Anthropic key offers the known models", %{
      conn: conn
    } do
      put_env_keys([])
      {:ok, view, _html} = live(conn, @path)
      view |> element("#system-assistant-claude_code-fetch-models") |> render_click()

      assert has_element?(
               view,
               "#system-assistant-claude_code-models[value^='opus, sonnet, haiku, claude-fable-5-1']"
             )
    end

    test "a blank key keeps the stored one, and the removal box clears it", %{conn: conn} do
      {:ok, view, _html} = live(conn, @path)
      submit(view, %{"anthropic_api_enabled" => "true", "anthropic_api_key" => "sk-ant-keep"})
      assert_push_event(view, "notification", %{type: "success"})

      submit(view, %{"anthropic_api_enabled" => "true", "anthropic_api_key" => ""})
      assert SystemSettings.assistant_api_key("anthropic_api") == "sk-ant-keep"

      submit(view, %{"anthropic_api_enabled" => "true", "clear_anthropic_api_key" => "true"})
      assert SystemSettings.assistant_api_key("anthropic_api") == nil
      refute SystemSettings.assistant().anthropic_api_key_set?
      refute has_element?(view, "#system-assistant-anthropic-key-stored")

      assert has_element?(
               view,
               "#system-assistant-backend-anthropic_api-status[data-problem='no_key']"
             )
    end

    test "a key typed alone on a backend that is on is a change Save can save", %{conn: conn} do
      put_env_keys([])
      {:ok, view, _html} = live(conn, @path)
      submit(view, %{"openai_api_enabled" => "true", "openai_api_model" => "m"})
      assert has_element?(view, "#system-assistant-unsaved", "No unsaved changes")

      view
      |> form(@form, %{"assistant" => %{"openai_api_key" => "sk-new"}})
      |> render_change()

      assert has_element?(view, "#system-assistant-unsaved", "1 unsaved change")
      assert has_element?(view, "#system-assistant-openai-key-row[data-changed]")
      refute has_element?(view, "#system-assistant-save[disabled]")

      view
      |> form(@form, %{"assistant" => %{"openai_api_key" => "sk-new"}})
      |> render_submit()

      assert SystemSettings.assistant_api_key("openai_api") == "sk-new"
      assert has_element?(view, "#system-assistant-unsaved", "No unsaved changes")
    end

    test "an OpenAI-compatible backend without a model says so", %{conn: conn} do
      {:ok, view, _html} = live(conn, @path)
      submit(view, %{"openai_api_enabled" => "true", "openai_api_key" => "sk-test"})

      assert has_element?(
               view,
               "#system-assistant-backend-openai_api-status[data-problem='no_model']"
             )
    end

    test "a base URL that is not http(s) is refused on its field", %{conn: conn} do
      {:ok, view, _html} = live(conn, @path)
      submit(view, %{"openai_api_base_url" => "ftp://example.com"})

      assert has_element?(view, "#system-assistant-openai-base-url-wrap .text-red-600")
      assert SystemSettings.assistant().backends["openai_api"] == nil
    end

    test "Fetch models asks with a key typed in and not saved", %{conn: conn} do
      put_env_keys([])
      fake = Alternera.FakeModelApi.start([])
      {:ok, view, _html} = live(conn, @path)

      view
      |> form(@form, %{
        "assistant" => %{
          "openai_api_enabled" => "true",
          "openai_api_base_url" => fake.url,
          "openai_api_key" => "typed-key"
        }
      })
      |> render_change()

      view |> element("#system-assistant-openai_api-fetch-models") |> render_click()

      assert Alternera.FakeModelApi.listed_with(fake) == ["typed-key"]

      assert has_element?(
               view,
               "#system-assistant-openai_api-models[value='model-new, model-old']"
             )

      # Nothing saved, and the key is not in the page.
      assert SystemSettings.assistant_api_key("openai_api") == nil
      refute render(view) =~ "typed-key"
    end

    test "a key set by the environment is named, with no removal box", %{conn: conn} do
      put_env_keys(anthropic: "sk-ant-env")
      SystemSettings.clear_assistant_cache()

      {:ok, view, _html} = live(conn, @path)

      assert has_element?(
               view,
               "#system-assistant-anthropic-key-env",
               "ASSISTANT_PROVIDER_API_KEY"
             )

      refute has_element?(view, "#system-assistant-anthropic-clear-key")
      refute has_element?(view, "#system-assistant-openai-key-env")
    end
  end

  describe "the coding agent's program path" do
    setup do
      features(%{super_admin_bypass: true, multi_user: true, assistant: true})
      configured = Application.fetch_env(:alternera, :assistant_executable)

      on_exit(fn ->
        case configured do
          {:ok, path} -> Application.put_env(:alternera, :assistant_executable, path)
          :error -> Application.delete_env(:alternera, :assistant_executable)
        end

        SystemSettings.clear_assistant_cache()
        Availability.init()
      end)

      %{fake_agent: Alternera.FakeAgent.path()}
    end

    defp without_configured_path,
      do: Application.delete_env(:alternera, :assistant_executable)

    defp submit_path(view, path) do
      view
      |> form(@form, %{
        "assistant" => %{
          "enabled" => "true",
          "retention_days" => "30",
          "default_backend" => "claude_code",
          "claude_code_executable" => path
        }
      })
      |> render_submit()
    end

    test "a path set by the configuration disables the field and says so", %{
      conn: conn,
      fake_agent: fake_agent
    } do
      Application.put_env(:alternera, :assistant_executable, fake_agent)
      {:ok, view, _html} = live(conn, @path)

      assert has_element?(view, "#system-assistant-claude-executable[disabled]")
      assert render(view) =~ "Set by the configuration"
    end

    test "a working program is checked, stored and detected at once", %{
      conn: conn,
      fake_agent: fake_agent
    } do
      without_configured_path()
      {:ok, view, _html} = live(conn, @path)

      submit_path(view, fake_agent)

      assert_push_event(view, "notification", %{type: "success"})
      assert Availability.stored_executable() == fake_agent
      assert Availability.executable() == fake_agent
      assert has_element?(view, "#system-assistant-detection", fake_agent)
    end

    test "a relative path is refused on the field", %{conn: conn} do
      without_configured_path()
      {:ok, view, _html} = live(conn, @path)

      submit_path(view, "bin/agent")

      assert has_element?(
               view,
               "#system-assistant-claude-executable-wrap .text-red-600",
               "absolute"
             )

      assert Availability.stored_executable() == nil
    end

    test "a file that is not a program is refused before anything is saved", %{conn: conn} do
      without_configured_path()
      file = Path.join(System.tmp_dir!(), "not_a_program_#{System.unique_integer([:positive])}")
      File.write!(file, "hello")
      on_exit(fn -> File.rm(file) end)
      {:ok, view, _html} = live(conn, @path)

      submit_path(view, file)

      assert has_element?(
               view,
               "#system-assistant-claude-executable-wrap .text-red-600",
               "cannot be used"
             )

      assert Availability.stored_executable() == nil
    end

    test "Detect again detects with the path in force", %{conn: conn} do
      {:ok, view, _html} = live(conn, @path)

      view |> element("#system-assistant-redetect") |> render_click()

      assert_push_event(view, "notification", %{type: "success", message: "Coding agent found"})
    end
  end
end
