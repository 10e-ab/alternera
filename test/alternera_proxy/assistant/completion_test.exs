defmodule AlterneraProxy.Assistant.CompletionTest do
  @moduledoc """
  A suggestion for the Text layout's cursor (`Assistant.Completion`): one
  request, without tools, to the first API backend the assistant runs on
  for the user, against a fake provider (`AlterneraProxy.FakeModelApi`).
  """

  # async: false — sets the API keys in the application env and overrides
  # the installation's assistant settings.
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Assistant.Completion
  alias AlterneraProxy.Assistant.TenantConfig
  alias AlterneraProxy.FakeModelApi
  alias AlterneraProxy.SystemSettings

  setup do
    put_env(:assistant_api_keys, anthropic: "test-anthropic-key", openai: "test-openai-key")
    on_exit(fn -> SystemSettings.delete_test_override(:assistant) end)

    tenant = create_tenant()
    admin = create_user(%{is_super_admin: true})
    create_membership(admin, tenant, "tenant_admin")
    %{tenant: tenant, admin: admin}
  end

  defp put_env(key, value) do
    previous = Application.fetch_env(:alternera_proxy, key)
    Application.put_env(:alternera_proxy, key, value)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:alternera_proxy, key, value)
        :error -> Application.delete_env(:alternera_proxy, key)
      end
    end)
  end

  defp backends(backends) do
    SystemSettings.put_test_override(:assistant, %{
      backends: Map.put_new(backends, "claude_code", %{"enabled" => false}),
      anthropic_api_key_set?: true,
      openai_api_key_set?: true
    })
  end

  test "asks the OpenAI-compatible backend once, without tools or effort, for the text at the cursor",
       %{tenant: tenant, admin: admin} do
    fake = FakeModelApi.start([{:text, "```yaml\n    plugin: upstream\n```"}])

    backends(%{
      "openai_api" => %{
        "enabled" => true,
        "model" => "test-model",
        "base_url" => fake.url,
        "effort" => "high"
      }
    })

    assert Completion.available?(admin, tenant.id)

    assert {:ok, "    plugin: upstream"} =
             Completion.suggest(admin, tenant.id, "implementation:\n  - id: up\n", "after: []\n")

    assert [body] = FakeModelApi.requests(fake)
    refute Map.has_key?(body, "tools")
    refute Map.has_key?(body, "reasoning_effort")
    assert body["model"] == "test-model"
    [system, user] = body["messages"]
    assert system["content"] =~ "pipeline written as YAML"
    # The plugins and their settings' keys.
    assert system["content"] =~ ~r/- script \([^)]*\): .*source/

    assert user["content"] ==
             "<document>\nimplementation:\n  - id: up\n<CURSOR>after: []\n\n</document>"
  end

  test "a test's text is completed with what a test holds, and the condition types",
       %{tenant: tenant, admin: admin} do
    fake = FakeModelApi.start([{:text, "  - type: method"}])
    backends(%{"openai_api" => %{"enabled" => true, "model" => "m", "base_url" => fake.url}})

    assert {:ok, "  - type: method"} =
             Completion.suggest(admin, tenant.id, "name: x\ntype: mock\nconditions:\n", "", :test)

    assert [body] = FakeModelApi.requests(fake)
    [system, _user] = body["messages"]
    assert system["content"] =~ "one test written as YAML"
    assert system["content"] =~ ~r/- method \([^)]*\)/
    refute system["content"] =~ "The plugins"
  end

  test "the Anthropic backend is asked without tools too", %{tenant: tenant, admin: admin} do
    fake = FakeModelApi.start([{:text, "return req.body"}])
    backends(%{"anthropic_api" => %{"enabled" => true, "base_url" => fake.url}})

    assert {:ok, "return req.body"} = Completion.suggest(admin, tenant.id, "source: |\n  ", "")
    assert [body] = FakeModelApi.requests(fake)
    refute Map.has_key?(body, "tools")
    refute Map.has_key?(body, "output_config")
  end

  test "a backend that cannot be reached is an error, not a raise", %{
    tenant: tenant,
    admin: admin
  } do
    backends(%{
      "openai_api" => %{"enabled" => true, "model" => "m", "base_url" => "http://127.0.0.1:1"}
    })

    assert {:error, _reason} = Completion.suggest(admin, tenant.id, "a", "b")
  end

  test "a provider's error is an error", %{tenant: tenant, admin: admin} do
    fake = FakeModelApi.start([{:http, 500, %{"error" => %{"message" => "down"}}}])
    backends(%{"openai_api" => %{"enabled" => true, "model" => "m", "base_url" => fake.url}})

    assert {:error, _reason} = Completion.suggest(admin, tenant.id, "a", "b")
  end

  test "no suggestion without an API backend", %{tenant: tenant, admin: admin} do
    backends(%{})

    refute Completion.available?(admin, tenant.id)
    assert {:error, :not_available} = Completion.suggest(admin, tenant.id, "a", "b")
    refute Completion.available?(nil, tenant.id)
  end

  test "no suggestion where the tenant or the user switched them off", %{
    tenant: tenant,
    admin: admin
  } do
    fake = FakeModelApi.start([])
    backends(%{"openai_api" => %{"enabled" => true, "model" => "m", "base_url" => fake.url}})
    assert Completion.available?(admin, tenant.id)

    refute Completion.available?(%{admin | pipeline_suggestions: false}, tenant.id)

    # Turned off since the editor read the user (`admin` still says on):
    # a suggestion reads the user again.
    {:ok, _off} =
      Ash.update(admin, %{pipeline_suggestions: false},
        action: :update_assistant_preferences,
        actor: admin
      )

    assert {:error, :not_available} = Completion.suggest(admin, tenant.id, "a", "b")

    {:ok, admin} =
      Ash.update(admin, %{pipeline_suggestions: true},
        action: :update_assistant_preferences,
        actor: admin
      )

    {:ok, _config} = TenantConfig.put(tenant.id, %{pipeline_suggestions: false}, admin)
    refute Completion.available?(admin, tenant.id)
    assert {:error, :not_available} = Completion.suggest(admin, tenant.id, "a", "b")
    assert FakeModelApi.requests(fake) == []
  end

  test "a code fence around the answer is taken off" do
    assert Completion.clean("```\nfoo: 1\n```\n") == "foo: 1"
    assert Completion.clean("plain: text") == "plain: text"
  end
end
