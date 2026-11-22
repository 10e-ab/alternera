defmodule AlterneraProxyWeb.TenantShow.AssistantSectionTest do
  @moduledoc """
  The tenant's Assistant card (`TenantShow.AssistantSection`, the
  Assistant group's Settings page) and the Members tab's per-member
  Assistant toggle: a tenant admin edits in place, with the save bar,
  switches the assistant on, chooses who may use it and adds the tenant's
  own API backends; a key is never rendered; a refused model-server
  address keeps what was typed; a member who is not a tenant admin only
  reads the card.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.UserTenantMembership
  alias AlterneraProxy.Assistant.Backends
  alias AlterneraProxy.Assistant.TenantConfig
  alias AlterneraProxy.Licensing

  @form "#tenant-assistant-form"

  defp features(overrides),
    do:
      Licensing.put_test_override(
        :features,
        Map.merge(Map.new(Licensing.configured_features()), overrides)
      )

  setup %{conn: conn} do
    features(%{multi_user: true, multi_tenant: true, assistant: true})
    tenant = create_tenant()
    # Setting the current tenant makes the user its tenant admin.
    owner = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: conn, owner: owner, tenant: tenant}
  end

  defp open(conn, user, tenant, tab \\ "assistant") do
    {:ok, view, _html} =
      live(log_in_user(conn, user), ~p"/tenants/#{tenant.id}?tenants_tab=#{tab}")

    view
  end

  defp unsaved?(view),
    do: not has_element?(view, "#tenant-assistant-unsaved", "No unsaved changes")

  test "a tenant admin chooses who may use it and adds a key that is never shown", %{
    conn: conn,
    owner: owner,
    tenant: tenant
  } do
    view = open(conn, owner, tenant)
    assert has_element?(view, "#tenant-settings-assistant")
    assert has_element?(view, "a[data-help-topic=settings_assistant]")
    assert has_element?(view, "#tenant-assistant-installation-none")
    assert has_element?(view, "#tenant-assistant-backend-anthropic_api-status", "Switched off")

    view
    |> form(@form, %{"tenant_assistant" => %{"users" => "chosen"}})
    |> render_change()

    assert has_element?(view, "#tenant-assistant-chosen-note")
    assert has_element?(view, "#tenant-assistant-members-link")

    view
    |> form(@form, %{
      "tenant_assistant" => %{
        "enabled" => "true",
        "users" => "chosen",
        "anthropic_api_enabled" => "true",
        "anthropic_api_key" => "sk-test-123",
        "anthropic_api_models" => "a, b, a",
        "anthropic_api_pdf_models" => "b"
      }
    })
    |> render_submit()

    config = TenantConfig.get(tenant.id)
    assert config.users == :chosen
    assert config.backends["anthropic_api"]["models"] == ["a", "b"]
    assert config.backends["anthropic_api"]["image_models"] == ["*"]
    assert config.backends["anthropic_api"]["pdf_models"] == ["b"]
    assert TenantConfig.api_key(tenant.id, "anthropic_api") == "sk-test-123"

    assert has_element?(view, @form)
    refute unsaved?(view)
    assert has_element?(view, "#tenant-assistant-backend-anthropic_api-status", "Ready")
    assert has_element?(view, "#tenant-assistant-anthropic_api-key-stored")
    refute render(view) =~ "sk-test-123"
  end

  test "a tenant admin turns the pipeline editor's Suggest off for the tenant", %{
    conn: conn,
    owner: owner,
    tenant: tenant
  } do
    view = open(conn, owner, tenant)
    assert has_element?(view, "#tenant-assistant-pipeline-suggestions[checked]")

    view
    |> form(@form, %{"tenant_assistant" => %{"pipeline_suggestions" => "false"}})
    |> render_submit()

    refute TenantConfig.get(tenant.id).pipeline_suggestions
    refute has_element?(view, "#tenant-assistant-pipeline-suggestions[checked]")
  end

  test "a tenant admin narrows what members may run without asking", %{
    conn: conn,
    owner: owner,
    tenant: tenant
  } do
    view = open(conn, owner, tenant)
    chips = "#tenant-assistant-auto-approve input[type=checkbox]"
    assert has_element?(view, chips <> "[value=deletes][checked]")

    view
    |> form(@form, %{"tenant_assistant" => %{"auto_approve" => ["", "writes", "outbound"]}})
    |> render_change()

    assert has_element?(view, "[data-setting=auto_approve][data-changed]")

    view
    |> form(@form, %{"tenant_assistant" => %{"auto_approve" => ["", "writes", "outbound"]}})
    |> render_submit()

    assert TenantConfig.get(tenant.id).auto_approve == [:writes, :outbound]
    refute has_element?(view, chips <> "[value=deletes][checked]")
    refute has_element?(view, "[data-setting=auto_approve][data-changed]")
  end

  test "a tenant admin picks an API backend's tool list", %{
    conn: conn,
    owner: owner,
    tenant: tenant
  } do
    view = open(conn, owner, tenant)
    assert has_element?(view, "#tenant-assistant-openai_api-tools option[value='compact']")

    view
    |> form(@form, %{"tenant_assistant" => %{"openai_api_tools" => "compact"}})
    |> render_submit()

    assert TenantConfig.get(tenant.id).backends["openai_api"]["tools"] == "compact"

    assert has_element?(
             view,
             "#tenant-assistant-openai_api-tools option[value='compact'][selected]"
           )

    view
    |> form(@form, %{"tenant_assistant" => %{"openai_api_tools" => ""}})
    |> render_submit()

    assert TenantConfig.get(tenant.id).backends["openai_api"]["tools"] in [nil, ""]
  end

  test "a tenant admin sets the model server's context window", %{
    conn: conn,
    owner: owner,
    tenant: tenant
  } do
    view = open(conn, owner, tenant)
    refute has_element?(view, "#tenant-assistant-anthropic_api-context-window")

    view
    |> element(@form)
    |> render_submit(%{"tenant_assistant" => %{"openai_api_context_window" => "64k"}})

    assert has_element?(view, @form, "must be a whole number of tokens")
    assert TenantConfig.get(tenant.id).backends == %{}

    view
    |> form(@form, %{"tenant_assistant" => %{"openai_api_context_window" => "65536"}})
    |> render_submit()

    assert TenantConfig.get(tenant.id).backends["openai_api"]["context_window"] == 65_536
    assert has_element?(view, "#tenant-assistant-openai_api-context-window[value='65536']")
  end

  test "a tenant admin switches the Anthropic backend's prompt caching off", %{
    conn: conn,
    owner: owner,
    tenant: tenant
  } do
    view = open(conn, owner, tenant)
    assert has_element?(view, "#tenant-assistant-anthropic_api-prompt-caching[checked]")
    refute has_element?(view, "#tenant-assistant-openai_api-prompt-caching")

    view
    |> form(@form, %{"tenant_assistant" => %{"anthropic_api_prompt_caching" => "false"}})
    |> render_submit()

    assert TenantConfig.get(tenant.id).backends["anthropic_api"]["prompt_caching"] == false
  end

  test "a tenant admin switches a backend's suggested reply off", %{
    conn: conn,
    owner: owner,
    tenant: tenant
  } do
    view = open(conn, owner, tenant)
    assert has_element?(view, "#tenant-assistant-anthropic_api-suggest-next[checked]")
    assert has_element?(view, "#tenant-assistant-openai_api-suggest-next[checked]")

    view
    |> form(@form, %{"tenant_assistant" => %{"openai_api_suggest_next" => "false"}})
    |> render_submit()

    assert TenantConfig.get(tenant.id).backends["openai_api"]["suggest_next"] == false
    refute Backends.suggest_next?("openai_api", {:tenant, tenant.id})
    assert Backends.suggest_next?("anthropic_api", {:tenant, tenant.id})
  end

  test "an unknown tool list is refused and nothing is saved", %{
    conn: conn,
    owner: owner,
    tenant: tenant
  } do
    view = open(conn, owner, tenant)

    view
    |> element(@form)
    |> render_submit(%{"tenant_assistant" => %{"anthropic_api_tools" => "everything"}})

    assert has_element?(view, @form, "is not a known tool list")
    assert TenantConfig.get(tenant.id).backends == %{}
  end

  test "a refused model-server address keeps what was typed and the key", %{
    conn: conn,
    owner: owner,
    tenant: tenant
  } do
    {:ok, _} = TenantConfig.put(tenant.id, %{anthropic_api_key: "sk-kept"}, owner)
    view = open(conn, owner, tenant)

    view
    |> form(@form, %{
      "tenant_assistant" => %{
        "openai_api_enabled" => "true",
        "openai_api_base_url" => "http://169.254.169.254/v1",
        "openai_api_model" => "m"
      }
    })
    |> render_submit()

    assert has_element?(view, "#tenant-assistant-openai_api-base-url-wrap", "never allowed")
    assert TenantConfig.api_key(tenant.id, "anthropic_api") == "sk-kept"

    view
    |> form(@form, %{
      "tenant_assistant" => %{"openai_api_base_url" => "", "clear_anthropic_api_key" => "true"}
    })
    |> render_submit()

    refute TenantConfig.get(tenant.id).anthropic_api_key_set?
  end

  test "Fetch models asks with a key typed in and not saved", %{
    conn: conn,
    owner: owner,
    tenant: tenant
  } do
    fake = AlterneraProxy.FakeModelApi.start([])
    view = open(conn, owner, tenant)

    view
    |> form(@form, %{
      "tenant_assistant" => %{
        "openai_api_enabled" => "true",
        "openai_api_base_url" => String.replace(fake.url, "127.0.0.1", "localhost"),
        "openai_api_key" => "tenant-typed-key"
      }
    })
    |> render_change()

    view |> element("#tenant-assistant-openai_api-fetch-models") |> render_click()

    assert AlterneraProxy.FakeModelApi.listed_with(fake) == ["tenant-typed-key"]
    assert TenantConfig.api_key(tenant.id, "openai_api") == nil
    refute render(view) =~ "tenant-typed-key"
  end

  test "moving a stored key to another address asks for the key again", %{
    conn: conn,
    owner: owner,
    tenant: tenant
  } do
    {:ok, _} =
      TenantConfig.put(
        tenant.id,
        %{
          backends: %{
            "openai_api" => %{
              "enabled" => true,
              "model" => "m",
              "base_url" => "https://8.8.8.8/v1"
            }
          },
          openai_api_key: "sk-old"
        },
        owner
      )

    view = open(conn, owner, tenant)

    view
    |> form(@form, %{"tenant_assistant" => %{"openai_api_base_url" => "https://8.8.4.4/v1"}})
    |> render_submit()

    assert has_element?(view, @form)
    assert has_element?(view, "#tenant-assistant-openai_api-key-error", "enter the key again")
    assert TenantConfig.get(tenant.id).backends["openai_api"]["base_url"] == "https://8.8.8.8/v1"
  end

  test "a key typed alone is a change Save can save", %{
    conn: conn,
    owner: owner,
    tenant: tenant
  } do
    view = open(conn, owner, tenant)

    view
    |> form(@form, %{
      "tenant_assistant" => %{"anthropic_api_enabled" => "true", "anthropic_api_key" => "sk-1"}
    })
    |> render_submit()

    refute unsaved?(view)

    view
    |> form(@form, %{"tenant_assistant" => %{"anthropic_api_key" => "sk-2"}})
    |> render_change()

    assert has_element?(view, "#tenant-assistant-unsaved", "1 unsaved change")
    assert has_element?(view, "#tenant-assistant-anthropic_api-key-row[data-changed]")
    refute has_element?(view, "#tenant-assistant-save[disabled]")

    view
    |> form(@form, %{"tenant_assistant" => %{"anthropic_api_key" => "sk-2"}})
    |> render_submit()

    assert TenantConfig.api_key(tenant.id, "anthropic_api") == "sk-2"
    refute unsaved?(view)
  end

  test "a change marks its field and the save bar, and Discard puts the stored value back", %{
    conn: conn,
    owner: owner,
    tenant: tenant
  } do
    view = open(conn, owner, tenant)
    refute unsaved?(view)
    refute has_element?(view, "[data-setting=pipeline_suggestions][data-changed]")

    view
    |> form(@form, %{"tenant_assistant" => %{"pipeline_suggestions" => "false"}})
    |> render_change()

    assert has_element?(view, "[data-setting=pipeline_suggestions][data-changed]")
    assert has_element?(view, "#tenant-assistant-unsaved", "1 unsaved change")

    view
    |> form(@form, %{"tenant_assistant" => %{"openai_api_model" => "local-model"}})
    |> render_change()

    assert has_element?(view, "#tenant-assistant-openai_api-model-row[data-changed]")

    # Leaving asks first, in the bar.
    view |> element("#tenant-nav-assistant_recipes") |> render_click()
    assert has_element?(view, "#tenant-assistant-leave-question", "open Recipes")
    view |> element("#tenant-assistant-keep-editing") |> render_click()

    view |> element("#tenant-assistant-discard") |> render_click()

    refute unsaved?(view)
    assert has_element?(view, "#tenant-assistant-pipeline-suggestions[checked]")
    assert TenantConfig.get(tenant.id).pipeline_suggestions
  end

  test "a member who is not a tenant admin may not change the settings", %{tenant: tenant} do
    viewer = create_user(%{})
    create_membership(viewer, tenant, "log_viewer")

    assert {:error, %Ash.Error.Forbidden{}} =
             TenantConfig.put(tenant.id, %{enabled: false}, viewer)

    assert TenantConfig.get(tenant.id).enabled
  end

  test "the Members tab ticks the chosen members", %{conn: conn, owner: owner, tenant: tenant} do
    view = open(conn, owner, tenant, "members")
    refute has_element?(view, "[id^=member-assistant-allowed-]")

    {:ok, _} = TenantConfig.put(tenant.id, %{users: :chosen}, owner)
    other = create_user(%{})
    membership = create_membership(other, tenant, "log_viewer")

    view = open(conn, owner, tenant, "members")
    toggle = "#member-assistant-allowed-#{membership.id}"
    assert has_element?(view, "#{toggle}:not([checked])")

    view |> element(toggle) |> render_click()

    assert has_element?(view, "#{toggle}[checked]")
    assert Ash.get!(UserTenantMembership, membership.id, authorize?: false).assistant_allowed
  end
end
