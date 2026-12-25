defmodule Alternera.CallCountsTest do
  @moduledoc """
  The live call counts (`Alternera.CallCounts`): a finished call is
  counted on the system its host belongs to, or on its host when no system
  has it, with its answer and its time; an own rule's calls are counted
  apart; a finished minute is written to `alert_call_minutes`.
  """

  use Alternera.DataCase, async: true

  alias Alternera.Alerts.{Live, Settings}
  alias Alternera.CallCounts
  alias Alternera.Landscape.{Matcher, Systems}
  alias Alternera.Proxy.Streaming.Recording
  alias Alternera.TenantDeletionFixtures
  alias Alternera.TestHelpers
  alias Alternera.Testing.Environment

  setup do
    tenant = TestHelpers.create_tenant()
    admin = TestHelpers.create_user(%{})
    TestHelpers.create_membership(admin, tenant, "tenant_admin")
    admin = %{admin | current_tenant_id: tenant.id}

    {:ok, erp} =
      Systems.create(tenant.id, admin, %{key: "erp", name: "ERP"}, [
        %{host_pattern: "api.erp.example"},
        %{host_pattern: "*.erp.example"}
      ])

    on_exit(fn -> CallCounts.put_live(tenant.id, nil) end)
    %{tenant: tenant, admin: admin, erp: erp}
  end

  defp since, do: CallCounts.minute_now() - 1

  test "a call is counted on its system with its answer and time", ctx do
    :ok = Live.refresh(ctx.tenant.id)
    headers = fn -> %{method: "GET", path: "/x", headers: %{}} end

    CallCounts.count(ctx.tenant.id, "https://api.erp.example/x", headers, 200, 30_000)
    CallCounts.count(ctx.tenant.id, "https://eu.erp.example:8443/x", headers, 503, 30_000)
    CallCounts.count(ctx.tenant.id, "api.erp.example:443", headers, 404, 30_000)
    CallCounts.count(ctx.tenant.id, "https://api.erp.example/x", headers, nil, 30_000)
    CallCounts.count(ctx.tenant.id, "https://elsewhere.example/x", headers, 500, 30_000)

    {counts, histograms} = CallCounts.rows(ctx.tenant.id, since())
    erp = ctx.erp.id

    assert {4, 1, 1, 1, 0} = counts |> Enum.find(&match?({{^erp, nil, _}, _}, &1)) |> elem(1)

    # A host no system has is counted on its own.
    assert {1, 0, 0, 1, 0} =
             counts
             |> Enum.find(&match?({{{:host, "elsewhere.example"}, nil, _}, _}, &1))
             |> elem(1)

    assert {{^erp, _}, histogram} = Enum.find(histograms, &match?({{^erp, _}, _}, &1))
    assert Enum.sum(Map.values(histogram)) == 4
    assert_in_delta CallCounts.percentile(histogram, 0.5), 30, 8
  end

  test "an own rule counts the calls it matches apart", ctx do
    {:ok, rule} =
      Settings.create_own_rule(ctx.tenant.id, ctx.admin, %{
        name: "Stock 404s",
        system_id: ctx.erp.id,
        conditions: [
          %{"type" => "path", "operator" => "starts_with", "pattern" => "/api/stock"},
          %{"type" => "method", "value" => "GET"}
        ],
        compare: :more,
        amount: 1,
        unit: :calls,
        answer: :status,
        status: 404,
        window: 5
      })

    :ok = Live.refresh(ctx.tenant.id)
    url = "https://api.erp.example"

    CallCounts.count(ctx.tenant.id, url, call("GET", "/api/stock/1"), 404, 1)
    CallCounts.count(ctx.tenant.id, url, call("GET", "/api/stock/2"), 200, 1)
    CallCounts.count(ctx.tenant.id, url, call("POST", "/api/stock/3"), 404, 1)
    CallCounts.count(ctx.tenant.id, url, call("GET", "/api/orders"), 404, 1)

    {counts, _} = CallCounts.rows(ctx.tenant.id, since())
    rule_id = rule.id
    assert [{_, {2, 0, 0, 0, 1}}] = Enum.filter(counts, &match?({{_, ^rule_id, _}, _}, &1))
  end

  test "an own rule made by a pipeline counts only the calls that pipeline made", ctx do
    made_by = Ash.UUID.generate()

    {:ok, rule} =
      Settings.create_own_rule(ctx.tenant.id, ctx.admin, %{
        name: "Orders pipeline 500s",
        system_id: ctx.erp.id,
        made_by: made_by,
        compare: :more,
        amount: 1,
        unit: :calls,
        answer: :status,
        status: 500,
        window: 5
      })

    :ok = Live.refresh(ctx.tenant.id)
    url = "https://api.erp.example"

    by = fn ids ->
      fn -> %{method: "GET", path: "/x", query_string: "", headers: %{}, pipeline_ids: ids} end
    end

    CallCounts.count(ctx.tenant.id, url, by.([made_by]), 500, 1)
    CallCounts.count(ctx.tenant.id, url, by.([Ash.UUID.generate()]), 500, 1)
    CallCounts.count(ctx.tenant.id, url, by.([]), 500, 1)

    {counts, _} = CallCounts.rows(ctx.tenant.id, since())
    rule_id = rule.id
    assert [{_, {1, 0, 0, 0, 1}}] = Enum.filter(counts, &match?({{_, ^rule_id, _}, _}, &1))
  end

  test "an own rule counts only the calls of the environment it watches", ctx do
    {:ok, saved} = Environment.ensure_saved(ctx.tenant.id)

    rule = fn name, environment_id ->
      {:ok, rule} =
        Settings.create_own_rule(ctx.tenant.id, ctx.admin, %{
          name: name,
          environment_id: environment_id,
          system_id: ctx.erp.id,
          compare: :more,
          amount: 1,
          answer: :any,
          window: 5
        })

      rule
    end

    live = rule.("Live calls", nil)
    in_saved = rule.("Saved calls", saved.id)

    :ok = Live.refresh(ctx.tenant.id)
    url = "https://api.erp.example"

    in_env = fn id ->
      fn -> %{method: "GET", path: "/x", query_string: "", headers: %{}, environment_id: id} end
    end

    CallCounts.count(ctx.tenant.id, url, in_env.(nil), 200, 1)
    CallCounts.count(ctx.tenant.id, url, in_env.(nil), 200, 1)
    CallCounts.count(ctx.tenant.id, url, in_env.(saved.id), 200, 1)

    {counts, _} = CallCounts.rows(ctx.tenant.id, since())

    counted = fn id ->
      for {{_, ^id, _}, {matched, _, _, _, _}} <- counts, reduce: 0, do: (n -> n + matched)
    end

    assert counted.(live.id) == 2
    assert counted.(in_saved.id) == 1
  end

  test "made_by is not for a rule on a pipeline's own calls", ctx do
    assert {:error, _} =
             Settings.create_own_rule(ctx.tenant.id, ctx.admin, %{
               name: "Twice",
               scope: :pipeline,
               ref: Ash.UUID.generate(),
               made_by: Ash.UUID.generate(),
               compare: :more,
               amount: 1,
               unit: :calls,
               answer: :any,
               window: 5
             })
  end

  test "an own rule's header and query conditions are the shared matcher's", ctx do
    {:ok, rule} =
      Settings.create_own_rule(ctx.tenant.id, ctx.admin, %{
        name: "Beta callers",
        system_id: ctx.erp.id,
        conditions: [
          %{
            "type" => "header",
            "pattern" => "x-channel",
            "operator" => "equals",
            "value" => "beta"
          },
          %{"type" => "path", "operator" => "template", "pattern" => "/orders/{id}"}
        ],
        compare: :more,
        amount: 1,
        unit: :calls,
        answer: :"5xx",
        window: 5
      })

    :ok = Live.refresh(ctx.tenant.id)
    url = "https://api.erp.example"
    beta = %{"x-channel" => "beta"}

    CallCounts.count(ctx.tenant.id, url, call("GET", "/orders/7", beta), 503, 1)
    CallCounts.count(ctx.tenant.id, url, call("GET", "/orders/7", %{}), 503, 1)
    CallCounts.count(ctx.tenant.id, url, call("GET", "/orders/7/lines", beta), 503, 1)

    {counts, _} = CallCounts.rows(ctx.tenant.id, since())
    rule_id = rule.id
    assert [{_, {1, 0, 0, 0, 1}}] = Enum.filter(counts, &match?({{_, ^rule_id, _}, _}, &1))
  end

  test "an own rule cannot match on a type it is never given", ctx do
    assert {:error, _} =
             Settings.create_own_rule(ctx.tenant.id, ctx.admin, %{
               name: "Body",
               conditions: [%{"type" => "request_body", "value" => "x"}],
               compare: :more,
               amount: 1,
               unit: :calls,
               answer: :any,
               window: 5
             })
  end

  @tag :use_traffic_repo
  test "a recorded exchange is matched on its head as the proxy saw it", ctx do
    {:ok, rule} =
      Settings.create_own_rule(ctx.tenant.id, ctx.admin, %{
        name: "Beta order posts",
        system_id: ctx.erp.id,
        conditions: [
          %{"type" => "method", "value" => "POST"},
          %{"type" => "path", "operator" => "template", "pattern" => "/orders/{id}"},
          %{
            "type" => "header",
            "pattern" => "X-Channel",
            "operator" => "equals",
            "value" => "beta"
          },
          %{"type" => "query", "pattern" => "dry", "operator" => "equals", "value" => "1"}
        ],
        compare: :more,
        amount: 1,
        unit: :calls,
        answer: :"5xx",
        window: 5
      })

    :ok = Live.refresh(ctx.tenant.id)

    emit = fn method, path, channel ->
      Recording.start_stream(
        request_headers: [
          {":method", method},
          {":scheme", "https"},
          {":authority", "api.erp.example"},
          {":path", path},
          {"X-Channel", channel}
        ],
        on_overflow: :truncate,
        tenant_id: ctx.tenant.id,
        url: "https://api.erp.example#{path}"
      )
      |> Recording.capture_response_headers([{":status", "503"}])
      |> Recording.emit(%{
        tenant_id: ctx.tenant.id,
        client_ip: "127.0.0.1",
        client_protocol: "HTTP/2"
      })
    end

    emit.("POST", "/orders/7?dry=1", "beta")
    emit.("POST", "/orders/7?dry=0", "beta")
    emit.("GET", "/orders/7?dry=1", "beta")
    emit.("POST", "/orders/7?dry=1", "stable")

    {counts, _} = CallCounts.rows(ctx.tenant.id, since())
    rule_id = rule.id
    erp = ctx.erp.id
    assert [{_, {1, 0, 0, 0, 1}}] = Enum.filter(counts, &match?({{_, ^rule_id, _}, _}, &1))
    assert [{_, {4, 0, 0, 4, 0}}] = Enum.filter(counts, &match?({{^erp, nil, _}, _}, &1))
  end

  defp call(method, path, headers \\ %{}),
    do: fn -> %{method: method, path: path, query_string: "", headers: headers} end

  test "a tenant that is not live counts nothing", ctx do
    CallCounts.put_live(ctx.tenant.id, nil)
    CallCounts.count(ctx.tenant.id, "https://api.erp.example/x", fn -> %{} end, 500, 1)
    assert {counts, _} = CallCounts.rows(ctx.tenant.id, since())
    assert counts == %{}
  end

  # One test, because a flush moves the node's one "written through" mark: a
  # second flush of the same minutes would write nothing.
  test "a finished minute is written to the database, but not for a deleted tenant", ctx do
    :ok = Live.refresh(ctx.tenant.id)
    CallCounts.count(ctx.tenant.id, "https://api.erp.example/x", fn -> %{} end, 502, 12_000)

    gone = Ecto.UUID.generate()
    on_exit(fn -> CallCounts.put_live(gone, nil) end)
    index = [] |> Systems.matcher_of() |> Matcher.ranked_index()
    CallCounts.put_live(gone, %{index: index, rules: %{}, apis: %{}})
    CallCounts.count(gone, "https://api.erp.example/x", fn -> %{} end, 502, 12_000)
    assert {counts, _} = CallCounts.rows(gone, since())
    assert counts != %{}

    assert Live.flush(CallCounts.minute_now() + 3) >= 1

    %{rows: [[calls, s5xx, latency]]} =
      Alternera.Repo.query!(
        "select calls, s5xx, latency from alert_call_minutes where tenant_id = $1",
        [Ecto.UUID.dump!(ctx.tenant.id)]
      )

    assert {calls, s5xx} == {1, 1}
    assert Enum.sum(latency) == 1
    assert TenantDeletionFixtures.count("alert_call_minutes", gone) == 0
  end

  test "hosts and ports from a URL or an authority" do
    assert CallCounts.host_port("https://Api.Example:8443/x?y") == {"api.example", 8443}
    assert CallCounts.host_port("http://api.example/x") == {"api.example", 80}
    assert CallCounts.host_port("api.example:443") == {"api.example", 443}
    assert CallCounts.host_port("https://[::1]:4000/") == {"::1", 4000}
    assert CallCounts.host_port(nil) == {nil, nil}
  end

  test "answer times land in buckets two per doubling" do
    assert CallCounts.bucket(0.5) == 0
    assert CallCounts.bucket(1) == 1
    assert CallCounts.bucket(2) == 3
    assert CallCounts.bucket(1_000_000_000) == 47
    hist = %{CallCounts.bucket(10) => 9, CallCounts.bucket(1000) => 1}
    assert_in_delta CallCounts.percentile(hist, 0.5), 10, 3
    assert_in_delta CallCounts.percentile(hist, 0.99), 1000, 250
    assert CallCounts.percentile(%{}, 0.5) == nil
  end
end
