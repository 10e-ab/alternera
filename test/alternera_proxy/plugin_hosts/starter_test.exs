defmodule AlterneraProxy.PluginHosts.StarterTest do
  @moduledoc """
  Every plugin host belongs to the tenant its entry names by slug
  (`PluginHosts.Starter`): the pool starts once the slug names a tenant,
  with that tenant's id, and a slug no tenant has yet is looked up again
  until one does. Against the proxy's own lookup
  (`Plugins.PluginHost.tenant_id_for_slug/1`), on a kind whose hosts run
  nothing (`min: 0`).

  async: false — the hosts are configured through the application env, and
  the Starter reads the database from its own process.
  """
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers, only: [create_tenant: 0, create_tenant: 1]
  import AlterneraProxy.LogLevelHelpers, only: [raise_module_level: 2]
  import ExUnit.CaptureLog

  alias AlterneraProxy.CamelHostRun
  alias AlterneraProxy.PluginHosts
  alias AlterneraProxy.PluginHosts.Starter
  alias AlterneraProxy.Plugins.PluginHost

  defmodule Kind do
    @moduledoc false
    def hosts_app, do: :plugin_hosts_starter_test
    def host_label, do: "Starter test"
    def upstream_suffix, do: ".starter-test.internal"
    def host_spec(_entry), do: %{executable: "/bin/false", args: [], log_path: "starter.log"}
  end

  setup do
    on_exit(fn -> Application.delete_env(:plugin_hosts_starter_test, :hosts) end)
    # The test environment logs nothing; these tests read the warnings.
    raise_module_level(Starter, :warning)
    raise_module_level(PluginHosts.Supervisor, :warning)
  end

  defp configure(entries) do
    entries = Enum.map(entries, &Map.put(&1, :pool, %{min: 0, max: 1}))
    Application.put_env(:plugin_hosts_starter_test, :hosts, entries)
  end

  defp wait_until(fun, deadline \\ System.monotonic_time(:millisecond) + 5_000) do
    cond do
      fun.() ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        Process.sleep(25)
        wait_until(fun, deadline)
    end
  end

  # What the Starter last heard for an entry still waiting.
  defp last_answer(id) do
    case :sys.get_state(Module.concat(Kind, HostStarter)) do
      %{waiting: %{^id => %{last: last}}} -> last
      _state -> nil
    end
  end

  test "the proxy looks a tenant up by its slug, and a disabled one is no answer" do
    tenant = create_tenant(%{slug: "starter-lookup"})
    create_tenant(%{slug: "starter-disabled", disabled: true})
    assert PluginHost.tenant_id_for_slug("starter-lookup") == {:ok, tenant.id}
    assert PluginHost.tenant_id_for_slug("starter-nobody") == {:error, :not_found}
    assert PluginHost.tenant_id_for_slug("starter-disabled") == {:error, :disabled}
  end

  test "a disabled tenant's host starts once the tenant is enabled" do
    tenant = create_tenant(%{slug: "starter-off", disabled: true})
    configure([%{name: "erp", tenant: "starter-off"}])
    start_supervised!({PluginHosts.Supervisor, kind: Kind})

    assert wait_until(fn -> last_answer({"starter-off", "erp"}) == :disabled end)
    assert Starter.waiting(Kind) == [{"starter-off", "erp"}]
    refute PluginHosts.here?(Kind, "erp", tenant.id)

    tenant
    |> Ash.Changeset.for_update(:update, %{disabled: false})
    |> Ash.update!(authorize?: false)

    assert wait_until(fn -> PluginHosts.here?(Kind, "erp", tenant.id) end),
           "not started: #{inspect(Starter.waiting(Kind))}"
  end

  test "a host starts as its tenant's, and only that tenant may call it" do
    tenant = create_tenant(%{slug: "starter-owner"})
    other = create_tenant()
    configure([%{name: "erp", tenant: "starter-owner"}])

    start_supervised!({PluginHosts.Supervisor, kind: Kind})

    assert wait_until(fn -> Starter.waiting(Kind) == [] end)
    assert CamelHostRun.key(Kind, "erp") == PluginHosts.key(tenant.id, "erp")
    assert PluginHosts.allowed?(Kind, "erp", tenant.id)
    refute PluginHosts.allowed?(Kind, "erp", other.id)
    assert PluginHosts.names_for(Kind, other.id) == []
  end

  test "a host whose slug names no tenant waits for one, then starts" do
    configure([%{name: "erp", tenant: "starter-later"}])

    log =
      capture_log(fn ->
        start_supervised!({PluginHosts.Supervisor, kind: Kind})
        assert Starter.waiting(Kind) == [{"starter-later", "erp"}]
        assert wait_until(fn -> last_answer({"starter-later", "erp"}) == :not_found end)
      end)

    assert log =~ ~s(no tenant has the slug "starter-later")
    assert CamelHostRun.key(Kind, "erp") == nil

    tenant = create_tenant(%{slug: "starter-later"})

    assert wait_until(fn -> PluginHosts.here?(Kind, "erp", tenant.id) end),
           "not started: #{inspect(Starter.waiting(Kind))}"

    assert PluginHosts.allowed?(Kind, "erp", tenant.id)
  end

  test "an entry with the tenants list of before is no host at all" do
    configure([%{name: "old", tenants: :all}, %{name: "none"}])

    log = capture_log(fn -> start_supervised!({PluginHosts.Supervisor, kind: Kind}) end)

    assert log =~ "plugin host old not started: `tenants` is gone"
    assert log =~ "plugin host none not started: `tenant` nil is not a tenant's slug"
    assert Starter.waiting(Kind) == []
    assert CamelHostRun.key(Kind, "old") == nil
  end
end
