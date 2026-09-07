defmodule Mix.Tasks.Docs.SeedDemoTest do
  @moduledoc """
  The demo data behind the user-guide screenshots
  (`specs/039-user-guide-full/data-model.md` § Demo seed). The Mix task is a
  thin wrapper: the refusal lives in the task, the rows in
  `ReactiveProxy.DocsDemoSeed`, which runs here inside the sandbox.
  """
  use ReactiveProxy.DataCase, async: false

  import ExUnit.CaptureIO

  require Ash.Query

  alias Mix.Tasks.Docs.SeedDemo
  alias ReactiveProxy.DocsDemoSeed
  alias ReactiveProxy.Repo

  test "the task refuses a database whose name does not contain docs" do
    assert Repo.config()[:database] =~ "test"

    assert_raise Mix.Error, ~r/docs/, fn ->
      capture_io(fn -> SeedDemo.run([]) end)
    end
  end

  test "--help prints usage" do
    assert capture_io(fn -> SeedDemo.run(["--help"]) end) =~ "mix docs.seed_demo"
  end

  test "creates the documented rows once and is idempotent" do
    assert {:ok, first} = DocsDemoSeed.run()
    assert {:ok, second} = DocsDemoSeed.run()
    assert first == second

    assert %{
             tenant: "Acme",
             users: 2,
             proxy_users: 3,
             exchanges: 40,
             websocket_sessions: 1,
             websocket_messages: 12,
             rules: 3,
             tests: 2,
             test_executions: 6,
             staleness_findings: 1,
             observatory_runs: 4
           } = first

    tenant =
      ReactiveProxy.Accounts.Tenant
      |> Ash.Query.filter(name == "Acme")
      |> Ash.read_one!(authorize?: false)

    assert tenant

    count = fn resource ->
      resource
      |> Ash.Query.filter(tenant_id == ^tenant.id)
      |> Ash.count!(authorize?: false, tenant: tenant.id)
    end

    assert count.(ReactiveProxy.Proxy.HttpExchange) == 40
    assert count.(ReactiveProxy.Accounts.ProxyUser) == 3
    assert count.(ReactiveProxy.RoutingRules.RoutingRule) == 3
    assert count.(ReactiveProxy.Testing.Test) == 2
    assert count.(ReactiveProxy.Testing.TestExecution) == 6
    assert count.(ReactiveProxy.Proxy.WebSocketSession) == 1
    assert count.(ReactiveProxy.Proxy.WebSocketMessage) == 12
    assert count.(ReactiveProxy.Testing.TestUpdateCandidate) == 1

    assert Ash.count!(ReactiveProxy.Observatory.TestRun, authorize?: false) >= 4

    # Traffic reads must be time-bounded (RequireTimeRange); this is a test
    # assertion over a 40-row seed, so it opts out explicitly.
    exchanges =
      ReactiveProxy.Proxy.HttpExchange
      |> Ash.Query.filter(tenant_id == ^tenant.id)
      |> Ash.Query.put_context(:unbounded_traffic_scan, "docs seed test assertion")
      |> Ash.read!(authorize?: false, tenant: tenant.id)

    assert Enum.all?(exchanges, &(&1.url =~ ~r"^https://(api|shop)\.example\.com/"))

    assert Enum.min_by(exchanges, & &1.requested_at, DateTime).requested_at ==
             ~U[2026-03-01 10:00:00.000000Z]

    for email <- ["docs-admin@example.com", "viewer@example.com"] do
      user =
        ReactiveProxy.Accounts.User
        |> Ash.Query.filter(email == ^email)
        |> Ash.read_one!(authorize?: false)

      assert user, email
    end

    credentials = DocsDemoSeed.credentials()
    assert credentials.email == "docs-admin@example.com"
    assert is_binary(credentials.password)
  end
end
