defmodule Alternera.Plugins.RateLimitTest do
  @moduledoc """
  The Rate limit step (`Plugins.RateLimit`): its settings, a key template
  resolved per request (`${client.ref}` by default), the refusal
  `rate_limited` with status 429 and `Retry-After`, a bucket of the step's
  own, and a dry run and a pipeline test that count nothing.
  """
  use ExUnit.Case, async: true

  alias Alternera.Pipelines.ErrorAnswer
  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.Runner.Error
  alias Alternera.Plugin.CallAdapter
  alias Alternera.Plugin.Test, as: PluginTest
  alias Alternera.Plugins.RateLimit
  alias Alternera.Proxy.ClientLimits.Rate

  setup do
    tenant = "rate-limit-#{System.unique_integer([:positive])}"
    on_exit(fn -> Rate.forget({tenant, :_, :_}) end)
    {:ok, tenant: tenant}
  end

  defp request(path, headers \\ []),
    do: %{
      method: "GET",
      host: "h",
      url: "http://h" <> path,
      path: path,
      headers: headers,
      id: "e"
    }

  defp pipeline(tenant, settings, id \\ "p") do
    step = %{"id" => "limit", "plugin" => "rate_limit", "settings" => settings}

    %{id: id, name: id, tenant_id: tenant, priority: 100}
    |> Map.merge(
      Runner.prepare(%{on_receive: [step], continue: false}, %{
        tenant_id: tenant,
        pipeline_id: id,
        pipeline_name: id
      })
    )
  end

  defp cascade(pipeline, request) do
    {request, one, _continue?} = Runner.cascade_step(pipeline, request)
    {request, _applied} = Runner.finish_cascade(request, [one])
    Map.get(request, :pipeline_result) || %{status: :passed}
  end

  describe "settings" do
    test "requests and per_seconds are required; burst and key default" do
      assert {:ok, %{rate: %{requests: 5, per_seconds: 60, burst: 5}, key: "${client.ref}"}} =
               RateLimit.init(%{"requests" => 5, "per_seconds" => 60})

      assert {:ok, %{rate: %{burst: 9}, key: "${var.tenant}"}} =
               RateLimit.init(%{
                 "requests" => 5,
                 "per_seconds" => 60,
                 "burst" => 9,
                 "key" => "${var.tenant}"
               })

      # Required, but configurable: the runner fails the step
      # `not_configured` when it is still empty after the fill.
      assert {:ok, %{rate: %{requests: nil}}} = RateLimit.init(%{"per_seconds" => 1})
      assert {:error, [_]} = RateLimit.init(%{"requests" => 0, "per_seconds" => 1})
      assert {:error, [_]} = RateLimit.init(%{"requests" => 1, "per_seconds" => 3601})

      # A string of digits is its number, as stored steps may hold it.
      assert {:ok, %{rate: %{requests: 5, per_seconds: 1}}} =
               RateLimit.init(%{"requests" => " 5", "per_seconds" => "1"})

      assert {:error, ["requests must be a whole number from 1 to 1000000"]} =
               RateLimit.init(%{"requests" => "five", "per_seconds" => 1})

      assert {:error, ["name is not a setting"]} =
               RateLimit.init(%{"requests" => 1, "per_seconds" => 1, "name" => "x"})
    end

    test "the schema names every key init takes" do
      assert Enum.map(RateLimit.settings_schema(), & &1.key) == ~w(requests per_seconds burst key)
      assert RateLimit.raises(%{}) == [{"rate_limited", 429}]

      assert RateLimit.describe(%{"requests" => 10, "per_seconds" => 1, "burst" => 20}) ==
               "Rate limit: 10 per 1 s, burst 20 per ${client.ref}"

      # A rate left to a Configuration step.
      assert RateLimit.describe(%{"key" => "${client_ip}"}) ==
               "Rate limit per ${client_ip}, the rate from Configuration"

      # Half a rate: the part set is shown, the other named as Configuration's.
      assert RateLimit.describe(%{"requests" => 10}) ==
               "Rate limit: 10 requests per ${client.ref}, the period from Configuration"

      assert RateLimit.describe(%{"per_seconds" => 60}) ==
               "Rate limit per 60 s per ${client.ref}, the requests from Configuration"
    end
  end

  test "over the rate: rate_limited, 429 with Retry-After; keys count apart", ctx do
    p = pipeline(ctx.tenant, %{"requests" => 1, "per_seconds" => 60, "key" => "${path}"})

    assert %{status: status} = first = cascade(p, request("/a"))
    refute status == :error, inspect(Map.get(first, :error))

    assert %{status: :error, error: %Error{type: "rate_limited", status: 429} = error} =
             cascade(p, request("/a"))

    assert error.retry_after_ms in 59_000..60_000
    answer = ErrorAnswer.build(error, :none, "req", "application/json")
    assert answer.status == 429
    assert {"Retry-After", "60"} in answer.headers

    assert %{status: other} = second = cascade(p, request("/b"))
    refute other == :error, inspect(Map.get(second, :error))

    # Another pipeline's step has its own count.
    assert %{status: elsewhere} =
             cascade(
               pipeline(
                 ctx.tenant,
                 %{"requests" => 1, "per_seconds" => 60, "key" => "${path}"},
                 "q"
               ),
               request("/a")
             )

    refute elsewhere == :error
  end

  test "a dry run and a pipeline test count nothing", ctx do
    step =
      PluginTest.step!(RateLimit, %{"requests" => 1, "per_seconds" => 60, "key" => "k"})

    context =
      PluginTest.context(%{
        tenant_id: ctx.tenant,
        pipeline_id: "p",
        step: "limit",
        phase: :request,
        side: :request
      })

    run = fn context -> PluginTest.run_step(step, :request, %{}, context) end

    for _ <- 1..3 do
      assert {:cont, %{}, _} = run.(Map.put(context, :dry_run?, true))
      assert {:cont, %{}, _} = run.(Map.put(context, :test_run?, true))
    end

    assert {:cont, %{}, _} = run.(context)

    assert {:error, "rate_limited", _message, %{status: 429, retry_after_ms: 60_000}} =
             run.(context)
  end

  test "settings carry on_refusal: skip_to_after answers the refusal at once" do
    assert {:ok, _opts} =
             CallAdapter.init(RateLimit, %{
               "requests" => 1,
               "per_seconds" => 1,
               "on_refusal" => "skip_to_after"
             })

    assert RateLimit.raises(%{"requests" => 1, "on_refusal" => "skip_to_after"}) == []
    assert RateLimit.raises(%{"requests" => 1}) == [{"rate_limited", 429}]
  end

  test "an empty key, or none, counts by the client's key" do
    for settings <- [%{"key" => ""}, %{}] do
      settings = Map.merge(%{"requests" => 1, "per_seconds" => 60}, settings)
      assert {"${client.ref}", :plain} in RateLimit.templates(settings)
    end

    assert RateLimit.exchange_templates(%{"requests" => 1, "key" => "${path}"}) == [
             {"key", "${path}"}
           ]
  end
end
