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

  test "a host's pool is checked, its defaults filled in" do
    assert PluginHosts.problem(%{name: "x"}) == nil
    assert PluginHosts.pool(%{name: "x"}) == %{min: 1, max: 4, idle_minutes: 10, grow_at: 8}

    assert PluginHosts.pool(%{pool: %{max: 2}}) ==
             %{min: 1, max: 2, idle_minutes: 10, grow_at: 8}

    assert PluginHosts.problem(%{pool: %{min: 3, max: 3, idle_minutes: 1}}) == nil

    assert PluginHosts.problem(%{size: 2}) =~ "`size` is gone"
    assert PluginHosts.problem(%{pool: %{min: 0}}) == nil
    assert PluginHosts.problem(%{pool: %{min: -1}}) =~ "min -1"
    assert PluginHosts.problem(%{pool: %{min: 0, max: 0}}) =~ "max 0"
    assert PluginHosts.problem(%{pool: %{min: 3, max: 2}}) =~ "max 2"
    assert PluginHosts.problem(%{pool: %{max: 65}}) =~ "max 65"
    assert PluginHosts.problem(%{pool: %{idle_minutes: 0}}) =~ "idle_minutes 0"
    assert PluginHosts.problem(%{pool: %{grow_at: 0}}) =~ "grow_at 0"
    assert PluginHosts.problem(%{pool: %{grow_at: 1}}) == nil
    assert PluginHosts.problem(%{pool: %{workers: 2}}) =~ "[:workers]"
    assert PluginHosts.problem(%{pool: 2}) =~ "not a map"
    assert PluginHosts.problem(%{protocol: :carrier_pigeon}) =~ "protocol"
  end

  test "a pool refuses a min and max it cannot keep" do
    for {min, max} <- [{3, 2}, {0, 0}, {-1, 1}, {1, :many}] do
      assert {:error, {{%ArgumentError{message: message}, _stack}, _child}} =
               start_supervised(
                 {AlterneraProxy.PluginHosts.Pool,
                  name: "p", min: min, max: max, spec: %{log_path: "p.log"}}
               )

      assert message =~ "0 <= min <= max"
    end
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

  test "a pool is handed its idle time in milliseconds" do
    entry =
      Map.put(hd(PluginHosts.hosts(KindB)), :pool, %{
        min: 1,
        max: 3,
        idle_minutes: 2,
        grow_at: 5
      })

    {_pool, opts} = PluginHosts.pool_child(KindB, entry)
    assert {opts[:min], opts[:max], opts[:idle_ms], opts[:grow_at]} == {1, 3, 120_000, 5}

    {_pool, opts} = PluginHosts.pool_child(KindB, Map.delete(entry, :pool))
    assert {opts[:idle_ms], opts[:grow_at]} == {600_000, 8}
  end

  test "a pool refuses an idle time or grow_at that is not a positive integer" do
    for {key, value} <- [idle_ms: 0, grow_at: 0, grow_at: :many] do
      assert {:error, {{%ArgumentError{message: message}, _stack}, _child}} =
               start_supervised(
                 {AlterneraProxy.PluginHosts.Pool,
                  [name: "p", spec: %{log_path: "p.log"}] ++ [{key, value}]}
               )

      assert message =~ "#{key} #{inspect(value)}"
    end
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
