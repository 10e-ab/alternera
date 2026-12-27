defmodule Alternera.H2PendingDecisionHelpers do
  @moduledoc """
  What the tests of the HTTP/2 codec's pending phases share
  (`Proxy.Streaming.H2PendingDecisionTest` and its serial sibling): the
  pipelines whose cached steps end with `Alternera.H2PendingSleeper`, the
  waits on those steps, the echo upstream and the clean-up of a test's own
  connection holders.
  """

  # Test support reaches across the boundaries, so it is a boundary of its
  # own that is not checked (see `Alternera.MaskingFixtures`).
  use Boundary, top_level?: true, check: [in: false, out: false]

  import ExUnit.Assertions
  import Alternera.PipelineFactory, only: [insert_pipeline: 1]

  alias Alternera.H2PendingSleeper
  alias Alternera.Pipelines
  alias Alternera.Pipelines.Runner
  alias Alternera.Proxy.Streaming.H2HolderRegistry

  @doc "An h2c upstream answering `echo:` and the request body; its port."
  def start_echo_upstream do
    Alternera.H2TestClient.start_bandit(
      {Alternera.ResponderPlug,
       fn conn ->
         {:ok, body, conn} = Plug.Conn.read_body(conn)

         conn
         |> Plug.Conn.put_resp_content_type("text/plain")
         |> Plug.Conn.send_resp(200, "echo:" <> body)
       end}
    )
  end

  @doc """
  Stops the connection holders working for `test_pid`. Every tenant id is
  unique to its test, so no holder is shared with another test.
  """
  def stop_own_holders(test_pid) do
    H2HolderRegistry
    |> Registry.select([{{:_, :"$1", :_}, [], [:"$1"]}])
    |> Enum.filter(&(test_pid in Alternera.ScopedEnv.callers_of(&1)))
    |> Enum.each(fn pid ->
      try do
        GenServer.stop(pid, :normal, 1_000)
      catch
        :exit, _ -> :ok
      end
    end)
  end

  # The next `H2PendingSleeper` to start, once it is running: its pid.
  def await_sleeper do
    assert_receive {:sleeping, pid}, 15_000
    pid
  end

  def release(pid), do: send(pid, :release)

  # Releases an `H2PendingSleeper` and waits for its task to end: whatever
  # it answers (a late outcome) is in the codec's mailbox before anything
  # the test sends next. A task the codec stopped already ends at once.
  def release_and_await_end(pid) do
    ref = Process.monitor(pid)
    send(pid, :release)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000
  end

  @doc "A path condition on `/slow`."
  def path_slow, do: %{"type" => "path", "operator" => "equals", "pattern" => "/slow"}

  # A stored pipeline matching `/slow` (or `conditions`) whose cached
  # request side ends with `H2PendingSleeper`. The plugin registry is a
  # compile-time list, so a stored step cannot name a test plugin; the engine's cache
  # entry is rewritten with the prepared step `Runner.prepare_with/6` makes
  # for a registered one. Every pipeline the tenant has gets one.
  def slow_pipeline(tenant, conditions \\ [path_slow()]) do
    pipeline =
      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "slow",
        host_pattern: "127.0.0.1",
        enabled: true,
        priority: 10,
        continue: true,
        conditions: conditions,
        request_transformations: [%{"type" => "headers", "add" => %{"x-slow" => "yes"}}]
      })

    warm_cache(tenant)
    put_sleeper(tenant, pipeline, policy: :continue)
  end

  def warm_cache(tenant) do
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)
    _ = Pipelines.Engine.get_stats()
    :ets.delete(:pipelines_cache, {tenant.id, :pipelines})

    {:ok, _request, _applied} =
      Pipelines.Engine.apply_pipelines(
        %{
          method: "GET",
          host: "127.0.0.1",
          path: "/slow",
          url: "http://127.0.0.1/slow",
          headers: %{},
          tenant_id: tenant.id
        },
        tenant.id
      )
  end

  # A tenant whose pipelines may read a request's body for their conditions.
  def body_matching_tenant do
    tenant =
      Alternera.TestHelpers.create_tenant()
      |> Ash.Changeset.for_update(
        :update,
        %{body_matching_enabled: true, body_match_max_bytes: 1_024},
        authorize?: false
      )
      |> Ash.update!(authorize?: false)

    Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    tenant
  end

  @doc "A request body condition on `held`."
  def body_held, do: %{"type" => "request_body", "operator" => "contains", "value" => "held"}

  # The cached pipeline's request side, or its response side (`side:
  # :response`, or `:response_body` for a step on the response body,
  # `:request_body` for one on the request body), with `H2PendingSleeper`
  # as its last step, with `step_opts` (`Runner.prepare_with/6`); a sleeper
  # put before is replaced.
  def put_sleeper(tenant, pipeline, step_opts) do
    {phase, step_opts} = Keyword.pop(step_opts, :side, :request)

    side =
      case phase do
        :response_body -> :response
        :request_body -> :request
        phase -> phase
      end

    cached = Pipelines.Engine.cached_pipelines(tenant.id)
    assert is_list(cached)
    identity = %{tenant_id: tenant.id, pipeline_id: pipeline.id, pipeline_name: "slow"}

    settings =
      if phase == :request,
        do: %{},
        else: %{"side" => Atom.to_string(phase), "direction" => Atom.to_string(side)}

    without = fn steps -> Enum.reject(steps, &(Map.get(&1, :id) == "sleeper")) end

    cached =
      Enum.map(cached, fn %{flow: flow} = entry ->
        flow = %{flow | request: without.(flow.request), response: without.(flow.response)}
        steps = Map.get(flow, side)
        path = "flow/#{length(steps)}"

        sleeper =
          Runner.prepare_with(H2PendingSleeper, settings, path, identity, "sleeper", step_opts)

        %{entry | flow: Map.put(flow, side, steps ++ [sleeper])}
      end)

    :ets.insert(:pipelines_cache, {{tenant.id, :pipelines}, cached})
    pipeline
  end
end
