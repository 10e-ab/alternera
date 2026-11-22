defmodule AlterneraProxy.Pipelines.CompiledPayloadShapeTest do
  @moduledoc """
  A compiled pipelines module returns each matched pipeline in the shape
  interpreted evaluation produces, which `Pipelines.Evaluator` passes
  through. A module compiled before that, still active until the tenant
  recompiles, returns `pipeline_id`/`pipeline_name`; the evaluator rebuilds
  that payload into the same shape.

  Since 044 the compiler derives its clause heads from
  `AlterneraProxy.Matching.heads/3` instead of its own `*_head` functions;
  the last block pins that it still bakes every fact it baked before.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Matching
  alias AlterneraProxy.PipelineFactory
  alias AlterneraProxy.Pipelines

  @shape_keys [
    :access_groups,
    :access_proxy_users,
    :access_scopes,
    :body_conditions,
    :body_max_bytes,
    :cache_version,
    :context,
    :deadline_ms,
    :directives,
    :failure_log_level,
    :flow,
    :handle_steps,
    :id,
    :inner_parameters,
    :name,
    :on_error,
    :outer_fills,
    :over_limit,
    :priority,
    :request_body_index,
    :response_body_index,
    :result,
    :revision,
    :step_outcomes,
    :tenant_id
  ]

  setup do
    Licensing.put_test_override(:features, %{configuration_plugin: true})
    on_exit(fn -> Licensing.delete_test_override(:features) end)
    :ok
  end

  defp request do
    %{
      method: "GET",
      path: "/api/items",
      host: "shape.example.com",
      headers: %{"host" => "shape.example.com"},
      query_string: "",
      scheme: "http",
      port: 80
    }
  end

  defp stored_pipeline do
    %{
      "id" => Ecto.UUID.generate(),
      "name" => "shape",
      "enabled" => true,
      "priority" => 10,
      "host_pattern" => "shape.example.com",
      "conditions" => [%{"type" => "path", "operator" => "starts_with", "pattern" => "/api"}],
      "before" =>
        PipelineFactory.steps_from(%{
          request_transformations: [%{"type" => "headers", "add" => %{"X-Shape" => "1"}}],
          metadata: %{"timeout_ms" => 1_500}
        })
        |> PipelineFactory.sections_from()
        |> Map.fetch!(:on_receive),
      "implementation" => [%{"id" => "upstream", "type" => "upstream"}]
    }
  end

  test "a compiled wrapper carries its inner parameters and an endpoint what it fills (spec 059 Q10)" do
    tenant = Ecto.UUID.generate()
    call = %{"name" => "region", "required" => false, "type" => "text", "kind" => "input"}

    inner_parameters = [
      %{"name" => "health", "required" => true, "type" => "json", "kind" => "inner"}
    ]

    wrapper =
      stored_pipeline()
      |> Map.merge(%{
        "id" => Ecto.UUID.generate(),
        "name" => "wrapper",
        "priority" => 5,
        "before" => [],
        "parameters" => [call | inner_parameters],
        "implementation" => [%{"id" => "next", "type" => "continue"}]
      })

    fill = %{
      "id" => "fill",
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => "return {ok = true}",
        "targets" => [%{"output" => "body", "to" => %{"in" => "outer", "name" => "health"}}]
      }
    }

    endpoint = Map.put(stored_pipeline(), "before", [fill])

    {:ok, result} =
      Pipelines.Compiler.compile_pipelines(tenant, [wrapper, endpoint], version: 1)

    {_request, [outer, inner]} = result.module_name.evaluate_cascade(request())

    assert outer.inner_parameters == inner_parameters
    assert outer.outer_fills == []
    assert inner.inner_parameters == []
    assert inner.outer_fills == ["health"]
    refute Map.has_key?(outer, :expects)
    refute Map.has_key?(inner, :provides)
  end

  test "a compiled pipeline carries the context it declares (spec 063)" do
    wrapper =
      stored_pipeline()
      |> Map.merge(%{
        "context" => [%{"name" => "request_id"}],
        "implementation" => [%{"id" => "next", "type" => "continue"}]
      })

    {:ok, result} =
      Pipelines.Compiler.compile_pipelines(Ecto.UUID.generate(), [wrapper], version: 1)

    {_request, [compiled]} = result.module_name.evaluate_cascade(request())

    assert compiled.context == [
             %{"name" => "request_id", "type" => "text", "description" => ""}
           ]
  end

  test "a module compiled now returns the evaluator's shape, passed through as it is" do
    tenant = Ecto.UUID.generate()
    pipeline = stored_pipeline()
    {:ok, result} = Pipelines.Compiler.compile_pipelines(tenant, [pipeline], version: 1)

    {_request, [matched]} = result.module_name.evaluate_cascade(request())

    # A module compiled now also says how long its search took.
    assert is_integer(matched.match_ns)
    assert matched |> Map.delete(:match_ns) |> Map.keys() |> Enum.sort() == @shape_keys
    assert matched.id == pipeline["id"]
    assert matched.name == "shape"
    assert matched.directives == %{timeout_ms: 1_500}

    {:ok, tracked, [applied]} =
      Pipelines.Evaluator.evaluate(request(), tenant, nil, compiled_version_override: 1)

    assert tracked.pipeline_evaluation_mode == :compiled
    assert tracked.headers["X-Shape"] == "1"
    assert tracked.directives == %{timeout_ms: 1_500}
    # The same but for the time each step and the search took, which every
    # run measures anew.
    assert applied |> Map.drop([:execution_data]) |> untimed() == untimed(matched)
    assert Enum.all?(applied.step_outcomes, &is_integer(&1.time_us))
  end

  # The client IP condition is checked in the clause body, so a miss resumes
  # the walk at the second pipeline (a head of its own) through
  # `try_pipeline`; both answer with the
  # answer from `pipeline_match/1`, which the source writes once.
  test "the payload is written once and answers both do_match and the resumed walk" do
    tenant = Ecto.UUID.generate()
    client_ip = %{"type" => "client_ip", "operator" => "starts_with", "value" => "10."}

    first =
      stored_pipeline()
      |> Map.update!("conditions", &(&1 ++ [client_ip]))
      |> Map.put("name", "payload-once-first")

    second =
      stored_pipeline()
      |> Map.merge(%{
        "id" => Ecto.UUID.generate(),
        "name" => "payload-once-second",
        "priority" => 20,
        "host_pattern" => "*",
        "conditions" => []
      })

    {:ok, result} = Pipelines.Compiler.compile_pipelines(tenant, [first, second], version: 1)

    from_ten = Map.put(request(), :client_ip, "10.0.0.1")
    assert {_request, [%{id: id}]} = result.module_name.evaluate_cascade(from_ten)
    assert id == first["id"]

    other = Map.put(request(), :client_ip, "192.168.0.1")
    assert {_request, [%{id: id}]} = result.module_name.evaluate_cascade(other)
    assert id == second["id"]

    assert result.source =~ "defp try_pipeline("

    for name <- ["payload-once-first", "payload-once-second"] do
      assert length(Regex.scan(~r/[^_]name: "#{name}"/, result.source)) == 1
    end
  end

  test "a module compiled before the change still evaluates: its payload is rebuilt" do
    tenant = Ecto.UUID.generate()
    pipeline = stored_pipeline()
    module = Pipelines.Compiler.module_name_for_tenant(tenant, 3)
    # The flow prepared before a Rewrite step's opts carried `:prepared`.
    sections =
      pipeline
      |> Pipelines.Runner.prepare(%{tenant_id: tenant})
      |> update_in([:flow, :request], fn steps ->
        Enum.map(steps, fn step -> Map.update!(step, :opts, &Map.delete(&1, :prepared)) end)
      end)

    # The payload as the compiler used to emit it (`pipeline_id`,
    # `pipeline_name`, no `id`, `result` or `deadline_ms`), after the old
    # cascade merged in what the steps returned.
    old_payload =
      Map.merge(sections, %{
        pipeline_id: pipeline["id"],
        pipeline_name: "shape",
        tenant_id: tenant,
        priority: 10,
        body_conditions: false
      })

    Module.create(
      module,
      quote do
        # contracts/matching.md §5: a module without the current stamps
        # (matching semantics and plugin SDK major) is refused, a version
        # pin included. This test is about the payload rebuild, so the old
        # module carries both.
        def semantics_version, do: unquote(Matching.semantics_version())
        def plugin_sdk_version, do: unquote(AlterneraProxy.Plugin.sdk_version())

        def record_execution?, do: true

        def evaluate_cascade(request) do
          payload = unquote(Macro.escape(old_payload))
          result = Pipelines.Runner.run_request(payload, request)

          {result.message,
           [Map.merge(payload, %{directives: result.directives, step_outcomes: result.outcomes})]}
        end
      end,
      Macro.Env.location(__ENV__)
    )

    {:ok, tracked, [applied]} =
      Pipelines.Evaluator.evaluate(request(), tenant, nil, compiled_version_override: 3)

    assert tracked.pipeline_evaluation_mode == :compiled
    assert tracked.headers["X-Shape"] == "1"
    assert tracked.directives == %{timeout_ms: 1_500}

    assert applied |> Map.keys() |> Enum.sort() == @shape_keys
    assert applied.id == pipeline["id"]
    assert applied.name == "shape"
    assert applied.directives == %{timeout_ms: 1_500}

    assert [
             %{path: "before/0", outcome: :applied},
             %{path: "before/1", outcome: :applied}
           ] = applied.step_outcomes
  end

  # contracts/matching.md §3 + §6: the compiler bakes at least what it baked
  # before switching to heads/3 — method exact, path equals, host exact,
  # header equals and query equals — so a pipeline made only of those leaves
  # nothing for the interpreted matcher.
  describe "heads/3 bakes today's facts" do
    defp baked_request(overrides \\ %{}) do
      Map.merge(
        %{
          method: "GET",
          path: "/api/items",
          host: "shape.example.com",
          headers: %{"host" => "shape.example.com", "x-token" => "secret"},
          query_string: "q=1",
          scheme: "https",
          port: 443
        },
        overrides
      )
    end

    test "a fully bakeable pipeline has no residual check" do
      pipeline =
        Map.merge(stored_pipeline(), %{
          "host_pattern" => "Shape.Example.com",
          "conditions" => [
            %{"type" => "method", "value" => "get"},
            %{"type" => "path", "operator" => "equals", "pattern" => "/api/items"},
            %{"type" => "headers", "pattern" => "X-Token", "value" => "secret"},
            %{"type" => "query", "name" => "q", "operator" => "equals", "value" => "1"}
          ]
        })

      {:ok, result} =
        Pipelines.Compiler.compile_pipelines(Ecto.UUID.generate(), [pipeline], version: 1)

      # Every condition and the host are proven by the clause head.
      refute result.source =~ "Pipelines.Matcher.compiled_conditions_match?"
      refute result.source =~ "Pipelines.Matcher.compiled_pipeline_matches?"
      refute result.source =~ "Pipelines.Matcher.compiled_host_matches?"

      mod = result.module_name

      assert {_request, [%{id: id}]} = mod.evaluate_cascade(baked_request())
      assert id == pipeline["id"]

      # Each baked fact still rejects on its own.
      for miss <- [
            %{method: "POST"},
            %{path: "/api/other"},
            %{
              host: "other.example.com",
              headers: %{"host" => "other.example.com", "x-token" => "secret"}
            },
            %{headers: %{"host" => "shape.example.com", "x-token" => "wrong"}},
            %{query_string: "q=2"}
          ] do
        assert mod.evaluate_cascade(baked_request(miss)) == nil,
               "expected no match for #{inspect(miss)}"
      end
    end

    test "a leading-slash-free path pattern is baked the same way" do
      pipeline =
        Map.merge(stored_pipeline(), %{
          "conditions" => [%{"type" => "path", "operator" => "starts_with", "pattern" => "api"}]
        })

      {:ok, result} =
        Pipelines.Compiler.compile_pipelines(Ecto.UUID.generate(), [pipeline], version: 1)

      refute result.source =~ "Pipelines.Matcher.compiled_conditions_match?"
      assert {_request, [_]} = result.module_name.evaluate_cascade(baked_request())
      assert result.module_name.evaluate_cascade(baked_request(%{path: "/other"})) == nil
    end
  end

  defp untimed(pipeline),
    do:
      pipeline
      |> Map.delete(:match_ns)
      |> Map.update!(
        :step_outcomes,
        &Enum.map(&1, fn out -> Map.drop(out, [:time_us, :reductions]) end)
      )
end
