defmodule AlterneraProxy.PluginHostsTest do
  @moduledoc """
  Two kinds of plugin host keep their hosts apart: their own configuration,
  registries, supervisor and suffix, so each may have a host of the same
  name; and within a kind, host names are per tenant (`cd packages/alternera_plugin_hosts && mix test`). The hosts
  themselves run in the Camel package's tests, against a built Camel host.
  """
  use ExUnit.Case, async: false

  alias AlterneraProxy.PluginHosts
  alias AlterneraProxy.PluginHosts.Endpoint
  alias AlterneraProxy.PluginHosts.Starter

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
      %{name: "erp", tenant: "t2", pool: %{min: 0}, log: "a.log"},
      %{name: "bad", protocol: :carrier_pigeon, tenant: "t2", log: "a.log"},
      %{name: "old", tenants: :all, log: "a.log"},
      # Another tenant's host of the same name: a host of its own.
      %{name: "erp", protocol: :msgpack, tenant: "t3", pool: %{min: 0}, log: "a3.log"},
      # The same tenant's name again: a mistake, refused.
      %{name: "erp", protocol: :http1, tenant: "t2", pool: %{min: 0}, log: "a.log"}
    ])

    Application.put_env(:plugin_hosts_test_b, :hosts, [
      %{name: "erp", protocol: :https2, tenant: "t1", pool: %{min: 0}, log: "b.log"}
    ])

    on_exit(fn ->
      Application.delete_env(:plugin_hosts_test_a, :hosts)
      Application.delete_env(:plugin_hosts_test_b, :hosts)
    end)
  end

  test "each kind reads its own hosts and leaves out a protocol it cannot start" do
    assert [%{name: "erp", tenant: "t2"}, %{name: "erp", tenant: "t3"}] =
             PluginHosts.hosts(KindA)

    assert [{%{name: "bad"}, _}, {%{name: "old"}, _}, {%{name: "erp"}, again}] =
             PluginHosts.invalid_hosts(KindA)

    assert again == ~s(an earlier entry is host "erp" of tenant "t2" already)
    start_hosts()

    assert PluginHosts.protocol(KindA, "erp", "t2") == :frames
    assert PluginHosts.protocol(KindB, "erp", "t1") == :https2
    refute PluginHosts.http?(KindA, "erp", "t2")
    assert PluginHosts.http?(KindB, "erp", "t1")
    assert PluginHosts.protocol(KindB, "erp", "t2") == nil, "not t2's host"
    assert PluginHosts.protocol(KindA, "erp", "t3") == :msgpack, "t3's own erp"
  end

  test "a host belongs to one tenant, named by its slug" do
    assert PluginHosts.problem(%{name: "x", tenant: "acme-2"}) == nil
    assert PluginHosts.problem(%{name: "x"}) =~ "`tenant` nil is not a tenant's slug"
    assert PluginHosts.problem(%{name: "x", tenant: "Acme"}) =~ "not a tenant's slug"
    assert PluginHosts.problem(%{name: "x", tenant: :acme}) =~ "not a tenant's slug"
    assert PluginHosts.problem(%{name: "x", tenants: :all, tenant: "acme"}) =~ "`tenants` is gone"
  end

  test "a host's name is one a step can name" do
    assert PluginHosts.problem(%{name: "erp.v2_b-1", tenant: "t"}) == nil
    assert PluginHosts.problem(%{tenant: "t"}) =~ "`name` nil is not a host's name"
    assert PluginHosts.problem(%{name: "ERP", tenant: "t"}) =~ ~s(`name` "ERP" is not)
    assert PluginHosts.problem(%{name: "-erp", tenant: "t"}) =~ "is not a host's name"
    assert PluginHosts.problem(%{name: :erp, tenant: "t"}) =~ "is not a host's name"
  end

  test "a host's pool is checked, its defaults filled in" do
    entry = %{name: "x", tenant: "t"}
    assert PluginHosts.problem(entry) == nil
    assert PluginHosts.pool(%{name: "x"}) == %{min: 1, max: 4, idle_minutes: 10, grow_at: 8}

    assert PluginHosts.pool(%{pool: %{max: 2}}) ==
             %{min: 1, max: 2, idle_minutes: 10, grow_at: 8}

    assert PluginHosts.problem(%{name: "x", tenant: "t", pool: %{min: 3, max: 3, idle_minutes: 1}}) == nil

    assert PluginHosts.problem(%{name: "x", tenant: "t", size: 2}) =~ "`size` is gone"
    assert PluginHosts.problem(%{name: "x", tenant: "t", pool: %{min: 0}}) == nil
    assert PluginHosts.problem(%{name: "x", tenant: "t", pool: %{min: -1}}) =~ "min -1"
    assert PluginHosts.problem(%{name: "x", tenant: "t", pool: %{min: 0, max: 0}}) =~ "max 0"
    assert PluginHosts.problem(%{name: "x", tenant: "t", pool: %{min: 3, max: 2}}) =~ "max 2"
    assert PluginHosts.problem(%{name: "x", tenant: "t", pool: %{max: 65}}) =~ "max 65"
    assert PluginHosts.problem(%{name: "x", tenant: "t", pool: %{idle_minutes: 0}}) =~ "idle_minutes 0"
    assert PluginHosts.problem(%{name: "x", tenant: "t", pool: %{grow_at: 0}}) =~ "grow_at 0"
    assert PluginHosts.problem(%{name: "x", tenant: "t", pool: %{grow_at: 1}}) == nil
    assert PluginHosts.problem(%{name: "x", tenant: "t", pool: %{workers: 2}}) =~ "[:workers]"
    assert PluginHosts.problem(%{name: "x", tenant: "t", pool: 2}) =~ "not a map"
    assert PluginHosts.problem(%{name: "x", tenant: "t", protocol: :carrier_pigeon}) =~ "protocol"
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

  test "a host belongs to its own tenant, in each kind" do
    start_hosts()

    assert PluginHosts.here?(KindA, "erp", "t2")
    assert PluginHosts.here?(KindA, "erp", "t3")
    refute PluginHosts.here?(KindA, "erp", "t1")
    assert PluginHosts.allowed?(KindA, "erp", "t2")
    refute PluginHosts.allowed?(KindA, "erp", nil)
    refute PluginHosts.allowed?(KindB, "erp", "t2")
    assert PluginHosts.names_for(KindA, "t3") == ["erp"]
    assert PluginHosts.names_for(KindB, "t1") == ["erp"]
    assert PluginHosts.names_for(KindB, "t2") == []

    assert %{tenant_id: "t1", tenant: "t1", protocol: :https2, remote?: true} =
             PluginHosts.shared_entry(KindB, PluginHosts.key("t1", "erp"))

    assert %{tenant_id: "t3", protocol: :msgpack} =
             PluginHosts.shared_entry(KindA, PluginHosts.key("t3", "erp"))

    assert PluginHosts.shared_entry(KindB, PluginHosts.key("t2", "erp")) == nil
    refute PluginHosts.here?(KindA, "old", "t2")
  end

  test "a host's name in a call's URL carries its tenant and its kind's suffix" do
    assert Endpoint.host_name(KindA, "t2", "erp") == "erp.t2.a.internal"

    assert Endpoint.url(KindB, "t1", "erp", 4100, "quote", "https") ==
             "https://erp.t1.b.internal:4100/ops/quote"

    assert {:error, :not_listening} = Endpoint.dial(KindA, "erp.t1.b.internal", 4100)
  end

  test "the pool of a TLS host is told the name its certificate is for" do
    {_pool, opts} = PluginHosts.pool_child(KindB, hd(PluginHosts.hosts(KindB)), "t1")
    assert opts[:spec].tls_host == "erp.t1.b.internal"
    assert opts[:name] == PluginHosts.key("t1", "erp")
    assert opts[:label] == "erp (t1)"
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

    {_pool, opts} = PluginHosts.pool_child(KindB, entry, "t1")
    assert {opts[:min], opts[:max], opts[:idle_ms], opts[:grow_at]} == {1, 3, 120_000, 5}

    {_pool, opts} = PluginHosts.pool_child(KindB, Map.delete(entry, :pool), "t1")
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
    assert {:error, :not_found} = PluginHosts.catalogue(KindA, "erp", "t2")
  end

  # Both kinds' supervisors, their pools started once their slugs are
  # looked up (in a process of the Starter's own).
  defp start_hosts do
    start_supervised!({PluginHosts.Supervisor, kind: KindA})
    start_supervised!({PluginHosts.Supervisor, kind: KindB})
    assert wait_until(fn -> Starter.waiting(KindA) == [] and Starter.waiting(KindB) == [] end)
  end

  defp wait_until(fun, tries \\ 200) do
    cond do
      fun.() ->
        true

      tries == 0 ->
        false

      true ->
        Process.sleep(10)
        wait_until(fun, tries - 1)
    end
  end
end
