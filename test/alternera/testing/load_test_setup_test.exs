defmodule Alternera.Testing.LoadTestSetupTest do
  @moduledoc """
  `Testing.LoadTestSetup.reset_tenant_settings/1` of the Load Test tenant
  also takes away a load run's pipeline profile (spec 047, T071): its
  pipelines go and the tenant is back in interpreted mode. Another tenant's
  reset leaves profiles, compiled mode and the held-bytes budget alone.
  """
  # async: false — the profile is installed compiled, which compiles off the
  # test process (the sandbox must be shared) and loads a module into the one
  # global code server. The stream limit it holds is application-wide too.
  use Alternera.DataCase, async: false

  import Alternera.TestHelpers

  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Storage
  alias Alternera.Proxy.ConnectionAdmission
  alias Alternera.ScopedEnv
  alias Alternera.Settings.Defaults
  alias Alternera.SystemActor
  alias Alternera.Testing.LoadTestSetup
  alias Alternera.Testing.PipelineProbe
  alias Alternera.Testing.PipelineProfiles

  setup do
    ScopedEnv.put_test_override(:test_mode_enabled, true)
    %{tenant_id: create_tenant().id}
  end

  test "the Load Test tenant's reset disables the pipeline profile and leaves the tenant interpreted" do
    tenant_id = create_tenant(%{name: "Load Test"}).id

    assert {:ok, %{pipeline_ids: [_ | _], compiled_version: version}} =
             PipelineProfiles.install(tenant_id, "transform:full", "compiled")

    assert is_integer(version)

    assert {:ok, _tenant} = LoadTestSetup.reset_tenant_settings(tenant_id)

    pipelines = Ash.read!(Pipeline, actor: SystemActor.new(), tenant: tenant_id)
    assert pipelines != []
    assert Enum.all?(pipelines, &(&1.enabled == false))

    refute Ash.get!(Alternera.Accounts.Tenant, tenant_id, authorize?: false).body_transformations_enabled

    assert match?({:ok, %{active_version: nil}}, Storage.get_compilation_status(tenant_id)) or
             match?({:error, _}, Storage.get_compilation_status(tenant_id))
  end

  test "reset_tenant_settings/1 on a tenant without a profile still resets", %{
    tenant_id: tenant_id
  } do
    assert {:ok, _tenant} = LoadTestSetup.reset_tenant_settings(tenant_id)
    assert Ash.read!(Pipeline, actor: SystemActor.new(), tenant: tenant_id) == []
  end

  # The held-bytes budget is the whole instance's: resetting a tenant that
  # is not the Load Test tenant must leave a cut limit alone.
  test "another tenant's reset leaves the held-bytes budget alone",
       %{tenant_id: tenant_id} do
    {:ok, before} = PipelineProbe.set_budget_limit(12_345)

    try do
      assert {:ok, _tenant} = LoadTestSetup.reset_tenant_settings(tenant_id)
      assert PipelineProbe.held_bytes().limit_bytes == 12_345
    after
      PipelineProbe.set_budget_limit(before)
    end
  end

  describe "hold_http2_streams/1" do
    setup do
      inbound = Application.get_env(:alternera, :inbound, [])
      on_exit(fn -> Application.put_env(:alternera, :inbound, inbound) end)
      %{inbound: inbound}
    end

    test "sets the first limit and the ceiling, and the reset puts both back", %{inbound: inbound} do
      tenant_id = create_tenant(%{name: "Load Test"}).id

      assert :ok = LoadTestSetup.hold_http2_streams(16)
      # A second change in the same run must not become the value put back.
      assert :ok = LoadTestSetup.configure_http2_initial_max_streams(12)

      assert Alternera.SettingsCache.get_settings(tenant_id).inbound_http2_max_concurrent_streams ==
               16

      assert Application.get_env(:alternera, :inbound)[:http2_initial_max_concurrent_streams] ==
               12

      assert {:ok, tenant} = LoadTestSetup.reset_tenant_settings(tenant_id)
      assert tenant.inbound_http2_max_concurrent_streams == nil
      assert Enum.sort(Application.get_env(:alternera, :inbound)) == Enum.sort(inbound)
    end

    test "without a Load Test tenant it changes nothing", %{inbound: inbound} do
      assert {:error, :tenant_not_found} = LoadTestSetup.hold_http2_streams(16)
      assert Application.get_env(:alternera, :inbound, []) == inbound
    end
  end

  test "raise_connections_per_ip/1 raises the limit per address, and the reset puts it back" do
    tenant_id = create_tenant(%{name: "Load Test"}).id

    limit = fn ->
      :persistent_term.get({ConnectionAdmission, :max_connections_per_ip})
    end

    configured = Defaults.max_connections_per_ip()
    on_exit(&ConnectionAdmission.restore_max_connections_per_ip/0)

    assert :ok = LoadTestSetup.raise_connections_per_ip(configured + 1)
    assert limit.() == configured + 1

    assert :ok = LoadTestSetup.raise_connections_per_ip(1)
    assert limit.() == configured

    assert :ok = LoadTestSetup.raise_connections_per_ip(configured + 1)
    assert {:ok, _tenant} = LoadTestSetup.reset_tenant_settings(tenant_id)
    assert limit.() == configured
  end

  describe "the API key file" do
    @tag :tmp_dir
    test "a key that no longer signs in is replaced", %{tmp_dir: tmp_dir} do
      tenant = create_tenant(%{name: "Load Test"})
      user = create_user()
      create_membership(user, tenant, "tenant_admin")

      stale = create_api_key(user, tenant, %{role: :tenant_admin})
      stale_plaintext = stale.__metadata__[:plaintext_api_key]
      Ash.destroy!(stale, authorize?: false, tenant: tenant.id)

      key_file = Path.join(tmp_dir, ".load_test_api_key")
      File.write!(key_file, stale_plaintext)

      assert {:ok, fresh} = LoadTestSetup.ensure_api_key(tenant, key_file)
      assert fresh != stale_plaintext
      assert File.read!(key_file) == fresh
      assert signs_in?(fresh)
    end

    @tag :tmp_dir
    test "a key that signs in is kept", %{tmp_dir: tmp_dir} do
      tenant = create_tenant(%{name: "Load Test"})
      user = create_user()
      create_membership(user, tenant, "tenant_admin")

      plaintext =
        create_api_key(user, tenant, %{role: :tenant_admin}).__metadata__[:plaintext_api_key]

      key_file = Path.join(tmp_dir, ".load_test_api_key")
      File.write!(key_file, plaintext <> "\n")

      assert {:ok, ^plaintext} = LoadTestSetup.ensure_api_key(tenant, key_file)
      assert File.read!(key_file) == plaintext <> "\n"
    end

    @tag :tmp_dir
    test "a key of another tenant is replaced", %{tmp_dir: tmp_dir} do
      tenant = create_tenant(%{name: "Load Test"})
      other = create_tenant()
      user = create_user()
      create_membership(user, tenant, "tenant_admin")
      create_membership(user, other, "tenant_admin")

      assert_replaced(
        tmp_dir,
        tenant,
        create_api_key(user, other, %{role: :tenant_admin}).__metadata__[:plaintext_api_key]
      )
    end

    @tag :tmp_dir
    test "a key below tenant_admin is replaced", %{tmp_dir: tmp_dir} do
      tenant = create_tenant(%{name: "Load Test"})
      user = create_user()
      create_membership(user, tenant, "tenant_admin")

      assert_replaced(
        tmp_dir,
        tenant,
        create_api_key(user, tenant, %{role: :log_viewer}).__metadata__[:plaintext_api_key]
      )
    end

    @tag :tmp_dir
    test "a key whose user is no longer a tenant_admin of the tenant is replaced", %{
      tmp_dir: tmp_dir
    } do
      tenant = create_tenant(%{name: "Load Test"})
      admin = create_user()
      create_membership(admin, tenant, "tenant_admin")
      demoted = create_user()
      create_membership(demoted, tenant, "log_viewer")

      assert_replaced(
        tmp_dir,
        tenant,
        create_api_key(demoted, tenant, %{role: :tenant_admin}).__metadata__[:plaintext_api_key]
      )
    end

    @tag :tmp_dir
    test "no key file: a new key is written", %{tmp_dir: tmp_dir} do
      tenant = create_tenant(%{name: "Load Test"})
      create_membership(create_user(), tenant, "tenant_admin")
      key_file = Path.join(tmp_dir, ".load_test_api_key")

      assert {:ok, fresh} = LoadTestSetup.ensure_api_key(tenant, key_file)
      assert File.read!(key_file) == fresh
      assert signs_in?(fresh)
    end
  end

  defp assert_replaced(tmp_dir, tenant, unusable) do
    key_file = Path.join(tmp_dir, ".load_test_api_key")
    File.write!(key_file, unusable)

    assert {:ok, fresh} = LoadTestSetup.ensure_api_key(tenant, key_file)
    assert fresh != unusable
    assert File.read!(key_file) == fresh
    assert signs_in?(fresh)
  end

  defp signs_in?(plaintext) do
    match?(
      {:ok, [_ | _]},
      Alternera.Accounts.User
      |> Ash.Query.for_read(:sign_in_with_api_key, %{api_key: plaintext},
        context: %{private: %{ash_authentication?: true}}
      )
      |> Ash.read(authorize?: false)
    )
  end
end
