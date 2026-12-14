# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
Alternera.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule Alternera.SystemTest.SystemRegistryTest do
  @moduledoc """
  End-to-end test of the system registry (spec 070, `Alternera.Landscape`)
  against a live proxy, driven through its MCP tools as the user's agent
  would drive it.

  The unit tests give the matcher and the traffic split rows they built;
  this one sends real requests through the forward door and reads back what
  the proxy recorded:

    1. traffic to two upstream hosts is recorded, and both hosts are listed
       as unassigned for the tenant;
    2. a system with the endpoint `*.system-registry.localhost` takes both
       hosts' traffic, and they leave the unassigned list;
    3. a second system with the exact endpoint
       `billing.system-registry.localhost` takes that host from the first
       (an exact host wins over a suffix), including a connection opened
       after it was created, and its recorded calls are counted for it;
    4. deleting the first system returns its remaining host to the
       unassigned list while the second keeps its own, and deleting the
       second returns that one too.

  ## What it waits on

  The figures come from `Proxy.HostTrafficSummary`: a connection is in the
  window while it is alive or closed inside it, and an outbound connection
  writes its bytes only when it closes. The upstream connections stay in
  the proxy's pool after the request, so the test waits for each host's
  connection COUNT to grow and never asserts on bytes, which may still be
  zero while the pooled connection is open.

  The host names are fixed (the allowlist names hosts exactly), so earlier
  runs' traffic to them is still in the window. Each wait for new traffic
  therefore needs this run's upstream port among the host's rows AND the
  host's connection count above what it was before the request: the port
  alone is not enough, since the OS may hand out an earlier run's port
  again. Every request goes to an upstream the proxy has not dialled
  before (a new TestServer instance after the first two), so each one
  opens a new connection.

  ## Prerequisites

  The two host names resolve to 127.0.0.1 (`*.localhost`), and the SSRF
  guard refuses a loopback dial unless the name is on the allowlist for the
  forward door. `config/dev.exs` lists both; a server started with its own
  `SSRF_CONNECT_ALLOWLIST` (a release target, a container) needs

      api.system-registry.localhost@forward,billing.system-registry.localhost@forward

  among its entries. Before the tests run, one request to each name asks
  the proxy; when the guard refuses one, the test is skipped with that
  instruction rather than failed, since the target is not misbehaving.

  No other system of the tenant may claim the two hosts; the test checks
  that first and names the system that does. Its own systems have the keys
  in `@keys` and the names in `@names`; they are removed in `on_exit`, and
  leftovers of an interrupted run before the test starts. A system with one
  of those keys and another name is not the test's, and the test stops
  rather than delete it.

  Run with: ./system_test/run_system_test.sh system_test/system_registry_test.exs
  """

  use ExUnit.Case, async: false

  @moduletag :system_test

  alias Alternera.SystemTest.SystemTestHelper

  @phoenix_port String.to_integer(System.get_env("PHOENIX_PORT", "4000"))
  @base_url "http://localhost:#{@phoenix_port}"

  @domain "system-registry.localhost"
  @api_host "api.#{@domain}"
  @billing_host "billing.#{@domain}"
  @hosts [@api_host, @billing_host]
  @allowlist_entries Enum.map_join(@hosts, ",", &"#{&1}@forward")

  @domain_key "system-test-registry-domain"
  @billing_key "system-test-registry-billing"
  @keys [@domain_key, @billing_key]
  @names %{
    @domain_key => "System test registry domain",
    @billing_key => "System test registry billing"
  }

  # The traffic read is one pass over the tenant's connection rows; the
  # recorder writes a new connection's row shortly after it opens.
  @wait_ms 15_000
  @poll_ms 250

  # Asked once, before the tests: port 9 has no listener, so an allowed name
  # is dialled and refused by the host, while a name off the allowlist is
  # refused by the guard before any dial.
  # A proxy that cannot be reached is left to `setup_all` to report.
  @ssrf_refused (try do
                   for host <- @hosts,
                       {response, _test_id} =
                         SystemTestHelper.make_proxy_request(to: "http://#{host}:9/"),
                       is_binary(response.body) and
                         response.body =~ "blocked by SSRF protection",
                       do: host
                 rescue
                   _unreachable -> []
                 end)

  if @ssrf_refused != [] do
    @moduletag skip:
                 "the proxy's SSRF guard refuses #{Enum.join(@ssrf_refused, " and ")}; " <>
                   "start it with these entries in SSRF_CONNECT_ALLOWLIST: #{@allowlist_entries}"
  end

  setup_all do
    {_proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()

    unless phoenix_running do
      raise "Phoenix server must be running on port #{@phoenix_port}"
    end

    :ok
  end

  setup do
    api_key = SystemTestHelper.get_system_test_api_key()
    delete_own_systems!(api_key)
    on_exit(fn -> delete_own_systems!(api_key) end)
    refute_foreign_claims!(api_key)

    {:ok, upstream} = TestServer.start()
    %{api_key: api_key, upstream: upstream}
  end

  test "traffic moves between the unassigned hosts and the systems that claim it",
       %{api_key: api_key, upstream: upstream} do
    port = port_of(upstream)

    # 1. Real traffic to both hosts, listed as unassigned.
    before = unassigned_hosts(api_key)
    send_through_proxy!(upstream, @api_host, "/system-registry/api")
    send_through_proxy!(upstream, @billing_host, "/system-registry/billing")

    unassigned =
      wait_until("both hosts unassigned with a new connection on port #{port}", fn ->
        hosts = unassigned_hosts(api_key)
        if Enum.all?(@hosts, &new_connection?(hosts[&1], before[&1], port)), do: hosts
      end)

    for host <- @hosts do
      assert "http1" in unassigned[host]["protocols"], "#{host}: #{inspect(unassigned[host])}"
    end

    # 2. A suffix endpoint claims both hosts.
    domain_system = create_system!(@domain_key, ["*.#{@domain}"], api_key)
    assert [%{"host_pattern" => "*." <> @domain}] = domain_system["endpoints"]

    assert_hosts(@domain_key, @hosts, port, api_key)
    refute_unassigned(@hosts, api_key)

    traffic = system_traffic(@domain_key, api_key)
    assert traffic["total"]["hosts"] == 2

    assert traffic["total"]["connections"] ==
             Enum.sum(Enum.map(traffic["hosts"], & &1["connections"]))

    assert traffic["total"]["connections"] >= 2

    # 3. An exact endpoint in another system wins over the suffix.
    billing_system = create_system!(@billing_key, [@billing_host], api_key)
    assert [%{"host_pattern" => @billing_host}] = billing_system["endpoints"]

    assert_hosts(@billing_key, [@billing_host], port, api_key)
    assert_hosts(@domain_key, [@api_host], port, api_key)
    refute_unassigned(@hosts, api_key)

    # A connection opened now, to an upstream on a port the proxy has not
    # dialled, is counted for the exact endpoint and not for the suffix.
    {:ok, second} = TestServer.start()
    second_port = port_of(second)
    billing_before = host_row(system_traffic(@billing_key, api_key), @billing_host)
    send_through_proxy!(second, @billing_host, "/system-registry/billing")

    wait_until("#{@billing_key} to count a new connection on port #{second_port}", fn ->
      row = host_row(system_traffic(@billing_key, api_key), @billing_host)
      if new_connection?(row, billing_before, second_port), do: row
    end)

    domain_traffic = system_traffic(@domain_key, api_key)
    assert Enum.map(domain_traffic["hosts"], & &1["host"]) == [@api_host]

    # The recorded calls (`Landscape.Calls`, the page's "Last 7 days")
    # count the billing request for the system that now holds its host.
    wait_until("#{@billing_key} to count a recorded call", fn ->
      calls = mcp!("get_system", %{system: @billing_key}, api_key)["calls_7_days"]
      if calls["calls"] >= 1, do: calls
    end)

    # 4. Deleting the suffix system returns only its own host.
    assert %{"deleted" => true, "key" => @domain_key} =
             mcp!("delete_system", %{system: @domain_key}, api_key)

    hosts = unassigned_hosts(api_key)
    assert Map.has_key?(hosts, @api_host), "#{@api_host} not unassigned after the delete"
    refute Map.has_key?(hosts, @billing_host), "#{@billing_host} left #{@billing_key}"
    assert_hosts(@billing_key, [@billing_host], port, api_key)

    assert %{"deleted" => true} = mcp!("delete_system", %{system: @billing_key}, api_key)

    hosts = unassigned_hosts(api_key)
    assert Map.has_key?(hosts, @api_host)
    assert Map.has_key?(hosts, @billing_host), "#{@billing_host} not unassigned after the delete"

    systems = mcp!("list_systems", %{}, api_key)["systems"]
    assert Enum.filter(systems, &(&1["key"] in @keys)) == []
  end

  # --- Traffic ---------------------------------------------------------------

  defp port_of(upstream), do: URI.parse(TestServer.url(upstream, "/")).port

  # A TestServer route answers one request, so each request adds its own.
  defp send_through_proxy!(upstream, host, path) do
    TestServer.add(upstream, path, via: :get, to: &Plug.Conn.send_resp(&1, 200, "OK"))
    port = port_of(upstream)

    {response, _test_id} =
      SystemTestHelper.make_proxy_request(to: "http://#{host}:#{port}#{path}")

    assert response.status == 200,
           "A request to #{host}:#{port} through the proxy answered " <>
             "#{response.status}: #{inspect(response.body)}"
  end

  # A host row (from the unassigned list or a system's traffic) that has
  # `port` among its ports and more connections than `before`, the same
  # host's row before the request (nil when it had none).
  defp new_connection?(nil, _before, _port), do: false

  defp new_connection?(row, before, port),
    do: port in row["ports"] and row["connections"] > ((before && before["connections"]) || 0)

  # --- Registry, through MCP -------------------------------------------------

  defp unassigned_hosts(api_key) do
    mcp!("list_unassigned_hosts", %{days: 1}, api_key)["hosts"]
    |> Map.new(&{&1["host"], &1})
  end

  defp system_traffic(key, api_key),
    do: mcp!("get_system_traffic", %{system: key, days: 1}, api_key)

  defp host_row(traffic, host), do: Enum.find(traffic["hosts"], &(&1["host"] == host))

  defp create_system!(key, endpoints, api_key) do
    system =
      mcp!("create_system", %{name: @names[key], key: key, endpoints: endpoints}, api_key)

    assert system["key"] == key
    system
  end

  # The read is fresh on every call; waiting covers the recorder's write of
  # a just-opened connection. `port` is this run's first upstream port.
  defp assert_hosts(key, expected, port, api_key) do
    wait_until("#{key} to hold exactly #{inspect(expected)} on port #{port}", fn ->
      hosts = system_traffic(key, api_key)["hosts"]
      names = hosts |> Enum.map(& &1["host"]) |> Enum.sort()

      if names == Enum.sort(expected) and
           Enum.all?(hosts, &(&1["connections"] >= 1 and port in &1["ports"])),
         do: hosts
    end)
  end

  defp refute_unassigned(hosts, api_key) do
    listed = unassigned_hosts(api_key)

    for host <- hosts do
      refute Map.has_key?(listed, host), "#{host} is still unassigned: #{inspect(listed[host])}"
    end
  end

  # Another system claiming the hosts would keep them off the unassigned
  # list and out of the test's systems; name it instead of timing out.
  defp refute_foreign_claims!(api_key) do
    claims =
      for system <- mcp!("list_systems", %{}, api_key)["systems"],
          system["key"] not in @keys,
          endpoint <- system["endpoints"],
          host <- @hosts,
          claims?(endpoint["host_pattern"], host),
          do: "#{system["key"]} (#{endpoint["host_pattern"]}) claims #{host}"

    if claims != [] do
      flunk("""
      Other systems of the tenant claim the test's hosts, so the test cannot \
      tell where their traffic goes. Remove or change them:

        #{Enum.join(claims, "\n  ")}
      """)
    end
  end

  # An endpoint is an exact host or `*.domain`, with an optional `:port`;
  # any port of it can claim the test's upstream.
  defp claims?(pattern, host) do
    case pattern |> String.downcase() |> String.split(":") |> hd() do
      "*." <> domain -> String.ends_with?(host, "." <> domain)
      exact -> exact == host
    end
  end

  defp delete_own_systems!(api_key) do
    for key <- @keys do
      case mcp_call("get_system", %{system: key}, api_key) do
        {:ok, %{"name" => name}} ->
          unless name == @names[key] do
            flunk(
              "System #{key} is named #{inspect(name)}, not #{inspect(@names[key])}: " <>
                "it is not this test's, so it is left alone. Change its key to run the test."
            )
          end

          mcp!("delete_system", %{system: key}, api_key)

        {:error, message} ->
          unless message =~ "System not found",
            do: flunk("Could not look up #{key} to remove it: #{message}")
      end
    end
  end

  defp mcp!(tool, arguments, api_key) do
    case mcp_call(tool, arguments, api_key) do
      {:ok, data} -> data
      {:error, message} -> flunk("#{tool} #{inspect(arguments)} failed: #{message}")
    end
  end

  defp mcp_call(tool, arguments, api_key) do
    response =
      Req.post!("#{@base_url}/mcp",
        json: %{
          jsonrpc: "2.0",
          id: System.unique_integer([:positive]),
          method: "tools/call",
          params: %{name: tool, arguments: %{input: arguments}}
        },
        headers: [{"authorization", "Bearer #{api_key}"}],
        retry: false
      )

    with 200 <- response.status,
         %{"content" => [%{"text" => text} | _]} = result <- response.body["result"] do
      if result["isError"], do: {:error, text}, else: {:ok, Jason.decode!(text)}
    else
      _other -> {:error, "HTTP #{response.status}: #{inspect(response.body)}"}
    end
  end

  defp wait_until(what, fun, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + @wait_ms

    case fun.() do
      nil ->
        if System.monotonic_time(:millisecond) > deadline do
          flunk("Timed out after #{@wait_ms} ms waiting for #{what}")
        else
          Process.sleep(@poll_ms)
          wait_until(what, fun, deadline)
        end

      result ->
        result
    end
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
