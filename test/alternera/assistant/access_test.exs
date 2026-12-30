defmodule Alternera.Assistant.AccessTest do
  @moduledoc """
  Who may use the assistant in a tenant, and on which backend
  (`Assistant.Access`), over the tenant's settings (`Assistant.TenantConfig`):
  the tenant's switch and its rule of who may use it, the installation's
  backends offered to super admins always and to others only when shared,
  a tenant's own API backends with their keys, and the address check on a
  tenant's OpenAI-compatible server.
  """
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers,
    only: [create_user: 1, create_tenant: 0, create_membership: 3]

  alias Alternera.Assistant.Access
  alias Alternera.Assistant.Backends
  alias Alternera.Assistant.Conversation
  alias Alternera.Assistant.ConversationKey
  alias Alternera.Assistant.TenantConfig
  alias Alternera.Assistant.TenantSettings
  alias Alternera.Licensing
  alias Alternera.SystemSettings

  setup do
    tenant = create_tenant()
    admin = create_user(%{is_super_admin: true})
    owner = create_user(%{})
    create_membership(owner, tenant, "tenant_admin")
    viewer = create_user(%{})
    viewer_membership = create_membership(viewer, tenant, "log_viewer")

    %{
      tenant: tenant,
      admin: admin,
      owner: owner,
      viewer: viewer,
      viewer_membership: viewer_membership
    }
  end

  defp share_coding_agent, do: share(%{"claude_code" => %{"shared" => true}})

  defp share(backends), do: SystemSettings.put_test_override(:assistant, %{backends: backends})

  defp put!(tenant, params, actor) do
    {:ok, settings} = TenantConfig.put(tenant.id, params, actor)
    settings
  end

  describe "the installation's backends" do
    test "a super admin may use them in any tenant, members only once they are shared", %{
      tenant: tenant,
      admin: admin,
      owner: owner
    } do
      assert Access.offered?(admin, tenant.id)
      assert Access.source(admin, tenant.id, "claude_code") == :installation

      assert Access.may_use?(owner, tenant.id)
      refute Access.offered?(owner, tenant.id)
      assert Access.problem(owner, tenant.id, "claude_code") == :not_shared

      share_coding_agent()
      assert Access.offered?(owner, tenant.id)
      assert Access.usable(owner, tenant.id) == ["claude_code"]
    end

    test "nothing is offered while the installation switch is off", %{
      tenant: tenant,
      admin: admin
    } do
      SystemSettings.put_test_override(:assistant, %{enabled: false})
      refute Access.offered?(admin, tenant.id)
    end
  end

  describe "the tenant's rule" do
    setup do
      share_coding_agent()
      :ok
    end

    test "every member by default, and nobody outside the tenant", %{
      tenant: tenant,
      viewer: viewer
    } do
      assert Access.offered?(viewer, tenant.id)
      refute Access.offered?(create_user(%{}), tenant.id)
      assert Access.member_backends(tenant.id) == ["claude_code"]
    end

    test "tenant admins only", %{tenant: tenant, admin: admin, owner: owner, viewer: viewer} do
      put!(tenant, %{users: :tenant_admins}, owner)

      assert Access.offered?(owner, tenant.id)
      refute Access.offered?(viewer, tenant.id)
      assert Access.offered?(admin, tenant.id)
    end

    test "chosen members: tenant admins and the members marked", %{
      tenant: tenant,
      owner: owner,
      viewer: viewer,
      viewer_membership: membership
    } do
      put!(tenant, %{"users" => "chosen"}, owner)
      refute Access.offered?(viewer, tenant.id)

      # A membership change drops the cached standing at once.
      Ash.update!(membership, %{assistant_allowed: true}, actor: owner)
      assert Access.offered?(viewer, tenant.id)
      assert Access.offered?(owner, tenant.id)
    end

    test "the tenant's switch holds for super admins too", %{
      tenant: tenant,
      admin: admin,
      owner: owner
    } do
      put!(tenant, %{enabled: false}, owner)

      refute Access.offered?(admin, tenant.id)
      refute Access.offered?(owner, tenant.id)
    end

    test "a member who is not a tenant admin may not change the settings", %{
      tenant: tenant,
      viewer: viewer
    } do
      assert {:error, %Ash.Error.Forbidden{}} =
               TenantConfig.put(tenant.id, %{users: :everyone}, viewer)
    end
  end

  describe "a tenant's own API backends" do
    test "run on the tenant's key, ahead of the installation's", %{
      tenant: tenant,
      owner: owner,
      viewer: viewer
    } do
      settings =
        put!(
          tenant,
          %{
            backends: %{
              "anthropic_api" => %{
                "enabled" => true,
                "model" => "claude-sonnet-5-5",
                "models" => ["claude-sonnet-5-5", "claude-haiku-5-5"],
                # Not a tenant's to set: dropped on save.
                "base_url" => "https://elsewhere.example"
              }
            },
            anthropic_api_key: "sk-tenant-1"
          },
          owner
        )

      assert settings.anthropic_api_key_set?
      refute Map.has_key?(settings, :anthropic_api_key)
      refute Map.has_key?(settings.backends["anthropic_api"], "base_url")

      assert Access.usable(viewer, tenant.id) == ["anthropic_api"]
      assert Access.source(viewer, tenant.id, "anthropic_api") == :tenant
      assert Access.for_user(viewer, tenant.id) == "anthropic_api"

      source = Access.settings_source(viewer, tenant.id, "anthropic_api")
      assert source == {:tenant, tenant.id}
      assert Backends.models("anthropic_api", source) == ["claude-sonnet-5-5", "claude-haiku-5-5"]
      assert Backends.effective_model("anthropic_api", "claude-haiku-5-5", source)

      assert {:ok, config} = Backends.api_config("anthropic_api", source)
      assert config.api_key == "sk-tenant-1"
      assert config.model == "claude-sonnet-5-5"
    end

    test "the key is stored encrypted, kept on a blank save and removed on a clear", %{
      tenant: tenant,
      owner: owner
    } do
      put!(tenant, %{anthropic_api_key: "sk-tenant-2"}, owner)

      row = TenantSettings.for_tenant!(tenant: tenant.id, authorize?: false)
      refute row.anthropic_api_key_encrypted == "sk-tenant-2"
      assert TenantConfig.api_key(tenant.id, "anthropic_api") == "sk-tenant-2"

      put!(tenant, %{anthropic_api_key: "", users: :tenant_admins}, owner)
      assert TenantConfig.api_key(tenant.id, "anthropic_api") == "sk-tenant-2"

      settings = put!(tenant, %{clear_anthropic_api_key: true}, owner)
      refute settings.anthropic_api_key_set?
      assert TenantConfig.api_key(tenant.id, "anthropic_api") == nil
    end

    test "a switched-on backend says what it lacks", %{tenant: tenant, owner: owner} do
      put!(
        tenant,
        %{
          backends: %{
            "anthropic_api" => %{"enabled" => true},
            "openai_api" => %{"enabled" => true}
          }
        },
        owner
      )

      assert Access.tenant_problem(tenant.id, "anthropic_api") == :no_key
      assert Access.tenant_problem(tenant.id, "openai_api") == :no_model
      assert Access.problem(owner, tenant.id, "anthropic_api") == :no_key
    end
  end

  describe "saving" do
    test "a field left out is filled from the stored row, not a stale cache", %{
      tenant: tenant,
      owner: owner
    } do
      put!(
        tenant,
        %{backends: %{"anthropic_api" => %{"enabled" => true, "model" => "new"}}},
        owner
      )

      # Another node's cached copy, older than the row.
      Alternera.RecordCache.put(
        {:assistant_tenant_config, tenant.id},
        TenantConfig.defaults(),
        30_000
      )

      settings = put!(tenant, %{enabled: false}, owner)
      assert settings.backends["anthropic_api"]["model"] == "new"
    end

    test "a stored OpenAI-compatible key does not follow its address to another host", %{
      tenant: tenant,
      owner: owner
    } do
      backend = fn url ->
        %{backends: %{"openai_api" => %{"enabled" => true, "model" => "m", "base_url" => url}}}
      end

      put!(tenant, Map.put(backend.("https://8.8.8.8/v1"), :openai_api_key, "sk-old"), owner)

      # The same host keeps it.
      put!(tenant, backend.("https://8.8.8.8/v2"), owner)
      assert TenantConfig.api_key(tenant.id, "openai_api") == "sk-old"

      # Another host needs the key again, or its removal.
      assert {:error, {:openai_api_key, :reenter}} =
               TenantConfig.put(tenant.id, backend.("https://8.8.4.4/v1"), owner)

      assert TenantConfig.api_key(tenant.id, "openai_api") == "sk-old"

      put!(tenant, Map.put(backend.("https://8.8.4.4/v1"), :openai_api_key, "sk-new"), owner)
      assert TenantConfig.api_key(tenant.id, "openai_api") == "sk-new"

      put!(tenant, Map.put(backend.("https://1.1.1.1/v1"), :clear_openai_api_key, true), owner)
      assert TenantConfig.api_key(tenant.id, "openai_api") == nil
    end
  end

  describe "an OpenAI-compatible address" do
    # The test configuration allowlists localhost and 127.0.0.1, as an
    # operator does to reach a model server on the proxy's machine.

    test "a metadata or private address off the allowlist is refused when saved", %{
      tenant: tenant,
      owner: owner
    } do
      for url <- ["http://169.254.169.254/v1", "http://10.1.2.3:11434/v1"] do
        assert {:error, {:base_url, _reason}} =
                 TenantConfig.put(
                   tenant.id,
                   %{backends: %{"openai_api" => %{"base_url" => url}}},
                   owner
                 )
      end

      assert :ok = TenantConfig.check_base_url("http://127.0.0.1:11434/v1")
      # Only IPv4 is dialed, so an IPv6 address is refused up front.
      assert {:error, {:base_url, :ipv6}} =
               TenantConfig.check_base_url("http://[fd00::5]:11434/v1")

      assert {:error, {:base_url, :ipv6}} = TenantConfig.check_base_url("http://[::1]/v1")
      assert {:error, {:base_url, :invalid}} = TenantConfig.check_base_url("not a url")
      assert :ok = TenantConfig.check_base_url("")
    end

    test "a name is looked up when called and dialed at the address checked", %{
      tenant: tenant,
      owner: owner
    } do
      put!(
        tenant,
        %{
          backends: %{
            "openai_api" => %{
              "enabled" => true,
              "model" => "m",
              "base_url" => "http://localhost:11434/v1"
            }
          }
        },
        owner
      )

      # No key, but a server of its own: offered.
      assert Access.source(owner, tenant.id, "openai_api") == :tenant

      assert {:ok, config} = Backends.api_config("openai_api", {:tenant, tenant.id})
      assert config.base_url == "http://127.0.0.1:11434/v1"
      # Not `:connect_options`: Req starts a pool that never ends for each
      # value of those.
      assert config.req_options == [server_name: "localhost"]
    end
  end

  describe "the conversation key" do
    test "carries the member's role, and is refused to anyone the tenant does not let in", %{
      tenant: tenant,
      admin: admin,
      owner: owner,
      viewer: viewer
    } do
      share_coding_agent()

      {:ok, conversation} =
        Conversation.start(%{tenant_id: tenant.id}, actor: viewer)

      assert {:ok, key, _plaintext} = ConversationKey.mint(conversation, viewer)
      assert key.role == :log_viewer

      put!(tenant, %{users: :tenant_admins}, owner)
      assert {:error, :not_allowed} = ConversationKey.mint(conversation, viewer)

      # A super admin without a membership works as a tenant admin.
      {:ok, theirs} =
        Conversation.start(%{tenant_id: tenant.id}, actor: admin)

      assert {:ok, key, _plaintext} = ConversationKey.mint(theirs, admin)
      assert key.role == :tenant_admin
    end
  end

  describe "the Free edition" do
    test "its super admin keeps the installation's backends without sharing them", %{
      tenant: tenant,
      admin: admin
    } do
      Licensing.put_test_override(:pro, false)
      Licensing.put_test_override(:features, %{multi_user: false})

      assert Access.offered?(admin, tenant.id)
    end

    test "a tenant's own backends and default count for nothing there", %{
      tenant: tenant,
      admin: admin,
      owner: owner
    } do
      put!(
        tenant,
        %{
          backends: %{"anthropic_api" => %{"enabled" => true}},
          anthropic_api_key: "sk-tenant",
          default_backend: "anthropic_api"
        },
        owner
      )

      assert Access.source(admin, tenant.id, "anthropic_api") == :tenant

      Licensing.put_test_override(:pro, false)
      Licensing.put_test_override(:features, %{multi_user: false})

      assert Access.source(admin, tenant.id, "anthropic_api") == nil
      assert Access.usable(admin, tenant.id) == ["claude_code"]
      assert Access.for_user(admin, tenant.id) == "claude_code"
    end
  end

  describe "tenants_on_own_backend/2" do
    test "names the tenants whose own API backend is on and has its key", %{
      tenant: tenant,
      owner: owner
    } do
      other = create_tenant()
      tenants = [{tenant.id, "Mine"}, {other.id, "Other"}]
      assert Access.tenants_on_own_backend("anthropic_api", tenants) == []

      put!(tenant, %{backends: %{"anthropic_api" => %{"enabled" => true}}}, owner)
      assert Access.tenants_on_own_backend("anthropic_api", tenants) == []

      put!(tenant, %{anthropic_api_key: "sk-tenant"}, owner)
      assert Access.tenants_on_own_backend("anthropic_api", tenants) == [{tenant.id, "Mine"}]
      assert Access.tenants_on_own_backend("openai_api", tenants) == []
      assert Access.tenants_on_own_backend("claude_code", tenants) == []

      Licensing.put_test_override(:features, %{multi_user: false})
      assert Access.tenants_on_own_backend("anthropic_api", tenants) == []
    end
  end

  describe "the assistant itself" do
    defp with_conversation_key(user, tenant) do
      key = %{role: :tenant_admin, tenant_id: tenant.id, conversation_id: Ecto.UUID.generate()}
      %{user | __metadata__: Map.put(user.__metadata__ || %{}, :api_key, key)}
    end

    test "may not change who uses it, its keys or a member's choice", %{
      tenant: tenant,
      admin: admin,
      viewer_membership: membership
    } do
      actor = with_conversation_key(admin, tenant)

      assert {:error, error} = TenantConfig.put(tenant.id, %{users: :everyone}, actor)
      assert Exception.message(error) =~ "may not change what it is allowed to read"

      assert {:error, _} = TenantConfig.put(tenant.id, %{anthropic_api_key: "sk-x"}, actor)

      assert {:error, _} =
               membership
               |> Ash.Changeset.for_update(:update, %{assistant_allowed: true}, actor: actor)
               |> Ash.update()
    end
  end
end
