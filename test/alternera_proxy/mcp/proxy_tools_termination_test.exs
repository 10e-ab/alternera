defmodule AlterneraProxy.Mcp.ProxyToolsTerminationTest do
  @moduledoc """
  Feature 038 on the MCP `search_http_proxy_logs` tool: a `termination`
  argument (completed / client_aborted / upstream_aborted / proxy_refused /
  proxy_error / terminated — "completed" includes pre-feature rows) and the
  five fields on every result, omitted when NULL.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Mcp.ProxyTools
  alias AlterneraProxy.Proxy.HttpExchange
  alias Ash.Resource.Info, as: ResourceInfo

  setup do
    tenant = create_tenant()

    seed = fn attrs ->
      base = %{
        tenant_id: tenant.id,
        method: "GET",
        url: "https://api.example.com/#{System.unique_integer([:positive])}",
        status_code: 200,
        request_headers: %{"host" => "api.example.com"},
        response_headers: %{"content-type" => "text/plain"},
        response_time_us: 1_000,
        client_ip: "127.0.0.1",
        requested_at: DateTime.utc_now()
      }

      HttpExchange
      |> Ash.Changeset.for_create(:create, Map.merge(base, attrs))
      |> Ash.create!(authorize?: false, tenant: tenant.id)
    end

    seed.(%{url: "https://api.example.com/legacy"})
    seed.(%{url: "https://api.example.com/ok", termination: nil})

    seed.(%{
      url: "https://api.example.com/gone",
      status_code: nil,
      termination: :client_aborted,
      termination_phase: :awaiting_response_head,
      termination_reason: :inbound_closed,
      response_delivered_bytes: 0,
      response_advertised_bytes: 7_900_000
    })

    %{tenant: tenant}
  end

  # MCP API-key authentication resolves the actor to the real User the key
  # belongs to, with the key in its metadata (same as
  # proxy_tools_body_masking_test.exs).
  defp run(args, tenant) do
    actor = member_with_key(tenant, :tenant_admin)

    ProxyTools
    |> Ash.ActionInput.for_action(:search_http_proxy_logs, Map.put(args, :hours, 1),
      actor: actor,
      tenant: tenant.id
    )
    |> Ash.run_action()
  end

  defp urls(logs), do: logs |> Enum.map(& &1.url) |> Enum.sort()

  test "no termination argument returns everything", %{tenant: tenant} do
    assert {:ok, %{logs: logs}} = run(%{}, tenant)
    assert length(logs) == 3
  end

  test "termination: client_aborted returns the aborted row with its fields", %{tenant: tenant} do
    assert {:ok, %{logs: [log]}} = run(%{termination: "client_aborted"}, tenant)

    assert log.url == "https://api.example.com/gone"
    assert log.termination == "client_aborted"
    assert log.termination_phase == "awaiting_response_head"
    assert log.termination_reason == "inbound_closed"
    assert log.response_delivered_bytes == 0
    assert log.response_advertised_bytes == 7_900_000
    # Nothing was ever sent: no response block, no fabricated status.
    refute Map.has_key?(log, :response)
  end

  test "termination: completed includes the pre-feature row", %{tenant: tenant} do
    assert {:ok, %{logs: logs}} = run(%{termination: "completed"}, tenant)
    assert urls(logs) == ["https://api.example.com/legacy", "https://api.example.com/ok"]

    legacy = Enum.find(logs, &(&1.url == "https://api.example.com/legacy"))
    refute Map.has_key?(legacy, :termination)

    ok = Enum.find(logs, &(&1.url == "https://api.example.com/ok"))
    refute Map.has_key?(ok, :termination)
    refute Map.has_key?(ok, :termination_phase)
  end

  test "termination: terminated", %{tenant: tenant} do
    assert {:ok, %{logs: logs}} = run(%{termination: "terminated"}, tenant)
    assert urls(logs) == ["https://api.example.com/gone"]
  end

  # The argument description is what an assistant reads to pick a value; a
  # value the query builder does not know is logged and ignored, so the
  # filter silently returns everything. Every value the description offers
  # must narrow the three seeded rows, on both tools that take it.
  for action <- [:search_http_proxy_logs, :get_http_traffic_timeline] do
    test "every termination value #{action} describes narrows the results", %{tenant: tenant} do
      action = unquote(action)
      values = described_termination_values(action)

      assert "completed" in values
      refute "delivered" in values

      for value <- values do
        assert count(action, %{termination: value}, tenant) < 3,
               "termination: #{inspect(value)} did not narrow #{action}"
      end
    end
  end

  test "the timeline counts what the termination filter keeps", %{tenant: tenant} do
    assert count(:get_http_traffic_timeline, %{}, tenant) == 3
    assert count(:get_http_traffic_timeline, %{termination: "completed"}, tenant) == 2
    assert count(:get_http_traffic_timeline, %{termination: "terminated"}, tenant) == 1
  end

  defp described_termination_values(action) do
    %{description: description} =
      ProxyTools
      |> ResourceInfo.action(action)
      |> Map.fetch!(:arguments)
      |> Enum.find(&(&1.name == :termination))

    ~r/'([a-z_]+)'/
    |> Regex.scan(description, capture: :all_but_first)
    |> List.flatten()
  end

  defp count(:search_http_proxy_logs, args, tenant) do
    {:ok, %{logs: logs}} = run(args, tenant)
    length(logs)
  end

  defp count(:get_http_traffic_timeline, args, tenant) do
    actor = member_with_key(tenant, :tenant_admin)

    {:ok, %{total: total}} =
      ProxyTools
      |> Ash.ActionInput.for_action(:get_http_traffic_timeline, Map.put(args, :hours, 1),
        actor: actor,
        tenant: tenant.id
      )
      |> Ash.run_action()

    total
  end
end
