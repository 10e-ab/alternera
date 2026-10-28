defmodule AlterneraProxy.Observatory.TestWorkerEnvTest do
  @moduledoc """
  Tests for `TestWorker.build_runner_env/3` (027) — the pure builder for the
  environment handed to the runner scripts. Asserts the contract table in
  specs/027-observatory-compiled-mode/contracts/runner_bundle.md §B.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Observatory.Target
  alias AlterneraProxy.Observatory.TestWorker

  @actor AlterneraProxy.SystemActor.new()

  defp create_target(attrs) do
    base = %{
      name: "env-target-#{System.unique_integer([:positive])}",
      proxy_host: "203.0.113.7",
      proxy_port: 9999,
      phoenix_scheme: :https,
      phoenix_host: "staging.example.com",
      phoenix_port: 8443,
      system_tenant_id: Ash.UUID.generate(),
      load_tenant_id: Ash.UUID.generate(),
      system_api_key: "sys-key",
      load_api_key: "load-key"
    }

    Target
    |> Ash.Changeset.for_create(:create, Map.merge(base, attrs), actor: @actor)
    |> Ash.create!()
  end

  defp env_map(target, test_type, opts) do
    {:ok, env} = TestWorker.build_runner_env(target, test_type, opts)
    Map.new(env)
  end

  @opts [runner_root: "/fake/runner", mix_env: "dev", release_runner?: false]

  describe "host variables" do
    test "hosts/ports/API_BASE_URL come from the target" do
      env = env_map(create_target(%{}), :system, @opts)

      assert env["PROXY_HOST"] == "203.0.113.7"
      assert env["PROXY_PORT"] == "9999"
      assert env["PHOENIX_HOST"] == "staging.example.com"
      assert env["PHOENIX_PORT"] == "8443"
      assert env["API_BASE_URL"] == "https://staging.example.com:8443"
    end

    test "http scheme produces http API_BASE_URL" do
      target = create_target(%{phoenix_scheme: :http, phoenix_port: 4000})
      env = env_map(target, :system, @opts)
      assert env["API_BASE_URL"] == "http://staging.example.com:4000"
    end
  end

  describe "credentials and tenants" do
    test "system runs get the decrypted system key and system tenant" do
      target = create_target(%{})
      env = env_map(target, :system, @opts)

      assert env["TEST_API_KEY"] == "sys-key"
      assert env["TEST_TENANT_ID"] == target.system_tenant_id
      refute Map.has_key?(env, "LOAD_TEST_TENANT_ID")
    end

    test "load runs get the decrypted load key and load tenant" do
      target = create_target(%{})
      env = env_map(target, :load, @opts)

      assert env["TEST_API_KEY"] == "load-key"
      assert env["LOAD_TEST_TENANT_ID"] == target.load_tenant_id
    end

    test "conformance runs reuse the system key and system tenant" do
      target = create_target(%{})
      env = env_map(target, :conformance, @opts)

      assert env["TEST_API_KEY"] == "sys-key"
      assert env["TEST_TENANT_ID"] == target.system_tenant_id
      refute Map.has_key?(env, "LOAD_TEST_TENANT_ID")
    end

    test "a configured second tenant exports its id and its OWN key" do
      # An API key carries one tenant_id, so the isolation tests cannot reach
      # tenant 2 with the tenant 1 key — each tenant ships its own scoped key
      # rather than one privileged key spanning both.
      tenant_2 = Ash.UUID.generate()

      target =
        create_target(%{system_tenant_2_id: tenant_2, system_api_key_2: "sys-key-2"})

      env = env_map(target, :system, @opts)

      assert env["TEST_TENANT_2_ID"] == tenant_2
      assert env["TEST_API_KEY_2"] == "sys-key-2"
      assert env["TEST_TENANT_ID"] == target.system_tenant_id
      assert env["TEST_API_KEY"] == "sys-key"
    end

    test "a target with no second tenant exports neither variable" do
      env = env_map(create_target(%{}), :system, @opts)

      refute Map.has_key?(env, "TEST_TENANT_2_ID")
      refute Map.has_key?(env, "TEST_API_KEY_2")
    end

    test "a second tenant without a key exports the id alone, and still builds" do
      # Deliberately not an error: the second tenant is optional, and every
      # suite's bootstrap resets both tenants, so a hard failure here would
      # take down the whole run instead of the tests that need the key.
      tenant_2 = Ash.UUID.generate()
      target = create_target(%{system_tenant_2_id: tenant_2})

      env = env_map(target, :system, @opts)

      assert env["TEST_TENANT_2_ID"] == tenant_2
      refute Map.has_key?(env, "TEST_API_KEY_2")
    end

    test "non-system runs never see the second tenant" do
      target =
        create_target(%{system_tenant_2_id: Ash.UUID.generate(), system_api_key_2: "sys-key-2"})

      for test_type <- [:load, :conformance, :download] do
        env = env_map(target, test_type, @opts)

        refute Map.has_key?(env, "TEST_TENANT_2_ID"),
               "#{test_type} runs must not receive the second system tenant"

        refute Map.has_key?(env, "TEST_API_KEY_2")
      end
    end

    test "conformance runs need the SYSTEM key — its absence is the reported error" do
      target = create_target(%{system_api_key: nil})

      assert {:error, {:missing_api_key, :system}} =
               TestWorker.build_runner_env(target, :conformance, @opts)
    end

    test "download runs reuse the LOAD key and LOAD tenant (037)" do
      # A download run drives the same tenant a load run does, so it draws the
      # same credential; the system key would authorise against the wrong
      # tenant's settings.
      target = create_target(%{})
      env = env_map(target, :download, @opts)

      assert env["TEST_API_KEY"] == "load-key"
      assert env["LOAD_TEST_TENANT_ID"] == target.load_tenant_id
      refute Map.has_key?(env, "TEST_TENANT_ID")
    end

    test "download runs need the LOAD key — its absence is the reported error" do
      target = create_target(%{load_api_key: nil})

      assert {:error, {:missing_api_key, :load}} =
               TestWorker.build_runner_env(target, :download, @opts)
    end

    test "a download run's environment differs from a load run's only by additions" do
      target = create_target(%{})
      load_env = env_map(target, :load, @opts)
      download_env = env_map(target, :download, @opts)

      for {key, value} <- load_env do
        assert download_env[key] == value,
               "#{key} differs between load and download runs"
      end
    end

    test "a remote target is accepted — download runs are not local-only (D4)" do
      # Unlike conformance, nothing in this suite dials back to 127.0.0.1: it
      # needs the target's proxy address and the target's API, both of which a
      # remote target supplies.
      target = create_target(%{is_local: false, proxy_host: "203.0.113.7"})

      assert {:ok, env} = TestWorker.build_runner_env(target, :download, @opts)
      assert Map.new(env)["PROXY_HOST"] == "203.0.113.7"
    end

    test "missing key for the run type is an error, not a silent blank" do
      target = create_target(%{system_api_key: nil})

      assert {:error, {:missing_api_key, :system}} =
               TestWorker.build_runner_env(target, :system, @opts)
    end
  end

  describe "PROXY_NODE" do
    test "present when the target declares a telemetry node" do
      target = create_target(%{telemetry_node: "alternera_proxy@10.0.0.5"})
      env = env_map(target, :system, @opts)
      assert env["PROXY_NODE"] == "alternera_proxy@10.0.0.5"
    end

    test "omitted when the target has no telemetry node" do
      env = env_map(create_target(%{}), :system, @opts)
      refute Map.has_key?(env, "PROXY_NODE")
    end
  end

  describe "runner environment" do
    test "MIX_ENV comes from opts (manifest), not hardcoded" do
      env = env_map(create_target(%{}), :system, Keyword.put(@opts, :mix_env, "prod"))
      assert env["MIX_ENV"] == "prod"
    end

    test "MIX_INSTALL_DIR set only for a release runner bundle" do
      env = env_map(create_target(%{}), :load, @opts)
      refute Map.has_key?(env, "MIX_INSTALL_DIR")

      release_opts = Keyword.put(@opts, :release_runner?, true)
      env = env_map(create_target(%{}), :load, release_opts)
      assert env["MIX_INSTALL_DIR"] == "/fake/runner/.mix_install"
    end
  end

  describe "TEST_AUTH_MODE (FR-052)" do
    test "non-local target defaults to basic auth" do
      env = env_map(create_target(%{}), :system, @opts)
      assert env["TEST_AUTH_MODE"] == "basic"
    end

    test "local target defaults to ip auth (pre-027 behavior)" do
      target = create_target(%{is_local: true})
      env = env_map(target, :system, @opts)
      assert env["TEST_AUTH_MODE"] == "ip"
    end

    test "explicit override wins in both directions" do
      local_forced_basic = create_target(%{is_local: true, test_auth_mode: :basic})
      assert env_map(local_forced_basic, :system, @opts)["TEST_AUTH_MODE"] == "basic"

      remote_forced_ip = create_target(%{test_auth_mode: :ip})
      assert env_map(remote_forced_ip, :system, @opts)["TEST_AUTH_MODE"] == "ip"
    end

    test "none mode passes through for local and remote targets alike" do
      # A tunnel target is loopback but NOT the seeded local one; :none must
      # not be overridden by the is_local => ip default either way.
      remote = create_target(%{test_auth_mode: :none})
      assert env_map(remote, :system, @opts)["TEST_AUTH_MODE"] == "none"

      local = create_target(%{is_local: true, test_auth_mode: :none})
      assert env_map(local, :system, @opts)["TEST_AUTH_MODE"] == "none"
    end

    test "none mode reaches load runs too" do
      target = create_target(%{test_auth_mode: :none})
      assert env_map(target, :load, @opts)["TEST_AUTH_MODE"] == "none"
    end
  end

  describe "sanitized_port_env/1" do
    test "unsets the release-runtime vars and keeps the provided pairs" do
      env = TestWorker.sanitized_port_env([{"PROXY_HOST", "10.0.0.1"}])

      # erlexec exports these into the release BEAM's env; inherited by the
      # spawned runner script they make the bundle's elixir boot the
      # RELEASE's root ({'cannot get bootfile','/app/bin/start.boot'})
      for var <- [~c"ROOTDIR", ~c"BINDIR", ~c"EMU", ~c"RELEASE_ROOT", ~c"RELEASE_COOKIE"] do
        assert {var, false} in env
      end

      assert {~c"PROXY_HOST", ~c"10.0.0.1"} in env
      # unsets come first so a provided pair can never be clobbered
      index = fn entry -> Enum.find_index(env, &(&1 == entry)) end
      assert index.({~c"ROOTDIR", false}) < index.({~c"PROXY_HOST", ~c"10.0.0.1"})
    end

    test "pins the runner's stdio to UTF-8, last, on top of a run's own ERL_AFLAGS" do
      flag = ~c"-kernel standard_io_encoding unicode"

      assert {~c"ERL_AFLAGS", flags} = List.last(TestWorker.sanitized_port_env([]))
      assert :string.find(flags, flag) != :nomatch

      env = TestWorker.sanitized_port_env([{"ERL_AFLAGS", "+S 2"}])

      assert List.last(env) == {~c"ERL_AFLAGS", ~c"+S 2 " ++ flag}
      assert Enum.count(env, &match?({~c"ERL_AFLAGS", _}, &1)) == 1
    end
  end

  describe "target snapshot" do
    test "target_snapshot/1 captures the hosts actually used" do
      target = create_target(%{})
      snapshot = TestWorker.target_snapshot(target)

      assert snapshot == %{
               "name" => target.name,
               "proxy_host" => "203.0.113.7",
               "proxy_port" => 9999,
               "phoenix_scheme" => "https",
               "phoenix_host" => "staging.example.com",
               "phoenix_port" => 8443
             }
    end
  end
end
