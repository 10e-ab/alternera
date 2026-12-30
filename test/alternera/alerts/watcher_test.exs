defmodule Alternera.Alerts.WatcherTest do
  @moduledoc """
  Alternera's own watching on the live call counts: calls counted as they
  finish (`CallCounts.count/5`) raise a rule's alert once, keep it current
  without an event, end it after its quiet minutes or when the rule is
  switched off; a system that differs is judged by its own numbers or not
  at all; a host nobody named is watched as a place of its own; an own
  rule counts the calls on its path; a refused client is judged per API;
  quiet and slow read their history.
  """

  use Alternera.DataCase, async: true

  alias Alternera.Alerts.{Alert, Book, Live, Settings, Watcher}
  alias Alternera.CallCounts
  alias Alternera.Landscape.Systems
  alias Alternera.TestHelpers

  @no_history %{usual: %{}, quiet: %{}}

  setup do
    tenant = TestHelpers.create_tenant()
    admin = TestHelpers.create_user(%{})
    TestHelpers.create_membership(admin, tenant, "tenant_admin")
    admin = %{admin | current_tenant_id: tenant.id}

    {:ok, erp} =
      Systems.create(tenant.id, admin, %{key: "erp", name: "ERP"}, [
        %{host_pattern: "api.erp.example"}
      ])

    :ok = Live.refresh(tenant.id)
    on_exit(fn -> CallCounts.put_live(tenant.id, nil) end)

    %{tenant: tenant, admin: admin, erp: erp}
  end

  defp calls(tenant, n, status, opts \\ []) do
    path = Keyword.get(opts, :path, "/orders")
    ms = Keyword.get(opts, :ms, 20)
    request = fn -> %{method: Keyword.get(opts, :method, "GET"), path: path, headers: %{}} end

    for _ <- 1..n//1,
        do:
          CallCounts.count(
            tenant.id,
            "https://api.erp.example#{path}",
            request,
            status,
            ms * 1000
          )
  end

  defp run(ctx, opts \\ []) do
    {results, _cache} =
      Watcher.run_once(ctx.tenant.id, Keyword.put_new(opts, :history, @no_history))

    results
  end

  test "counted calls raise one alert, kept current without events, ended when switched off",
       ctx do
    calls(ctx.tenant, 12, 503)
    calls(ctx.tenant, 2, 200)

    assert [{"failing", "erp", :raised}] = run(ctx)
    # Still failing a tick later: kept current, not raised again.
    assert [] = run(ctx)

    {:ok, [alert]} = Book.list(ctx.tenant.id, ctx.admin)
    assert %Alert{rule: "failing", raised_by_kind: :watch, urgency: :high} = alert
    assert alert.summary =~ "12 of 14 calls"

    {:ok, _} = Settings.set_rule(ctx.tenant.id, ctx.admin, "failing", %{enabled: false})
    assert [{"failing", "erp", :ended}] = run(ctx)

    {:ok, [alert]} = Book.list(ctx.tenant.id, ctx.admin)
    assert alert.state == :over
    assert alert.ended_how =~ "does not watch"
  end

  test "an alert ends after the rule's quiet minutes without the condition", ctx do
    calls(ctx.tenant, 12, 503)
    assert [{"failing", "erp", :raised}] = run(ctx)

    later = DateTime.add(DateTime.utc_now(), 11 * 60, :second)
    quiet = {%{{ctx.erp.id, nil, div(DateTime.to_unix(later), 60)} => {5, 0, 0, 0, 0}}, %{}}

    assert [{"failing", "erp", :ended}] = run(ctx, now: later, counts: quiet)
  end

  test "a share under the numbers, or too few calls, raises nothing", ctx do
    calls(ctx.tenant, 3, 503)
    assert [] = run(ctx)

    calls(ctx.tenant, 30, 200)
    assert [] = run(ctx)
  end

  test "the tenant's numbers decide: a lower share raises what the default would not", ctx do
    calls(ctx.tenant, 2, 503)
    calls(ctx.tenant, 18, 200)
    assert [] = run(ctx)

    {:ok, _} =
      Settings.set_rule(ctx.tenant.id, ctx.admin, "failing", %{settings: %{"share" => "5"}})

    assert [{"failing", "erp", :raised}] = run(ctx, cache: nil)
  end

  test "a system that differs is judged by its own numbers, or not watched", ctx do
    calls(ctx.tenant, 12, 503)
    calls(ctx.tenant, 8, 200)

    {:ok, _} =
      Settings.set_rule_system(ctx.tenant.id, ctx.admin, "failing", ctx.erp.id, %{
        settings: %{"share" => "80"},
        note: "The nightly batch fails a share on purpose"
      })

    assert [] = run(ctx)

    {:ok, _} =
      Settings.set_rule_system(ctx.tenant.id, ctx.admin, "failing", ctx.erp.id, %{watched: false})

    assert [] = run(ctx)

    :ok = Settings.drop_rule_system(ctx.tenant.id, ctx.admin, "failing", ctx.erp.id)
    assert [{"failing", "erp", :raised}] = run(ctx)
  end

  test "an own rule counts the calls on its path and raises with its own words", ctx do
    {:ok, rule} =
      Settings.create_own_rule(ctx.tenant.id, ctx.admin, %{
        name: "Stock questions fail",
        system_id: ctx.erp.id,
        conditions: [%{"type" => "path", "operator" => "starts_with", "pattern" => "/api/stock"}],
        compare: :more,
        amount: 2,
        unit: :calls,
        answer: :status,
        status: 404,
        window: 15,
        text: "{count} stock questions answered 404 in {minutes} minutes"
      })

    :ok = Live.refresh(ctx.tenant.id)

    calls(ctx.tenant, 3, 404, path: "/api/stock/1")
    calls(ctx.tenant, 5, 404, path: "/api/orders/1")

    rule_key = "own:" <> rule.id
    assert [{^rule_key, "erp", :raised}] = run(ctx)

    {:ok, [alert]} = Book.list(ctx.tenant.id, ctx.admin)
    assert alert.title == "Stock questions fail"
    assert alert.summary == "3 stock questions answered 404 in 15 minutes"
    assert alert.rule == rule_key
  end

  test "a new own rule is judged on the next tick after the cached setup", ctx do
    {_results, entry} = Watcher.run_once(ctx.tenant.id, history: @no_history)

    {:ok, rule} =
      Settings.create_own_rule(ctx.tenant.id, ctx.admin, %{
        name: "ERP errors",
        compare: :more,
        amount: 1,
        unit: :calls,
        answer: :"5xx",
        window: 10
      })

    {:noreply, %{cache: cache}} =
      Watcher.handle_info({:rules_changed, ctx.tenant.id}, %{
        cache: %{ctx.tenant.id => entry},
        tenants: nil
      })

    :ok = Live.refresh(ctx.tenant.id)
    calls(ctx.tenant, 3, 502)

    rule_key = "own:" <> rule.id

    assert {[{^rule_key, "erp", :raised}], _} =
             Watcher.run_once(ctx.tenant.id, history: @no_history, cache: cache[ctx.tenant.id])
  end

  test "slow against a fixed time, from the counted answer times", ctx do
    {:ok, _} =
      Settings.set_rule(ctx.tenant.id, ctx.admin, "slow", %{
        settings: %{"against" => "fixed", "fixed_ms" => "500"}
      })

    calls(ctx.tenant, 6, 200, ms: 1500)
    assert [{"slow", "erp", :raised}] = run(ctx)
  end

  test "quiet: no calls for the hours, after enough active days, from the history", ctx do
    last = DateTime.add(DateTime.utc_now(), -30 * 3600, :second)
    history = %{usual: %{}, quiet: %{ctx.erp.id => {last, 6}}}

    assert [{"quiet", "erp", :raised}] = run(ctx, history: history)

    calls(ctx.tenant, 1, 200)
    assert [{"quiet", "erp", :ended}] = run(ctx, history: history)
  end

  test "who is told follows the rule, and a low alert mails nobody", ctx do
    {:ok, _} =
      Settings.set_rule(ctx.tenant.id, ctx.admin, "failing", %{
        tell: %{"decides" => false, "looks_after" => false, "is_told" => false},
        urgency: :low
      })

    calls(ctx.tenant, 12, 503)
    assert [{"failing", "erp", :raised}] = run(ctx)

    {:ok, [alert]} = Book.list(ctx.tenant.id, ctx.admin)
    assert alert.urgency == :low
    assert alert.told == []
  end

  test "a host nobody named that stops answering raises about the host, and admins are told",
       ctx do
    request = fn -> %{method: "GET", path: "/f.woff", headers: %{}} end

    for _ <- 1..4,
        do: CallCounts.count(ctx.tenant.id, "https://cdn.fonts.example/f.woff", request, nil, 0)

    assert [{"unreachable", "cdn.fonts.example", :raised}] = run(ctx)

    {:ok, [alert]} = Book.list(ctx.tenant.id, ctx.admin)
    assert [%{"kind" => "host", "ref" => "cdn.fonts.example"}] = alert.about
    assert alert.about_refs == ["host:cdn.fonts.example"]
    admin_id = ctx.admin.id
    assert [%{"user_id" => ^admin_id, "why" => "Admin of Alternera"}] = alert.told

    # One answer and it is over at once.
    CallCounts.count(ctx.tenant.id, "https://cdn.fonts.example/f.woff", request, 200, 1000)
    assert [{"unreachable", "cdn.fonts.example", :ended}] = run(ctx)
  end

  test "a host that differs is not watched", ctx do
    {:ok, _} =
      Settings.set_rule_system(
        ctx.tenant.id,
        ctx.admin,
        "unreachable",
        "host:cdn.fonts.example",
        %{watched: false}
      )

    request = fn -> %{method: "GET", path: "/", headers: %{}} end

    for _ <- 1..4,
        do: CallCounts.count(ctx.tenant.id, "https://cdn.fonts.example/", request, nil, 0)

    assert [] = run(ctx)
  end

  test "a client refused by an API raises one alert about the client and the API", ctx do
    api = Ecto.UUID.generate()
    client = Ecto.UUID.generate()
    minute = CallCounts.minute_now()
    refusals = %{{api, client, minute} => {150, 120, 0}, {api, nil, minute} => {10, 5, 0}}

    assert [{"client_refused", "client:" <> ^client, :raised}] = run(ctx, refusals: refusals)

    {:ok, [alert]} = Book.list(ctx.tenant.id, ctx.admin)

    assert [%{"kind" => "client", "ref" => ^client}, %{"kind" => "api", "ref" => ^api}] =
             alert.about

    assert alert.summary =~ "120 answers"

    # Raised again with the same first thing, it is the same alert.
    assert [] = run(ctx, refusals: refusals)
    assert {:ok, [_one]} = Book.list(ctx.tenant.id, ctx.admin)
  end

  describe "HTTPS that could not be inspected" do
    test "is one alert about the hosts, whichever they are, that mails nobody", ctx do
      :ok = CallCounts.count_uninspected(ctx.tenant.id, "api.erp.example", 443)

      assert [{"not_inspected", _place, :raised}] = run(ctx)
      {:ok, [alert]} = Book.list(ctx.tenant.id, ctx.admin)
      assert alert.urgency == :low
      assert [%{"kind" => "system", "name" => "ERP"}] = alert.about
      assert alert.summary =~ "1 HTTPS connection"
      assert alert.summary =~ "ERP"

      # Another host a minute later is the same alert, not a second one.
      later = CallCounts.minute_now()
      row = %{{{:host, "other.example"}, later} => 3}
      assert [] = run(ctx, uninspected: row)
      {:ok, [same]} = Book.list(ctx.tenant.id, ctx.admin)
      assert same.id == alert.id
      assert same.summary =~ "3 HTTPS connections"
    end

    test "names a handful of hosts, however many a client asks for", ctx do
      minute = CallCounts.minute_now()
      rows = Map.new(1..50, &{{{:host, "h#{&1}.example"}, minute}, &1})

      assert [{"not_inspected", _place, :raised}] = run(ctx, uninspected: rows)
      {:ok, [alert]} = Book.list(ctx.tenant.id, ctx.admin)
      assert length(alert.about) == 5
      assert hd(alert.about)["name"] == "h50.example"
    end

    test "counts whatever the host in rows that do not grow with the hosts", ctx do
      for n <- 1..5_000, do: CallCounts.count_uninspected(ctx.tenant.id, "h#{n}.example", 443)

      rows = CallCounts.uninspected(ctx.tenant.id, CallCounts.minute_now() - 5)
      assert rows |> Map.values() |> Enum.sum() == 5_000
      # At most 16 rows a minute and scheduler, each naming its last host.
      assert map_size(rows) <= 2 * 16 * System.schedulers()
    end

    test "ends after its quiet minutes, or at once when switched off", ctx do
      now = DateTime.utc_now()
      minute = CallCounts.minute_now()
      rows = %{{{:host, "a.example"}, minute} => 1}
      assert [{"not_inspected", _place, :raised}] = run(ctx, uninspected: rows, now: now)

      assert [] = run(ctx, uninspected: %{}, now: DateTime.add(now, 10, :minute))

      assert [{"not_inspected", _place, :ended}] =
               run(ctx, uninspected: %{}, now: DateTime.add(now, 31, :minute))

      assert [{"not_inspected", _place, :raised}] = run(ctx, uninspected: rows, now: now)
      {:ok, _} = Settings.set_rule(ctx.tenant.id, ctx.admin, "not_inspected", %{enabled: false})
      assert [{"not_inspected", _place, :ended}] = run(ctx, uninspected: rows, now: now)
    end

    test "a host the rule does not watch does not hide another", ctx do
      {:ok, _} =
        Settings.set_rule_system(ctx.tenant.id, ctx.admin, "not_inspected", "host:a.example", %{
          watched: false
        })

      :ok = CallCounts.count_uninspected(ctx.tenant.id, "b.example", 443)
      :ok = CallCounts.count_uninspected(ctx.tenant.id, "a.example", 443)

      assert [{"not_inspected", _place, :raised}] = run(ctx)
      {:ok, [alert]} = Book.list(ctx.tenant.id, ctx.admin)
      assert [%{"name" => "b.example"}] = alert.about
      assert alert.summary =~ "1 HTTPS connection"
    end

    test "leaves out a host the rule does not watch", ctx do
      {:ok, _} =
        Settings.set_rule_system(ctx.tenant.id, ctx.admin, "not_inspected", "host:a.example", %{
          watched: false
        })

      rows = %{{{:host, "a.example"}, CallCounts.minute_now()} => 5}
      assert [] = run(ctx, uninspected: rows)
    end
  end

  test "quiet hours span midnight" do
    assert Settings.quiet?("22:00", "07:00", ~U[2026-12-13 23:30:00Z])
    assert Settings.quiet?("22:00", "07:00", ~U[2026-12-13 06:59:00Z])
    refute Settings.quiet?("22:00", "07:00", ~U[2026-12-13 12:00:00Z])
    refute Settings.quiet?(nil, nil, ~U[2026-12-13 23:30:00Z])
  end

  test "weekday hours leave the weekend out" do
    friday = ~U[2026-12-11 18:00:00Z]
    monday = ~U[2026-12-14 06:00:00Z]
    assert Watcher.quiet_hours(friday, monday, false) == 60
    assert Watcher.quiet_hours(friday, monday, true) == 12
  end
end
