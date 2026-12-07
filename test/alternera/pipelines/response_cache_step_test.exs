defmodule Alternera.Pipelines.ResponseCacheStepTest do
  @moduledoc """
  The Response cache step (`Plugins.ResponseCache`) at the runner and the
  save: in Before it looks the request up; a hit answers and skips to After
  below its Close, a miss runs on and its Close keeps the response as it
  reached it, which the door stores (`Store.ResponseFill`), or, for an
  answer made on the request side, `Runner.store_local_fills/2`.
  """
  use Alternera.DataCase, async: true

  import ExUnit.CaptureLog

  alias Alternera.Pipelines.FlowCheck
  alias Alternera.Pipelines.ResponseCacheStores
  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.Runner.Error
  alias Alternera.Pipelines.Store.ResponseFill
  alias Alternera.Plugins.ResponseCache

  @request %{
    id: "r1",
    method: "GET",
    host: "h",
    url: "http://h/rates",
    path: "/rates",
    headers: %{}
  }

  setup do
    %{tenant: Ecto.UUID.generate()}
  end

  defp cache(settings \\ %{}),
    do: %{"id" => "rc", "plugin" => "response_cache", "settings" => settings}

  defp close(of \\ "rc"),
    do: %{"id" => "#{of}-close", "plugin" => "close", "settings" => %{"of" => of}}

  defp upstream, do: [%{"id" => "up", "type" => "upstream"}]

  defp mark(id, header) do
    %{
      "id" => id,
      "plugin" => "set",
      "settings" => %{
        "direction" => "response",
        "values" => [%{"to" => %{"in" => "response_headers", "name" => header}, "value" => "yes"}]
      }
    }
  end

  defp pipeline(tenant, before, after_nodes, implementation \\ upstream(), identity \\ %{}) do
    sections = %{before: before, implementation: implementation, after: after_nodes}

    %{id: "p", name: "p", tenant_id: tenant}
    |> Map.merge(
      Runner.prepare(sections, Map.merge(%{tenant_id: tenant, pipeline_id: "p"}, identity))
    )
  end

  # The request side as the door runs it: in a task of its own, the
  # request naming the test as its owner; then the cascade's end.
  defp request_side(p, request \\ @request) do
    request = Map.put_new(request, :pipeline_owner, self())

    {result, _log} =
      with_log(fn ->
        Task.async(fn ->
          result = Runner.run_request(p, request)
          Runner.finish_cascade(result.message, [Runner.applied(p, result)])
        end)
        |> Task.await(5_000)
      end)

    result
  end

  defp outcome_of(applied, id),
    do: applied |> List.last() |> Map.get(:step_outcomes, []) |> Enum.find(&(&1.id == id))

  # The response head through After, then the door storing the upstream's
  # body for each fill the Close kept.
  defp response_back(p, request, applied, status \\ 200, body \\ ~s({"rate":1})) do
    result =
      Runner.run_response(
        applied,
        %{status: status, headers: %{"content-type" => "application/json"}},
        Runner.exchange(request)
      )

    for fill <- Runner.response_fills(result.exchange) do
      ResponseFill.store(fill, %{
        status: status,
        headers: [{"Content-Type", "application/json"}, {"X-Upstream", "1"}],
        body: body,
        trailers: []
      })
    end

    _ = p
    result
  end

  defp ran(result), do: result.outcomes |> List.flatten() |> Enum.map(& &1.id)

  test "a miss runs on and its Close keeps the response; a hit skips to After below the Close",
       %{tenant: t} do
    p =
      pipeline(t, [cache()], [mark("inside", "X-Inside"), close(), mark("below", "X-Below")])

    {request, applied} = request_side(p)
    refute Map.has_key?(request, :pipeline_result)
    assert %{outcome: :applied, summary: %{cache: %{status: "miss"}}} = outcome_of(applied, "rc")

    back = response_back(p, request, applied)
    assert "inside" in ran(back) and "below" in ran(back)
    assert back.message.headers["X-Below"] == "yes"
    assert %{outcome: :applied, summary: %{status: 200}} = pivot_of(back)

    {hit, applied} = request_side(p)

    assert %{status: :respond, own: true, answered_by: "cache", below: "after/1", answer: answer} =
             hit.pipeline_result

    assert answer.body == ~s({"rate":1})
    # Kept as it reached the Close: with what the step above it wrote.
    assert {"x-inside", "yes"} in answer.headers or {"X-Inside", "yes"} in answer.headers
    assert %{outcome: :responded, summary: %{cache: %{status: "hit"}}} = outcome_of(applied, "rc")

    exchange = Runner.exchange(hit)
    assert %{answered_own: true, answered_below: "after/1", answered_by: "cache"} = exchange

    served =
      Runner.run_response(
        applied,
        %{status: answer.status, headers: Map.new(answer.headers)},
        exchange
      )

    assert "below" in ran(served)
    refute "inside" in ran(served)
    refute "rc-close" in ran(served)

    # The upstream never ran: skipped, the cache named, its outputs the
    # answer After reads.
    assert %{outcome: :skipped, summary: %{reason: "the cache answered"}, outputs: outputs} =
             pivot_of(served)

    assert outputs["status"] == 200
  end

  defp pivot_of(result),
    do: result.outcomes |> List.flatten() |> Enum.find(&(&1.id == "up"))

  test "the request side's own answer is kept with its body", %{tenant: t} do
    respond = %{
      "id" => "made",
      "plugin" => "respond",
      "settings" => %{"status" => 200, "body" => "made here"}
    }

    p = pipeline(t, [cache()], [close()], [respond])

    {request, applied} = request_side(p)
    assert %{status: :respond, answer: answer} = request.pipeline_result
    assert %{summary: %{cache: %{status: "miss"}}} = outcome_of(applied, "rc")

    exchange = Runner.exchange(request)

    back =
      Runner.run_response(
        applied,
        %{status: answer.status, headers: Map.new(answer.headers)},
        exchange
      )

    # The door serves it as a mock: no upstream copy to tee.
    assert Runner.response_fills(back.exchange) == []
    Runner.store_local_fills(back.exchange, "made here")

    {hit, _applied} = request_side(p)
    assert %{answered_by: "cache", answer: %{body: "made here"}} = hit.pipeline_result
  end

  test "the Close keeps only what the response rules and store_when allow", %{tenant: t} do
    p = pipeline(t, [cache(%{"response" => %{"status_header" => true}})], [close()])

    {request, applied} = request_side(p)
    back = response_back(p, request, applied, 500)
    assert back.message.headers["x-cache-status"] == "bypass"
    assert Runner.response_fills(back.exchange) == []

    assert %{summary: %{cache: %{status: "bypass", reason: "status"}}} =
             back.outcomes |> List.flatten() |> Enum.find(&(&1.id == "rc-close"))

    {again, _applied} = request_side(p)
    refute Map.has_key?(again, :pipeline_result)
  end

  test "on_miss fail raises cache_miss (504) and leads no flight; a hit still answers",
       %{tenant: t} do
    fails = pipeline(t, [cache(%{"on_miss" => "fail"})], [close()])

    {request, _applied} = request_side(fails)

    assert %{status: :error, error: %Error{type: "cache_miss", status: 504}} =
             request.pipeline_result

    # A pipeline that runs on fills the same entry (the same pipeline id
    # and version), which the failing one then answers from.
    runs = pipeline(t, [cache()], [close()])
    {request, applied} = request_side(runs)
    response_back(runs, request, applied)
    assert {%{pipeline_result: %{answered_by: "cache"}}, _} = request_side(runs)
  end

  test "the flight is led by the exchange's owner, not the task that looked up",
       %{tenant: t} do
    p = pipeline(t, [cache(%{"wait_ms" => 50})], [close()])

    {_leader, _applied} = request_side(p)

    # The task is gone; the owner (this test) still leads, so a second
    # exchange, served by another process, waits for the fill instead of
    # leading one of its own.
    door = spawn(fn -> Process.sleep(:infinity) end)
    other = %{@request | id: "r2"} |> Map.put(:pipeline_owner, door)
    {_waiter, applied} = request_side(p, other)
    Process.exit(door, :kill)

    assert %{summary: %{cache: %{status: "miss", skipped_write: "wait_timeout"}}} =
             outcome_of(applied, "rc")
  end

  test "a preview reads entries and never writes; ignore cached entries misses", %{tenant: t} do
    p = pipeline(t, [cache()], [close()])
    {request, applied} = request_side(p)
    response_back(p, request, applied)

    dry = pipeline(t, [cache()], [close()], upstream(), %{dry_run?: true})
    assert {%{pipeline_result: %{answered_by: "cache"}}, _} = request_side(dry)

    ignoring = Map.put(@request, :pipeline_ignore_cache, true)
    {request, applied} = request_side(dry, ignoring)
    refute Map.has_key?(request, :pipeline_result)

    assert %{summary: %{cache: %{status: "miss", ignored: true, skipped_write: "dry_run"}}} =
             outcome_of(applied, "rc")

    assert Runner.response_fills(Runner.exchange(request)) == []

    # A preview's miss leads no flight: a request right after it leads.
    {_request, applied} = request_side(pipeline(t, [cache(%{"key" => "other"})], [close()]))
    assert %{summary: %{cache: %{status: "miss"}}} = outcome_of(applied, "rc")
  end

  test "a preview that plays the step reads entries but neither fills nor leads a flight",
       %{tenant: t} do
    played = pipeline(t, [cache()], [close()], upstream(), %{dry_run?: true, run_step_id: "rc"})
    {request, applied} = request_side(played)

    assert %{summary: %{cache: %{status: "miss", skipped_write: "dry_run"}}} =
             outcome_of(applied, "rc")

    assert Runner.response_fills(Runner.exchange(request)) == []

    # A request right after it leads the flight itself, and its fill hits.
    p = pipeline(t, [cache()], [close()])
    {request, applied} = request_side(p)
    assert %{summary: %{cache: %{status: "miss"}}} = outcome_of(applied, "rc")
    response_back(p, request, applied)

    assert {%{pipeline_result: %{answered_by: "cache"}}, _} = request_side(played)
  end

  test "a pipeline test without a store of its own reads nothing", %{tenant: t} do
    p = pipeline(t, [cache()], [close()])
    {request, applied} = request_side(p, Map.put(@request, :pipeline_test_run, true))
    refute Map.has_key?(request, :pipeline_result)

    assert %{summary: %{cache: %{status: "bypass", reason: "test_run"}}} =
             outcome_of(applied, "rc")
  end

  test "a Store invalidate may name the step", %{tenant: t} do
    invalidate = %{
      "id" => "drop",
      "plugin" => "store",
      "settings" => %{"operation" => "invalidate", "cache" => "rc"}
    }

    assert {:ok, _sections} =
             FlowCheck.check(
               %{
                 "before" => [cache(), invalidate],
                 "implementation" => upstream(),
                 "after" => [close()]
               },
               %{}
             )

    _ = t
  end

  test "a preview's Clear empties the store of the pipeline's response caches", %{tenant: t} do
    p = pipeline(t, [cache()], [close()])
    {request, applied} = request_side(p)
    response_back(p, request, applied)
    assert {%{pipeline_result: %{answered_by: "cache"}}, _} = request_side(p)

    sections = %{before: [cache()], implementation: upstream(), after: [close()]}

    assert [%{id: "rc", ref: {:private, "p", _version, "rc"}}] =
             caches = ResponseCacheStores.caches(t, "p", sections)

    assert {:ok, 1} = ResponseCacheStores.clear(t, caches)

    {again, _applied} = request_side(p)
    refute Map.has_key?(again, :pipeline_result)
  end

  describe "the save checks" do
    defp check(sections), do: FlowCheck.check(sections, %{})

    test "it pairs with a Close like a guard" do
      assert {:ok, _sections} =
               check(%{
                 "before" => [cache()],
                 "implementation" => upstream(),
                 "after" => [close()]
               })

      assert {:error, errors} = check(%{"before" => [cache()], "implementation" => upstream()})
      assert inspect(errors) =~ "Response cache rc: its Close is missing from After"

      assert {:error, errors} =
               check(%{"implementation" => upstream(), "after" => [cache(), close()]})

      assert inspect(errors) =~ "a Response cache step stands in Before only"
    end

    test "its init refuses a bad bound, limit or rule rather than dropping it" do
      for {settings, message} <- [
            {%{"ttl" => -1}, "ttl must be"},
            {%{"ttl" => "an hour"}, "ttl must be"},
            {%{"wait_ms" => 1.5}, "wait_ms must be"},
            {%{"limits" => %{"max_entries" => "ten"}}, "limits.max_entries"},
            {%{"limits" => %{"max_rows" => 10}}, "limits.max_rows is not a setting"},
            {%{"response" => %{"statuses" => [200, 999]}}, "response.statuses"},
            {%{"response" => %{"statuses" => "200"}}, "response.statuses"},
            {%{"response" => %{"cache_authorized" => "yes"}}, "response.cache_authorized"}
          ] do
        assert {:error, errors} = ResponseCache.init(settings)
        assert inspect(errors) =~ message, "#{inspect(settings)}: #{inspect(errors)}"
      end

      assert {:ok, %{ttl: 60}} = ResponseCache.init(%{"ttl" => 60})
      # A string of digits is its number.
      assert {:ok, %{ttl: 60}} = ResponseCache.init(%{"ttl" => "60"})

      # A save says it once, though both the init and the flow check see it.
      assert {:error, errors} =
               check(%{
                 "before" => [cache(%{"ttl" => -1})],
                 "implementation" => upstream(),
                 "after" => [close()]
               })

      assert length(Regex.scan(~r/ttl must be/, inspect(errors))) == 1, inspect(errors)
    end

    test "its settings are checked as a container's" do
      for {settings, message} <- [
            {%{"ttl" => -1}, "ttl must be"},
            {%{"key" => "${body}"}, "cannot read the body"},
            {%{"response" => %{"statuses" => []}}, "response.statuses"},
            {%{"store" => "no spaces allowed"}, "store must be a store name"},
            {%{"on_miss" => "later"}, "on_miss must be run or fail"},
            {%{"store_when" => [%{"type" => "body", "value" => "x"}]}, "store_when"}
          ] do
        assert {:error, errors} =
                 check(%{
                   "before" => [cache(settings)],
                   "implementation" => upstream(),
                   "after" => [close()]
                 }),
               inspect(settings)

        assert inspect(errors) =~ message, "#{inspect(settings)}: #{inspect(errors)}"
      end

      continue = Map.put(cache(), "on_error", "continue")

      assert {:error, errors} =
               check(%{
                 "before" => [continue],
                 "implementation" => upstream(),
                 "after" => [close()]
               })

      assert inspect(errors) =~ "takes no other on_error"
    end

    test "no step above its Close works on the body" do
      body_step = %{
        "id" => "rewrite",
        "plugin" => "transform",
        "settings" => %{"actions" => [%{"action" => "append", "value" => "!"}]}
      }

      assert {:error, errors} =
               check(%{
                 "before" => [cache()],
                 "implementation" => upstream(),
                 "after" => [body_step, close()]
               })

      assert inspect(errors) =~ "works on the response body above the Close"

      assert {:ok, _sections} =
               check(%{
                 "before" => [cache()],
                 "implementation" => upstream(),
                 "after" => [close(), body_step]
               })
    end

    test "a cache after a throttle is warned about" do
      throttle = %{"id" => "t", "plugin" => "throttle", "settings" => %{"max_concurrent" => 2}}

      assert {:ok, _sections, warnings} =
               FlowCheck.check_with_warnings(
                 %{
                   "before" => [throttle, cache()],
                   "implementation" => upstream(),
                   "after" => [close(), close("t")]
                 },
                 %{}
               )

      assert Enum.any?(warnings, &(&1 =~ "put the Response cache step first"))
    end
  end
end
