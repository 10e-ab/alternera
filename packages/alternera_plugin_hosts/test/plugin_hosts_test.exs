defmodule AlterneraProxy.PluginHostsTest do
  @moduledoc """
  Two kinds of plugin host keep their hosts apart: their own configuration,
  registries, supervisor and suffix, so each may have a host of the same
  name (`cd packages/alternera_plugin_hosts && mix test`). The hosts
  themselves run in the Camel package's tests, against a built Camel host.
  """
  use ExUnit.Case, async: false

  alias AlterneraProxy.PluginHosts
  alias AlterneraProxy.PluginHosts.Endpoint

  defmodule KindA do
    @moduledoc false
    def hosts_app, do: :plugin_hosts_test_a
    def host_label, do: "A"
    def upstream_suffix, do: ".a.internal"
    def host_spec(entry), do: %{executable: "/bin/false", args: [], log_path: entry.log}
  end

  defmodule KindB do
    @moduledoc false
    def hosts_app, do: :plugin_hosts_test_b
    def host_label, do: "B"
    def upstream_suffix, do: ".b.internal"
    def host_spec(entry), do: %{executable: "/bin/false", args: [], log_path: entry.log}
  end

  setup do
    Application.put_env(:plugin_hosts_test_a, :hosts, [
      %{name: "erp", tenants: :all, log: "a.log"},
      %{name: "bad", protocol: :carrier_pigeon, tenants: :all, log: "a.log"}
    ])

    Application.put_env(:plugin_hosts_test_b, :hosts, [
      %{name: "erp", protocol: :https2, tenants: ["t1"], log: "b.log"}
    ])

    on_exit(fn ->
      Application.delete_env(:plugin_hosts_test_a, :hosts)
      Application.delete_env(:plugin_hosts_test_b, :hosts)
    end)
  end

  test "each kind reads its own hosts and leaves out a protocol it cannot start" do
    assert [%{name: "erp"}] = PluginHosts.hosts(KindA)
    assert [%{name: "bad"}] = PluginHosts.invalid_hosts(KindA)
    assert PluginHosts.protocol(KindA, "erp") == :frames
    assert PluginHosts.protocol(KindB, "erp") == :https2
    refute PluginHosts.http?(KindA, "erp")
    assert PluginHosts.http?(KindB, "erp")
  end

  test "tenants are each kind's own" do
    assert PluginHosts.allowed?(KindA, "erp", "t2")
    refute PluginHosts.allowed?(KindB, "erp", "t2")
    assert PluginHosts.names_for(KindB, "t1") == ["erp"]
    assert PluginHosts.names_for(KindB, "t2") == []
  end

  test "a host's name in a call's URL carries its kind's suffix" do
    assert Endpoint.host_name(KindA, "erp") == "erp.a.internal"
    assert Endpoint.url(KindB, "erp", 4100, "quote", "https") ==
             "https://erp.b.internal:4100/ops/quote"

    assert {:error, :not_listening} = Endpoint.dial(KindA, "erp.b.internal", 4100)
  end

  test "the pool of a TLS host is told the name its certificate is for" do
    {_pool, opts} = PluginHosts.pool_child(KindB, hd(PluginHosts.hosts(KindB)))
    assert opts[:spec].tls_host == "erp.b.internal"
    assert opts[:registry] == PluginHosts.pool_registry(KindB)
  end

  test "each kind has its own supervisor and registries" do
    Application.put_env(:plugin_hosts_test_a, :hosts, [])
    Application.put_env(:plugin_hosts_test_b, :hosts, [])
    start_supervised!({PluginHosts.Supervisor, kind: KindA})
    start_supervised!({PluginHosts.Supervisor, kind: KindB})

    assert Process.whereis(PluginHosts.registry(KindA))
    assert Process.whereis(PluginHosts.registry(KindB))
    assert {:error, :not_found} = PluginHosts.catalogue(KindA, "erp")
  end
end
