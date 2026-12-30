defmodule Alternera.Testing.ScenarioMaskingTest do
  @moduledoc """
  A scenario execution keeps, for each request step, what the exchange held:
  headers, query params, bodies and what the assertions compared. The
  JSON:API and the MCP tools served them as stored to a caller who reads
  recorded values masked.
  """
  use AlterneraWeb.ConnCase, async: true

  alias Alternera.Accounts.ApiKey
  alias Alternera.Mcp.TestingTools
  alias Alternera.SystemActor
  alias Alternera.TestHelpers
  alias Alternera.Testing.Scenario
  alias Alternera.Testing.ScenarioExecution
  alias Alternera.Testing.ScenarioMasking

  @secret "sup3r-s3cret-value"
  @bearer "Bearer abc123"

  setup do
    TestHelpers.set_feature_flag(:scenarios_enabled, true)

    tenant =
      TestHelpers.create_tenant(%{
        mask_headers: ["authorization"],
        mask_query_params: ["token"],
        mask_body_patterns: ["client_secret=[^&\\s]*"]
      })

    Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    system = [actor: SystemActor.new(), tenant: tenant.id]

    scenario =
      Ash.create!(
        Scenario,
        %{
          tenant_id: tenant.id,
          name: "masked",
          steps: [%{"order" => 1, "step_type" => "wait", "duration_ms" => 1}]
        },
        system
      )

    reason = "Header 'authorization': expected 'Bearer other', got '#{@bearer}'"

    step = %{
      step_order: 1,
      step_type: "run_request",
      result: :failure,
      error_message: reason,
      details: %{
        target_url: "https://idp.example.com/t?token=#{@secret}",
        request_headers: %{"authorization" => @bearer, "accept" => "text/plain"},
        query_params: %{"token" => @secret},
        request_body: "client_secret=#{@secret}",
        response_headers: %{"authorization" => @bearer},
        response_body: "client_secret=#{@secret}",
        status_code: 200,
        assertion_results: %{
          "assertions" => [
            %{
              "assertion_type" => "response_header",
              "passed" => false,
              "expected" => "Bearer other",
              "actual" => @bearer,
              "reason" => reason
            }
          ]
        }
      }
    }

    execution =
      Ash.create!(
        ScenarioExecution,
        %{
          tenant_id: tenant.id,
          scenario_id: scenario.id,
          execution_result: :failure,
          started_at: DateTime.utc_now(),
          step_results: [step],
          failure_reason: reason
        },
        system
      )

    %{tenant: tenant, execution: execution, step: step}
  end

  defp secret?(text), do: text =~ @secret or text =~ "abc123"

  defp get_as(ctx, role, path) do
    user = TestHelpers.create_user(%{})
    TestHelpers.create_membership(user, ctx.tenant, to_string(role))

    key =
      Ash.create!(
        ApiKey,
        %{
          user_id: user.id,
          name: "key #{System.unique_integer([:positive])}",
          role: role,
          expires_at: DateTime.add(DateTime.utc_now(), 1, :day)
        },
        authorize?: false
      )

    ctx.conn
    |> put_req_header("authorization", "Bearer #{key.__metadata__[:plaintext_api_key]}")
    |> put_req_header("content-type", "application/vnd.api+json")
    |> get("/api/json/tenants/#{ctx.tenant.id}" <> path)
  end

  test "the JSON:API masks a step's recorded values for who reads masked", ctx do
    for path <- ["/scenario-executions", "/scenario-executions/#{ctx.execution.id}"] do
      masked = get_as(ctx, :log_viewer, path)
      assert masked.status == 200
      assert masked.resp_body =~ "text/plain"
      refute secret?(masked.resp_body), "#{path}: #{masked.resp_body}"

      assert secret?(get_as(ctx, :tenant_admin, path).resp_body)
    end
  end

  test "what is masked cannot be filtered or sorted on, nor reached from a scenario", ctx do
    ctx.execution
    |> Map.take([:tenant_id, :scenario_id, :execution_result, :started_at])
    |> Map.put(:failure_reason, "A reason that sorts first")
    |> then(&Ash.create!(ScenarioExecution, &1, actor: SystemActor.new(), tenant: ctx.tenant.id))

    ids = fn query ->
      ctx
      |> get_as(:log_viewer, "/scenario-executions" <> query)
      |> json_response(200)
      |> Map.fetch!("data")
      |> Enum.map(& &1["id"])
    end

    # Neither is applied: a right guess and a wrong one, and either order,
    # answer alike.
    all = ids.("")
    assert length(all) == 2

    for query <- [
          "?filter[failure_reason][contains]=abc123",
          "?filter[failure_reason][contains]=not-the-secret",
          "?sort=failure_reason",
          "?sort=-failure_reason"
        ],
        do: assert(ids.(query) == all, query)

    answer = get_as(ctx, :log_viewer, "/scenarios?fields[scenario]=executions")
    assert answer.status == 400
    refute secret?(answer.resp_body)
  end

  test "the MCP tool masks them too", ctx do
    for {role, shown?} <- [log_viewer: false, tenant_admin: true] do
      {:ok, answer} =
        TestingTools
        |> Ash.ActionInput.for_action(:list_scenario_executions, %{},
          actor: TestHelpers.member_with_key(ctx.tenant, role),
          tenant: ctx.tenant.id
        )
        |> Ash.run_action()

      assert answer.count == 1
      assert secret?(inspect(answer, limit: :infinity, printable_limit: :infinity)) == shown?
    end
  end

  # `run_scenario` answers with the record of its last write, whose steps
  # have atom keys; a row read back has strings.
  test "steps are masked with atom keys and with strings", ctx do
    fresh = %{ctx.execution | step_results: [ctx.step]}
    stored = %{fresh | step_results: [ctx.step |> Jason.encode!() |> Jason.decode!()]}

    for execution <- [fresh, stored] do
      masked = ScenarioMasking.mask(execution, ctx.tenant.id)
      refute secret?(inspect(masked, limit: :infinity, printable_limit: :infinity))
      assert ScenarioMasking.mask(execution, :unmasked) == execution
    end
  end
end
