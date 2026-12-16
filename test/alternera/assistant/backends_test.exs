defmodule Alternera.Assistant.BackendsTest do
  @moduledoc """
  Which assistant backends can run and which one a new conversation gets
  (`Assistant.Backends`), and the API keys behind them
  (`SystemSettings.assistant_api_key/1`, `put_assistant/1`): stored
  encrypted, kept when a save leaves the field blank, removed on a clear,
  and replaced by the environment's when set.
  """

  # async: false — sets the API keys in the application env and writes the
  # installation row.
  use Alternera.DataCase, async: false

  alias Alternera.Accounts.InstallationSettings
  alias Alternera.Assistant.Access
  alias Alternera.Assistant.Availability
  alias Alternera.Assistant.Backends
  alias Alternera.Assistant.TenantConfig
  alias Alternera.SystemSettings

  setup do
    previous = Application.fetch_env(:alternera, :assistant_api_keys)
    Application.delete_env(:alternera, :assistant_api_keys)
    SystemSettings.clear_assistant_cache()

    on_exit(fn ->
      SystemSettings.delete_test_override(:assistant)
      SystemSettings.clear_assistant_cache()

      case previous do
        {:ok, value} -> Application.put_env(:alternera, :assistant_api_keys, value)
        :error -> Application.delete_env(:alternera, :assistant_api_keys)
      end
    end)

    :ok
  end

  defp detection(found?, container? \\ false) do
    Availability.put_test_override(:detection, %{
      found?: found?,
      executable: if(found?, do: "/usr/bin/claude"),
      version: if(found?, do: "1.0"),
      reason: if(found?, do: nil, else: :not_on_path),
      container?: container?,
      checked_at: DateTime.utc_now()
    })
  end

  describe "usable backends" do
    test "Claude Code is on unless switched off, and needs the CLI" do
      detection(true)
      SystemSettings.put_test_override(:assistant, %{})
      assert Backends.usable() == ["claude_code"]

      detection(false)
      assert Backends.problem("claude_code") == :not_found
      assert Backends.usable() == []

      detection(true)

      SystemSettings.put_test_override(:assistant, %{
        backends: %{"claude_code" => %{"enabled" => false}}
      })

      assert Backends.problem("claude_code") == :disabled
    end

    test "an API backend is off until switched on, then needs its key (and a model)" do
      detection(false)
      SystemSettings.put_test_override(:assistant, %{})
      assert Backends.problem("anthropic_api") == :disabled

      SystemSettings.put_test_override(:assistant, %{
        backends: %{"anthropic_api" => %{"enabled" => true}, "openai_api" => %{"enabled" => true}}
      })

      assert Backends.problem("anthropic_api") == :no_key
      assert Backends.problem("openai_api") == :no_key

      SystemSettings.put_test_override(:assistant, %{
        backends: %{"anthropic_api" => %{"enabled" => true}, "openai_api" => %{"enabled" => true}},
        anthropic_api_key_set?: true,
        openai_api_key_set?: true
      })

      assert Backends.problem("anthropic_api") == nil
      assert Backends.problem("openai_api") == :no_model
    end

    test "an OpenAI-compatible server on the loopback needs no key" do
      detection(false)

      SystemSettings.put_test_override(:assistant, %{
        backends: %{
          "openai_api" => %{
            "enabled" => true,
            "model" => "llama3",
            "base_url" => "http://127.0.0.1:11434/v1"
          }
        }
      })

      assert Backends.usable() == ["openai_api"]
    end

    test "in a container without an agent, Claude Code is off until switched on" do
      detection(false, true)
      SystemSettings.put_test_override(:assistant, %{})
      assert Backends.problem("claude_code") == :disabled

      SystemSettings.put_test_override(:assistant, %{
        backends: %{"claude_code" => %{"enabled" => true}}
      })

      assert Backends.problem("claude_code") == :not_found
    end

    test "in a container that ships the agent, Claude Code is on" do
      detection(true, true)
      SystemSettings.put_test_override(:assistant, %{})
      assert Backends.usable() == ["claude_code"]
    end

    test "host.docker.internal needs no key in a container, and one elsewhere" do
      SystemSettings.put_test_override(:assistant, %{
        backends: %{
          "openai_api" => %{
            "enabled" => true,
            "model" => "qwen3-coder:30b",
            "base_url" => "http://host.docker.internal:11434/v1"
          }
        }
      })

      detection(false, true)
      assert Backends.problem("openai_api") == nil

      detection(false, false)
      assert Backends.problem("openai_api") == :no_key
    end
  end

  describe "the tool list" do
    defp tools(base_url, pick) do
      SystemSettings.put_test_override(:assistant, %{
        backends: %{"openai_api" => %{"base_url" => base_url, "tools" => pick}}
      })

      Backends.api_config("openai_api").tools
    end

    test "with none picked, compact on a local server and every tool elsewhere" do
      for url <- [
            "http://127.0.0.1:11434/v1",
            "http://localhost:11434/v1",
            "http://[::1]:11434/v1",
            "http://host.docker.internal:11434/v1",
            "http://192.168.1.20:11434/v1",
            "http://10.0.0.5/v1",
            "http://172.20.0.3/v1",
            "http://100.101.102.103/v1",
            "http://mac-mini.local:11434/v1"
          ] do
        assert tools(url, nil) == "compact", url
        assert tools(url, "") == "compact", url
      end

      for url <- ["https://api.example.com/v1", "http://8.8.8.8/v1", "http://172.32.0.1/v1", nil] do
        assert tools(url, nil) == nil, inspect(url)
      end
    end

    test "a pick holds whatever the address" do
      assert tools("http://127.0.0.1:11434/v1", "all") == nil
      assert tools("https://api.example.com/v1", "compact") == "compact"
    end
  end

  describe "prompt caching" do
    test "on unless switched off" do
      SystemSettings.put_test_override(:assistant, %{backends: %{}})
      assert Backends.api_config("anthropic_api").prompt_caching == true

      SystemSettings.put_test_override(:assistant, %{
        backends: %{"anthropic_api" => %{"prompt_caching" => false}}
      })

      assert Backends.api_config("anthropic_api").prompt_caching == false
    end
  end

  describe "the context window" do
    test "reads a whole number of tokens in range, empty for none" do
      assert Backends.parse_context_window("65536") == {:ok, 65_536}
      assert Backends.parse_context_window(" 65,536 ") == {:ok, 65_536}
      assert Backends.parse_context_window("131_072") == {:ok, 131_072}
      assert Backends.parse_context_window("") == {:ok, nil}
      assert Backends.parse_context_window(nil) == {:ok, nil}

      for bad <- ["64k", "1.5", "-1", "100", "20000000", 3.0] do
        assert Backends.parse_context_window(bad) == :error, inspect(bad)
      end
    end

    test "reaches the OpenAI-compatible backend's config, not the Anthropic one's" do
      SystemSettings.put_test_override(:assistant, %{
        backends: %{
          "openai_api" => %{"context_window" => 65_536},
          "anthropic_api" => %{"context_window" => 65_536}
        }
      })

      assert Backends.api_config("openai_api").context_window == 65_536
      assert Backends.api_config("anthropic_api").context_window == nil

      SystemSettings.put_test_override(:assistant, %{
        backends: %{"openai_api" => %{"context_window" => "nonsense"}}
      })

      assert Backends.api_config("openai_api").context_window == nil
    end
  end

  describe "Access.for_user/2" do
    setup do
      detection(true)

      SystemSettings.put_test_override(:assistant, %{
        backends: %{"anthropic_api" => %{"enabled" => true}},
        anthropic_api_key_set?: true,
        default_backend: "anthropic_api"
      })

      %{tenant: Alternera.TestHelpers.create_tenant()}
    end

    defp admin(backend),
      do: %{id: Ecto.UUID.generate(), is_super_admin: true, assistant_backend: backend}

    test "the user's choice when offered", %{tenant: tenant} do
      assert Access.for_user(admin("claude_code"), tenant.id) == "claude_code"
    end

    test "else the tenant's default, else the installation's", %{tenant: tenant} do
      assert Access.for_user(admin(nil), tenant.id) == "anthropic_api"
      assert Access.for_user(admin("openai_api"), tenant.id) == "anthropic_api"

      {:ok, _} =
        TenantConfig.put(
          tenant.id,
          %{default_backend: "claude_code"},
          Alternera.SystemActor.new()
        )

      assert Access.for_user(admin(nil), tenant.id) == "claude_code"
    end

    test "else the first offered one", %{tenant: tenant} do
      SystemSettings.put_test_override(:assistant, %{default_backend: "openai_api"})
      assert Access.for_user(admin(nil), tenant.id) == "claude_code"
    end
  end

  describe "API keys" do
    test "stored encrypted, kept when left blank, removed on a clear" do
      assert {:ok, %{anthropic_api_key_set?: true}} =
               SystemSettings.put_assistant(%{anthropic_api_key: "sk-ant-stored"})

      [row] = Ash.read!(InstallationSettings, authorize?: false)
      refute row.assistant_anthropic_api_key_encrypted == "sk-ant-stored"
      assert SystemSettings.assistant_api_key("anthropic_api") == "sk-ant-stored"

      assert {:ok, %{anthropic_api_key_set?: true}} =
               SystemSettings.put_assistant(%{anthropic_api_key: "", retention_days: 7})

      assert SystemSettings.assistant_api_key("anthropic_api") == "sk-ant-stored"

      assert {:ok, %{anthropic_api_key_set?: false}} =
               SystemSettings.put_assistant(%{clear_anthropic_api_key: true})

      assert SystemSettings.assistant_api_key("anthropic_api") == nil
    end

    test "setting one key leaves the other alone" do
      {:ok, _} = SystemSettings.put_assistant(%{openai_api_key: "sk-openai"})
      {:ok, _} = SystemSettings.put_assistant(%{anthropic_api_key: "sk-ant"})

      assert SystemSettings.assistant_api_key("openai_api") == "sk-openai"
      assert SystemSettings.assistant_api_key("anthropic_api") == "sk-ant"
    end

    test "the environment's key wins over the stored one" do
      {:ok, _} = SystemSettings.put_assistant(%{anthropic_api_key: "sk-ant-stored"})
      Application.put_env(:alternera, :assistant_api_keys, anthropic: "sk-ant-env")

      assert SystemSettings.assistant_api_key("anthropic_api") == "sk-ant-env"
      assert SystemSettings.assistant_api_key_from_env?("anthropic_api")
      refute SystemSettings.assistant_api_key_from_env?("openai_api")
    end

    test "backends and the default are stored" do
      backends = %{"anthropic_api" => %{"enabled" => true, "model" => "claude-sonnet-5-5"}}

      assert {:ok, %{backends: ^backends, default_backend: "anthropic_api"}} =
               SystemSettings.put_assistant(%{
                 backends: backends,
                 default_backend: "anthropic_api"
               })

      SystemSettings.clear_assistant_cache()
      assert %{backends: ^backends, default_backend: "anthropic_api"} = SystemSettings.assistant()
    end
  end

  describe "Fetch models with the form's unsaved values" do
    setup do
      %{fake: Alternera.FakeModelApi.start([])}
    end

    defp chat_api_at(url),
      do: %{"openai_api" => %{"enabled" => true, "base_url" => url}}

    test "a typed key is used before it is saved, and the stored one otherwise", %{fake: fake} do
      SystemSettings.put_test_override(:assistant, %{backends: chat_api_at(fake.url)})
      {:ok, _} = SystemSettings.put_assistant(%{openai_api_key: "stored-key"})

      unsaved = %{"openai_api" => %{api_key: " typed-key ", clear_api_key: false}}

      assert {:ok, ["model-new", "model-old"]} =
               Backends.fetch_models("openai_api", :installation, unsaved)

      assert {:ok, _} =
               Backends.fetch_models("openai_api", :installation, %{
                 "openai_api" => %{api_key: "", clear_api_key: false}
               })

      assert {:ok, _} = Backends.fetch_models("openai_api")

      assert Alternera.FakeModelApi.listed_with(fake) ==
               ["typed-key", "stored-key", "stored-key"]
    end

    test "a key the form removes is not used", %{fake: fake} do
      SystemSettings.put_test_override(:assistant, %{backends: chat_api_at(fake.url)})
      {:ok, _} = SystemSettings.put_assistant(%{openai_api_key: "stored-key"})

      assert {:ok, _} =
               Backends.fetch_models("openai_api", :installation, %{
                 "openai_api" => %{api_key: nil, clear_api_key: true}
               })

      assert Alternera.FakeModelApi.listed_with(fake) == [nil]
    end

    test "an unsaved base URL is asked instead of the saved one", %{fake: fake} do
      SystemSettings.put_test_override(:assistant, %{
        backends: chat_api_at("http://127.0.0.1:1/v1")
      })

      assert {:ok, ["model-new", "model-old"]} =
               Backends.fetch_models("openai_api", :installation, %{
                 "openai_api" => %{api_key: "typed-key", base_url: fake.url}
               })

      assert Alternera.FakeModelApi.listed_with(fake) == ["typed-key"]
    end

    test "the environment's key wins over a typed one", %{fake: fake} do
      SystemSettings.put_test_override(:assistant, %{backends: chat_api_at(fake.url)})
      Application.put_env(:alternera, :assistant_api_keys, openai: "env-key")

      assert {:ok, _} =
               Backends.fetch_models("openai_api", :installation, %{
                 "openai_api" => %{api_key: "typed-key"}
               })

      assert Alternera.FakeModelApi.listed_with(fake) == ["env-key"]
    end

    test "the coding agent asks the Anthropic API with a typed Anthropic key", %{fake: fake} do
      SystemSettings.put_test_override(:assistant, %{
        backends: %{"anthropic_api" => %{"base_url" => fake.url}}
      })

      assert {:ok, ["model-new", "model-old"]} =
               Backends.fetch_models("claude_code", :installation, %{
                 "anthropic_api" => %{api_key: "typed-anthropic-key"}
               })

      assert Alternera.FakeModelApi.listed_with(fake) == ["typed-anthropic-key"]

      # Without one, the names the proxy knows; no request.
      assert {:ok, ["opus", "sonnet", "haiku" | _]} =
               Backends.fetch_models("claude_code", :installation, %{})

      assert Alternera.FakeModelApi.listed_with(fake) == ["typed-anthropic-key"]
    end

    test "a tenant's typed key and base URL are used, the address checked", %{fake: fake} do
      tenant = Alternera.TestHelpers.create_tenant()
      admin = Alternera.TestHelpers.create_user(%{is_super_admin: true})
      fake_url = String.replace(fake.url, "127.0.0.1", "localhost")

      {:ok, _} =
        TenantConfig.put(
          tenant.id,
          %{
            backends: %{"openai_api" => %{"enabled" => true, "base_url" => fake_url}},
            openai_api_key: "tenant-stored-key"
          },
          admin
        )

      assert {:ok, ["model-new", "model-old"]} =
               Backends.fetch_models("openai_api", {:tenant, tenant.id}, %{
                 "openai_api" => %{api_key: "tenant-typed-key", base_url: fake_url}
               })

      assert {:ok, _} =
               Backends.fetch_models("openai_api", {:tenant, tenant.id}, %{
                 "openai_api" => %{api_key: "", base_url: fake_url}
               })

      assert Alternera.FakeModelApi.listed_with(fake) ==
               ["tenant-typed-key", "tenant-stored-key"]

      assert {:error, {:base_url, _reason}} =
               Backends.fetch_models("openai_api", {:tenant, tenant.id}, %{
                 "openai_api" => %{api_key: "typed", base_url: "http://169.254.169.254/v1"}
               })
    end

    test "a tenant's stored key is not sent to an unsaved address on another server", %{
      fake: fake
    } do
      tenant = Alternera.TestHelpers.create_tenant()
      admin = Alternera.TestHelpers.create_user(%{is_super_admin: true})

      {:ok, _} =
        TenantConfig.put(
          tenant.id,
          %{
            backends: %{
              "openai_api" => %{"enabled" => true, "base_url" => "http://localhost:1/v1"}
            },
            openai_api_key: "tenant-stored-key"
          },
          admin
        )

      # The fake stands for a server the form names and nobody saved.
      elsewhere = String.replace(fake.url, "127.0.0.1", "localhost")

      for form <- [%{base_url: elsewhere}, %{api_key: "  ", base_url: elsewhere}] do
        assert {:error, {:openai_api_key, :reenter}} =
                 Backends.fetch_models("openai_api", {:tenant, tenant.id}, %{"openai_api" => form})
      end

      assert Alternera.FakeModelApi.listed_with(fake) == []

      # A key typed in goes there, and so does a request without one when
      # the form removes the stored key; the stored key never does.
      assert {:ok, _} =
               Backends.fetch_models("openai_api", {:tenant, tenant.id}, %{
                 "openai_api" => %{api_key: "typed-key", base_url: elsewhere}
               })

      Backends.fetch_models("openai_api", {:tenant, tenant.id}, %{
        "openai_api" => %{clear_api_key: true, base_url: elsewhere}
      })

      refute "tenant-stored-key" in Alternera.FakeModelApi.listed_with(fake)
      assert "typed-key" in Alternera.FakeModelApi.listed_with(fake)
    end
  end

  describe "the coding agent's program path" do
    setup do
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

    test "a stored path is applied at boot unless the configuration sets one", %{
      fake_agent: fake_agent
    } do
      {:ok, _} =
        SystemSettings.put_assistant(%{
          backends: %{"claude_code" => %{"executable" => fake_agent}}
        })

      Application.put_env(:alternera, :assistant_executable, "/nonexistent/agent")
      :persistent_term.put({Availability, :detection}, Availability.detect())
      :ok = Availability.apply_stored_path()
      refute Availability.found?()

      Application.delete_env(:alternera, :assistant_executable)
      :ok = Availability.apply_stored_path()
      assert Availability.found?()
      assert Availability.executable() == fake_agent
    end
  end
end
