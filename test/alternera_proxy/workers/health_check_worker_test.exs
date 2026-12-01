defmodule AlterneraProxy.Workers.HealthCheckWorkerTest do
  @moduledoc """
  Contract for the health self-check worker
  (`specs/034-critical-system-event/contracts/health_self_check.md` §2,
  invariants H2–H6).

  The worker's whole job is deciding *when* a finding deserves an operator's
  attention: a hard failure immediately, resource pressure only once it
  persists, and nothing at all once it clears. Health results are injected
  here so those decisions can be tested without contriving a real outage.
  """
  use AlterneraProxy.DataCase, async: false

  require Ash.Query

  alias AlterneraProxy.Accounts.Notification
  alias AlterneraProxy.Monitoring.SystemNotifications
  alias AlterneraProxy.Workers.HealthCheckWorker

  defp system, do: AlterneraProxy.SystemActor.new()

  # Active only. A recovered dependency keeps its row as history, so "not
  # notifying" means no UNRESOLVED row.
  defp notification(key) do
    ref = "system:health:#{key}"

    Notification
    |> Ash.Query.filter(is_nil(tenant_id) and reference_id == ^ref and is_nil(resolved_at))
    |> Ash.read!(actor: system(), authorize?: false)
    |> List.first()
  end

  # Minimal stand-ins for a HealthCheck result: only name/status are read.
  defp result(overrides) do
    deps =
      [
        database: "UP",
        os: "UP",
        beam: "UP",
        oban: "UP",
        proxy_listener: "UP",
        recording_buffers: "UP"
      ]
      |> Keyword.merge(overrides)
      |> Enum.map(fn {key, status} ->
        {key, %{name: key |> to_string() |> String.upcase(), status: status}}
      end)

    overall =
      cond do
        Enum.any?(deps, fn {_k, d} -> d.status == "DOWN" end) -> "DOWN"
        Enum.any?(deps, fn {_k, d} -> d.status == "DEGRADED" end) -> "DEGRADED"
        true -> "OK"
      end

    %{status: overall, dependencies: deps}
  end

  setup do
    HealthCheckWorker.reset_streaks()
    on_exit(&HealthCheckWorker.reset_streaks/0)

    # Ecto emits this in the process that ran the query, and everything here
    # runs inline in the test process — so counting is just a local tally.
    parent = self()
    handler = "health-check-worker-queries-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:alternera_proxy, :repo, :query],
      fn _event, _measurements, _metadata, _config ->
        if self() == parent, do: Process.put(:query_count, query_count() + 1)
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    :ok
  end

  defp query_count, do: Process.get(:query_count, 0)

  describe "DOWN dependencies" do
    # H2: a hard failure is not something to sit on for two ticks.
    test "notify on the first observation, at :error severity" do
      assert :ok = HealthCheckWorker.run(result(proxy_listener: "DOWN"))

      notification = notification(:proxy_listener)
      assert notification.severity == :error
      assert notification.category == :system
      assert notification.tenant_id == nil
      assert notification.metadata["dependency"] == "proxy_listener"
    end

    test "clear once the dependency recovers" do
      assert :ok = HealthCheckWorker.run(result(database: "DOWN"))
      assert notification(:database) != nil

      assert :ok = HealthCheckWorker.run(result([]))
      assert notification(:database) == nil
    end
  end

  describe "DEGRADED dependencies" do
    # H3: CPU load and queue depth wobble constantly under load. One sample is
    # noise; two in a row is a trend worth an operator's time.
    test "stay silent on the first observation and notify on the second" do
      assert :ok = HealthCheckWorker.run(result(os: "DEGRADED"))
      assert notification(:os) == nil

      assert :ok = HealthCheckWorker.run(result(os: "DEGRADED"))
      assert notification(:os).severity == :warning
    end

    test "do not duplicate on a third consecutive observation" do
      for _ <- 1..3, do: HealthCheckWorker.run(result(os: "DEGRADED"))

      assert Notification
             |> Ash.Query.filter(is_nil(tenant_id) and reference_id == "system:health:os")
             |> Ash.read!(actor: system(), authorize?: false)
             |> length() == 1
    end

    # H4: the streak must reset on recovery, or intermittent wobble
    # accumulates into a notification that never reflected a real trend.
    test "alternating with OK never notifies" do
      for _ <- 1..3 do
        HealthCheckWorker.run(result(beam: "DEGRADED"))
        HealthCheckWorker.run(result([]))
      end

      assert notification(:beam) == nil
    end

    # The other direction: the condition improved. The debounce exists to stop
    # a NEW notification appearing for transient pressure, not to leave a
    # stale one standing — the banner must not keep saying "down" about a
    # dependency that has already recovered to degraded.
    test "a dependency that improves from DOWN to DEGRADED is corrected at once" do
      assert :ok = HealthCheckWorker.run(result(database: "DOWN"))
      assert notification(:database).severity == :error

      assert :ok = HealthCheckWorker.run(result(database: "DEGRADED"))

      corrected = notification(:database)
      assert corrected.severity == :warning
      assert corrected.title =~ "degraded"
      refute corrected.title =~ "down"

      # One degraded observation, so say one — the configured minimum would
      # claim two consecutive checks had been seen when only one had.
      assert corrected.message =~ "on 1 check"
      refute corrected.message =~ "2 consecutive"
    end

    test "the message reports the real consecutive count" do
      HealthCheckWorker.run(result(os: "DEGRADED"))
      HealthCheckWorker.run(result(os: "DEGRADED"))

      assert notification(:os).message =~ "on 2 consecutive checks"
    end

    test "a DOWN observation supersedes an in-progress degraded streak" do
      assert :ok = HealthCheckWorker.run(result(oban: "DEGRADED"))
      assert notification(:oban) == nil

      assert :ok = HealthCheckWorker.run(result(oban: "DOWN"))
      assert notification(:oban).severity == :error
    end
  end

  # H5: one dependency recovering must not silence another that is still
  # failing — that is the reason each gets its own reference.
  test "dependencies raise and clear independently" do
    assert :ok = HealthCheckWorker.run(result(database: "DOWN", proxy_listener: "DOWN"))
    assert notification(:database) != nil
    assert notification(:proxy_listener) != nil

    assert :ok = HealthCheckWorker.run(result(proxy_listener: "DOWN"))
    assert notification(:database) == nil
    assert notification(:proxy_listener) != nil
  end

  # A steady node runs this 288 times a day. Re-reading each dependency to ask
  # "is anything raised?" made that six queries per run, forever, for a system
  # with nothing wrong with it. The answer is remembered instead; only the
  # first run after a restart has to look.
  test "a steady healthy node stops querying after the first run" do
    AlterneraProxy.Repo.query!("SELECT 1")
    HealthCheckWorker.run(result([]))

    before = query_count()

    assert before > 0,
           "the query counter must be wired up, or this test proves nothing"

    HealthCheckWorker.run(result([]))
    HealthCheckWorker.run(result([]))

    assert query_count() == before,
           "healthy runs must not touch the database once the state is known"
  end

  # The healthy path was already free; a sustained outage was not. An incident
  # lasting hours paid a write every five minutes to restate text nobody had
  # seen change — in exactly the situation where the monitor should stay out
  # of the way. One read a tick remains: whether the notification still
  # stands, since another node may have resolved it.
  test "a dependency that stays DOWN is not rewritten every tick" do
    AlterneraProxy.Repo.query!("SELECT 1")
    HealthCheckWorker.run(result(database: "DOWN"))

    before = query_count()
    assert before > 0, "the query counter must be wired up, or this test proves nothing"

    HealthCheckWorker.run(result(database: "DOWN"))
    HealthCheckWorker.run(result(database: "DOWN"))

    assert query_count() == before + 2,
           "an unchanged ongoing outage reads once a tick and must not rewrite the notification"

    # ...and the notification is still standing.
    assert notification(:database).severity == :error
  end

  # On a cluster another node that finds the dependency healthy resolves the
  # shared notification. A node still seeing it DOWN, with the same message,
  # must raise it again rather than trust its memory that it already did.
  test "a notification another node resolved is raised again while still DOWN" do
    assert :ok = HealthCheckWorker.run(result(proxy_listener: "DOWN"))
    assert notification(:proxy_listener) != nil

    assert :resolved = SystemNotifications.resolve("system:health:proxy_listener")

    assert notification(:proxy_listener) == nil

    assert :ok = HealthCheckWorker.run(result(proxy_listener: "DOWN"))
    assert notification(:proxy_listener).severity == :error
  end

  test "a healthy run writes nothing" do
    assert :ok = HealthCheckWorker.run(result([]))

    assert Notification
           |> Ash.Query.filter(is_nil(tenant_id))
           |> Ash.read!(actor: system(), authorize?: false)
           |> Enum.filter(&String.starts_with?(&1.reference_id, "system:health:")) == []
  end

  # H6: the run is a report, not a transaction. One dependency's write failing
  # must not cost the operator visibility into the others.
  test "reports every dependency even when one notification write fails" do
    result = result(database: "DOWN", proxy_listener: "DOWN") |> unwritable(:database)

    assert :ok = HealthCheckWorker.run(result)
    assert notification(:proxy_listener) != nil
    refute notification(:database), "this dependency's own write was supposed to fail"
  end

  # The write is the only thing that makes an operator aware of anything, so
  # the remembered state must describe what was WRITTEN, not what this tick
  # meant to write. Caching the intent made the next tick's dedup guard skip
  # the retry: one transient failure — most likely at exactly the moment the
  # database is the dependency going down — silenced the incident until the
  # message text changed or the node restarted.
  test "a failed write is retried on the next tick rather than cached as raised" do
    broken = result(database: "DOWN") |> unwritable(:database)

    assert :ok = HealthCheckWorker.run(broken)
    refute notification(:database), "the write must genuinely have failed"

    AlterneraProxy.Repo.query!("SELECT 1")
    before = query_count()
    assert before > 0, "the query counter must be wired up, or this test proves nothing"

    assert :ok = HealthCheckWorker.run(broken)

    assert query_count() > before,
           "an unchanged condition whose write failed must be retried, not skipped"
  end

  # ...and once the write can land again, the notification appears — the
  # failed ticks left no state that suppresses it.
  test "a notification still lands after an earlier write failed" do
    assert :ok = HealthCheckWorker.run(result(database: "DOWN") |> unwritable(:database))
    refute notification(:database)

    assert :ok = HealthCheckWorker.run(result(database: "DOWN"))
    assert notification(:database).severity == :error
  end

  # `detail/1` appends the dependency's own error string to the message, and
  # the column stops at 1000 characters — so this makes the write fail for
  # real, through the same validation a genuine oversized error would hit.
  # `HealthCheck` caps its own error strings well under this, so the input is
  # synthetic: the point is that the worker must not assume a short one.
  defp unwritable(result, key) do
    update_in(result, [:dependencies], fn deps ->
      Keyword.update!(deps, key, &Map.put(&1, :error, String.duplicate("x", 1200)))
    end)
  end

  describe "perform/1" do
    test "runs the real health check and returns :ok" do
      assert :ok = Oban.Testing.perform_job(HealthCheckWorker, %{}, repo: Repo)
    end
  end
end
