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

  alias AlterneraProxy.Assistant.Agent.Claude
  alias AlterneraProxy.Assistant.Completion
  alias AlterneraProxy.Assistant.Paths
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

  describe "next_message/3" do
    defp row(kind, text), do: %{kind: kind, text: text}

    defp conversation(tenant, backend \\ "openai_api"),
      do: %{backend: backend, tenant_id: tenant.id, model: nil}

    test "asks the conversation's backend with what the user and the assistant said, one line back",
         %{tenant: tenant, admin: admin} do
      fake = FakeModelApi.start([{:text, "Suggestion: \"Yes, add a spy for it\"\n\nmore"}])
      backends(%{"openai_api" => %{"enabled" => true, "model" => "m", "base_url" => fake.url}})

      assert Completion.next_message_available?(admin, conversation(tenant))

      rows = [
        row(:user, "Make a pipeline that adds a header"),
        %{kind: :tool_call, text: nil},
        row(:assistant, "Done. Shall I add a spy that checks it?"),
        %{kind: :result, text: "ok"}
      ]

      assert {:ok, "Yes, add a spy for it"} =
               Completion.next_message(admin, conversation(tenant), rows)

      assert [body] = FakeModelApi.requests(fake)
      refute Map.has_key?(body, "tools")
      [system, user] = body["messages"]
      assert system["content"] =~ "would type"

      assert user["content"] ==
               "<user>\nMake a pipeline that adds a header\n</user>\n\n" <>
                 "<assistant>\nDone. Shall I add a spy that checks it?\n</assistant>"
    end

    test "a long conversation sends its newest rows whole, never half a row",
         %{tenant: tenant, admin: admin} do
      fake = FakeModelApi.start([{:text, "Next"}])
      backends(%{"openai_api" => %{"enabled" => true, "model" => "m", "base_url" => fake.url}})

      rows = for n <- 1..6, do: row(:user, "#{n} " <> String.duplicate("x", 1_990))

      assert {:ok, "Next"} = Completion.next_message(admin, conversation(tenant), rows)

      [body] = FakeModelApi.requests(fake)
      content = List.last(body["messages"])["content"]
      assert String.length(content) <= 8_000
      assert String.starts_with?(content, "<user>\n4 ")
      assert String.ends_with?(content, "</user>")
    end

    test "nothing said yet asks nothing", %{tenant: tenant, admin: admin} do
      fake = FakeModelApi.start([])
      backends(%{"openai_api" => %{"enabled" => true, "model" => "m", "base_url" => fake.url}})

      assert {:ok, ""} =
               Completion.next_message(admin, conversation(tenant), [%{kind: :result, text: "x"}])

      assert FakeModelApi.requests(fake) == []
    end

    test "the backend's own switch turns it off; the Text layouts' switches do not",
         %{tenant: tenant, admin: admin} do
      backends(%{"openai_api" => %{"enabled" => true, "model" => "m", "suggest_next" => false}})
      refute Completion.next_message_available?(admin, conversation(tenant))

      backends(%{"openai_api" => %{"enabled" => true, "model" => "m"}})
      {:ok, _config} = TenantConfig.put(tenant.id, %{pipeline_suggestions: false}, admin)
      assert Completion.next_message_available?(admin, conversation(tenant))
    end

    test "a backend not offered to the user gets none", %{tenant: tenant, admin: admin} do
      backends(%{"openai_api" => %{"enabled" => false}})
      refute Completion.next_message_available?(admin, conversation(tenant))
    end

    test "the coding agent answers in a one-shot run without tools or session",
         %{tenant: tenant, admin: admin} do
      dir = Path.join(System.tmp_dir!(), "suggest_#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf(dir) end)

      put_env(
        :storage_paths,
        Keyword.put(Application.get_env(:alternera_proxy, :storage_paths), :assistant_dir, dir)
      )

      assert Completion.next_message_available?(admin, conversation(tenant, "claude_code"))

      assert {:ok, "Run the fake check again"} =
               Completion.next_message(admin, conversation(tenant, "claude_code"), [
                 row(:user, "hi")
               ])

      # The conversation came on stdin (the fake answers only then), never
      # on the command line, and its file is gone.
      argv = Claude.suggest_argv("SYSTEM", "sonnet")
      assert ["-p", "--output-format", "text", "--tools", "" | _] = argv
      assert "--no-session-persistence" in argv
      assert "--strict-mcp-config" in argv
      assert Enum.take(argv, -2) == ["--model", "sonnet"]
      assert File.ls!(Paths.suggest_dir()) == []
      assert File.stat!(Paths.suggest_dir()).mode |> Bitwise.band(0o777) == 0o700
    end

    test "the answer is one line, without a label or quotes, and not too long" do
      assert Completion.clean_line("  \"Run the tests\"  ") == "Run the tests"
      assert Completion.clean_line("You: check the logs\nand more") == "check the logs"
      assert Completion.clean_line("") == ""
      assert Completion.clean_line(String.duplicate("a", 201)) == ""
    end

    test "an answer in the transcript's tags gives the message, never a tag" do
      assert Completion.clean_line("<user>\nYes, run the tests\n</user>") == "Yes, run the tests"
      assert Completion.clean_line("<user>Check the logs</user>") == "Check the logs"
      assert Completion.clean_line("<user>\nCheck the logs") == "Check the logs"
      assert Completion.clean_line("<user>") == ""
      assert Completion.clean_line("<assistant>\nI will run them.\n</assistant>") == ""
      assert Completion.clean_line("Show the diff</user>") == "Show the diff"
    end
  end
end
