defmodule AlterneraProxy.Plugins.RateLimitTest do
  @moduledoc """
  The Rate limit step (`Plugins.RateLimit`): its settings, a key template
  resolved per request (`${caller.key}` by default), the refusal
  `rate_limited` with status 429 and `Retry-After`, a bucket of the step's
  own, and a dry run and a pipeline test that count nothing.
  """
  use ExUnit.Case, async: false

  alias AlterneraProxy.Pipelines.ErrorAnswer
  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.Runner.Error
  alias AlterneraProxy.Plugins.RateLimit
  alias AlterneraProxy.Proxy.CallerLimits.Rate

  setup do
    tenant = "rate-limit-#{System.unique_integer([:positive])}"
    on_exit(fn -> Rate.forget(&match?({^tenant, _, _}, &1)) end)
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
      assert {:ok, %{rate: %{requests: 5, per_seconds: 60, burst: 5}, key: "${caller.key}"}} =
               RateLimit.init(%{"requests" => 5, "per_seconds" => 60})

      assert {:ok, %{rate: %{burst: 9}, key: "${var.tenant}"}} =
               RateLimit.init(%{
                 "requests" => "5",
                 "per_seconds" => 60,
                 "burst" => 9,
                 "key" => "${var.tenant}"
               })

      assert {:error, ["requests is required"]} = RateLimit.init(%{"per_seconds" => 1})
      assert {:error, [_]} = RateLimit.init(%{"requests" => 0, "per_seconds" => 1})
      assert {:error, [_]} = RateLimit.init(%{"requests" => 1, "per_seconds" => 3601})

      assert {:error, ["unknown Rate limit setting(s): name"]} =
               RateLimit.init(%{"requests" => 1, "per_seconds" => 1, "name" => "x"})
    end

    test "the schema names every key init takes" do
      assert Enum.map(RateLimit.settings_schema(), & &1.key) == ~w(requests per_seconds burst key)
      assert RateLimit.raises(%{}) == ["rate_limited"]

      assert RateLimit.describe(%{"requests" => 10, "per_seconds" => 1, "burst" => 20}) ==
               "Rate limit: 10 per 1 s, burst 20 per ${caller.key}"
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
    opts = %{rate: %{requests: 1, per_seconds: 60, burst: 1}, key: "k"}
    context = %{tenant_id: ctx.tenant, pipeline_id: "p", step: "limit"}

    for _ <- 1..3 do
      assert {:cont, %{}} = RateLimit.request(%{}, opts, Map.put(context, :dry_run?, true))
      assert {:cont, %{}} = RateLimit.request(%{}, opts, Map.put(context, :test_run?, true))
    end

    assert {:cont, %{}} = RateLimit.request(%{}, opts, context)

    assert {:error, "rate_limited", _message, %{status: 429}} =
             RateLimit.request(%{}, opts, context)
  end
end
