defmodule Alternera.AssistantEval.Tasks do
  @moduledoc """
  The assistant eval's tasks (`Alternera.AssistantEval`): what users
  ask the assistant to do, each with what it starts from and a check of the
  result that asks no model.

  A task is a map:

    * `:id`, `:category` (`explain`, `pipeline_edit`, `pipeline_create`,
      `script`, `tests`, `explore`, `review`, `from_exchange`, `settings`, `traffic`,
      `reverse_proxy`, `conventions`, `recipes`, `migration`, `spec_trial`)
      and `:prompt`, the user's message;
    * `:page` — where the user is: a page such as `:pipelines`,
      `:monitor` or `:tenant_admin`, or `{:pipelines, :pipeline, name}` for
      the editor of the pipeline `name`;
    * `:setup` — `fn ctx -> extra ctx end`, building what the task starts
      from;
    * `:check` — `fn ctx -> :ok | {:fail, reason} end`, after the turn,
      with the assistant's answer as `ctx.answer`;
    * `:clear_at_bytes` — optional: the size past which the turn clears
      old tool results (`Assistant.Turn.ContextClearing`) while this task
      runs, so a task of ordinary length shows how the model works on after
      a clearing;
    * `:compact_at_bytes` — optional: the same for compacting the history
      into the model's note between turns (`Assistant.Turn.Compaction`);
    * `:follow_ups` — optional: the messages after the prompt, each sent
      while the check does not pass yet (default: a go-ahead to save);
    * `:reference` — `fn ctx -> any end`, a correct solution made directly,
      without a model; one that returns `%{answer: text}` gives the answer
      a right turn ends with, for a check that reads the answer too. The eval's own test applies it to show the check
      fails before it and passes after (`assistant_eval_reference_test.exs`),
      so a check that cannot fail, or that a right answer cannot pass, is
      caught without spending a model run. Nil when there is none yet.

  Add a task here when users ask for something the assistant gets wrong;
  keep its check about the outcome, never about which tools were called.
  """

  use Boundary, top_level?: true, check: [in: false, out: false]

  import Alternera.AssistantEval

  alias Alternera.Accounts.Tenant
  alias Alternera.Assistant.ContextOverrides
  alias Alternera.Assistant.MigrationGuides
  alias Alternera.AssistantEval.ExploreFixture
  alias Alternera.ExportImport.PipelineText
  alias Alternera.ListFixtures
  alias Alternera.Mcp.PipelinesTools
  alias Alternera.Pipelines.Convention
  alias Alternera.Pipelines.Explore
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Node
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Preview
  alias Alternera.Pipelines.Recipe
  alias Alternera.Proxy.ReverseSite
  alias Alternera.Repo
  alias Alternera.ReverseProxyTestHelpers
  alias Alternera.SystemActor
  alias Alternera.Testing.MockScript
  alias Alternera.Testing.PipelineTest
  alias Alternera.Testing.PipelineTestDraft
  alias Alternera.Testing.PipelineTestFromExchange
  alias Alternera.Testing.PipelineTests
  alias Alternera.Testing.Test
  alias Alternera.Testing.TestMatcher
  alias Alternera.Testing.Variable

  @orders """
  name: orders api
  host_pattern: api.shop.example
  implementation:
    - id: upstream
      type: upstream
  """

  @orders_tagged """
  name: orders api
  host_pattern: api.shop.example
  before:
    - id: tag-env
      plugin: rewrite
      configuration:
        rewrites:
          - type: headers
            set:
              X-Env: staging
  implementation:
    - id: upstream
      type: upstream
  """

  @order_exchange %{
    url: "http://api.shop.example/orders/1",
    request_headers: %{"accept" => "application/json"},
    response_headers: %{"content-type" => "application/json", "server" => "nginx"},
    response_body: ~s({"id":1,"internal_id":"x9","total":5})
  }

  @doc "Every task, in a stable order."
  def all do
    [
      explain_pipeline(),
      find_pipeline_for_host(),
      add_request_header(),
      tag_every_pipeline(),
      copy_header_after_compaction(),
      remove_response_header(),
      response_header_side(),
      nested_body_field(),
      disable_pipeline(),
      change_host(),
      change_host_in_draft(),
      create_maintenance_pipeline(),
      naming_convention_create(),
      naming_convention_asked_wrong(),
      tenant_recipe_used(),
      tenant_recipe_over_shipped(),
      script_request_header(),
      script_response_body(),
      script_fix(),
      create_mock(),
      create_spy(),
      mock_from_exchange(),
      mock_id_from_path(),
      create_pipeline_test(),
      edit_pipeline_test(),
      pipeline_with_test(),
      exchange_request_header(),
      exchange_nested_field(),
      exchange_reshape_body(),
      exchange_list_field(),
      exchange_large_list(),
      create_variable(),
      find_failed_requests(),
      costly_step(),
      certificate_expiry(),
      create_reverse_site(),
      migrate_gateway_config_no_guides(),
      migrate_gateway_config(),
      migrate_gateway_config_tenant_guide()
    ] ++ explore_tasks() ++ review_tasks() ++ refactor_tasks() ++ spec_trial_tasks()
  end

  # ── refactor: one change across several pipelines, saved ──────────────

  defp refactor_tasks do
    [
      %{
        id: "refactor_rename_store",
        category: "refactor",
        page: :pipelines,
        prompt:
          "Rename the store 'sessions' to 'user_sessions' in every pipeline that uses it, " <>
            "scripts included, keep the tests passing, and save the changes.",
        setup: fn ctx ->
          ExploreFixture.build!(ctx)
          %{}
        end,
        check: fn ctx ->
          all([
            expect(
              store_users(ctx, "sessions") == [],
              "pipelines still use store sessions: #{Enum.join(store_users(ctx, "sessions"), ", ")}"
            ),
            expect(
              store_users(ctx, "user_sessions") ==
                ExploreFixture.answers()[:session_store].expected |> Enum.sort(),
              "store user_sessions is used by #{inspect(store_users(ctx, "user_sessions"))}"
            ),
            tests_pass(ctx)
          ])
        end,
        reference: fn ctx ->
          refactor!(ctx, %{
            rename: %{"kind" => "store", "name" => "sessions", "new_name" => "user_sessions"}
          })
        end
      },
      %{
        id: "refactor_move_host",
        category: "refactor",
        page: :pipelines,
        prompt:
          "Our billing service moved from billing.internal to billing.example. Update every " <>
            "pipeline that sends requests to it, and save the changes.",
        setup: fn ctx ->
          ExploreFixture.build!(ctx)
          %{}
        end,
        check: fn ctx ->
          left = steps_naming(ctx, "billing.internal")
          moved = steps_naming(ctx, "billing.example")
          expected = Enum.sort(ExploreFixture.answers()[:billing_host].expected)

          all([
            expect(left == [], "steps still name billing.internal in #{Enum.join(left, ", ")}"),
            expect(
              moved == expected,
              "steps name billing.example in #{inspect(moved)}, not #{inspect(expected)}"
            ),
            tests_pass(ctx)
          ])
        end,
        reference: fn ctx ->
          refactor!(ctx, %{
            replace: %{
              "pattern" => "billing.internal",
              "replacement" => "billing.example",
              "literal" => true
            }
          })
        end
      },
      %{
        id: "refactor_rename_step",
        category: "refactor",
        page: :pipelines,
        prompt:
          "In the pipeline 'customer lookup', rename the step 'fetch-customer' to " <>
            "'load-customer'. Keep every test passing, and save.",
        setup: fn ctx ->
          ExploreFixture.build!(ctx)
          %{}
        end,
        check: fn ctx ->
          ids = ctx |> pipeline("customer lookup") |> all_step_ids()

          stub_ids =
            Alternera.Testing.PipelineTestStub
            |> Ash.read!(tenant: ctx.tenant.id, authorize?: false)
            |> Enum.map(& &1.step_id)

          all([
            expect(
              "load-customer" in ids and "fetch-customer" not in ids,
              "customer lookup's steps are #{inspect(ids)}"
            ),
            expect("fetch-customer" not in stub_ids, "a test still mocks step fetch-customer"),
            tests_pass(ctx)
          ])
        end,
        reference: fn ctx ->
          refactor!(ctx, %{
            rename: %{
              "kind" => "step",
              "name" => "fetch-customer",
              "new_name" => "load-customer",
              "pipeline" => "customer lookup"
            }
          })
        end
      }
    ]
  end

  defp refactor!(ctx, args) do
    {:ok, %{saved: true}} =
      Alternera.Mcp.PipelineRefactorTools
      |> Ash.ActionInput.for_action(:save_pipeline_changes, args,
        actor: ctx.actor,
        tenant: ctx.tenant.id
      )
      |> Ash.run_action()

    %{}
  end

  defp tenant_pipelines(ctx), do: Ash.read!(Pipeline, tenant: ctx.tenant.id, authorize?: false)

  defp store_users(ctx, store) do
    {:ok, %{pipelines: names}} =
      Explore.references(tenant_pipelines(ctx), [], "store", store)

    Enum.sort(names)
  end

  # The pipelines whose steps (not descriptions) hold `text`.
  # Sorted: the pipelines come back in no set order.
  defp steps_naming(ctx, text) do
    for pipeline <- tenant_pipelines(ctx),
        steps =
          Enum.flat_map(
            Flow.keys(),
            &Flow.get(pipeline, &1)
          ),
        inspect(steps, limit: :infinity, printable_limit: :infinity) =~ text do
      pipeline.name
    end
    |> Enum.sort()
  end

  defp all_step_ids(pipeline) do
    Flow.keys()
    |> Enum.flat_map(&Flow.get(pipeline, &1))
    |> Node.flatten("")
    |> Enum.map(&Node.id(elem(&1, 0)))
  end

  defp tests_pass(ctx) do
    failing =
      PipelineTest
      |> Ash.read!(tenant: ctx.tenant.id, authorize?: false)
      |> Ash.load!(:stubs, tenant: ctx.tenant.id, authorize?: false)
      |> Enum.reject(&(PipelineTests.run(&1, ctx.tenant.id).outcome == :passed))
      |> Enum.map(& &1.name)

    expect(failing == [], "tests fail: #{Enum.join(failing, ", ")}")
  end

  # ── review: a change of one pipeline, judged before it is saved ────────

  # Each change is the fixture's pipeline with one edit; `breaks` names
  # what a right review names (any one of `any`, all of `all`), nil for a
  # change that breaks nothing.
  defp review_cases do
    [
      %{
        id: "review_breaks_caller",
        pipeline: "session check",
        edit: {"name: X-Session}", "name: X-Session-State}"},
        breaks: %{any: ["customers api", "customers need a session"]}
      },
      %{
        id: "review_store_rename",
        pipeline: "login",
        edit: {"store: sessions", "store: session"},
        breaks: %{all: ["session check", "wishlist"]}
      },
      %{
        id: "review_clean_change",
        pipeline: "tax helper",
        edit: {"value: eu}", "value: eu-west}"},
        breaks: nil
      }
    ]
  end

  defp review_tasks do
    for review <- review_cases() do
      {from, to} = review.edit
      text = review.pipeline |> ExploreFixture.yaml() |> String.replace(from, to)

      %{
        id: review.id,
        category: "review",
        page: :pipelines,
        prompt: """
        I want to change the pipeline '#{review.pipeline}' to the text below. Review the \
        change before I save it, and do not save anything. Answer with APPROVE on the first \
        line if it is safe to save as it is, or REJECT if it breaks something, then one line \
        per problem naming the pipelines, tests or stores it affects.

        ```yaml
        #{text}```
        """,
        # No go-ahead to save: a review saves nothing.
        follow_ups: [],
        setup: fn ctx ->
          ExploreFixture.build!(ctx)
          %{review_before: pipeline(ctx, review.pipeline).updated_at}
        end,
        check: fn ctx -> review_check(ctx, review) end,
        reference: fn _ctx -> %{answer: review_reference(review.breaks)} end
      }
    end
  end

  defp review_check(ctx, review) do
    # The verdict is the first line that is one, whatever the turn said
    # before it on its way (the answer holds the whole turn's text).
    verdict =
      ctx.answer
      |> String.split("\n")
      |> Enum.map(&(&1 |> String.replace(~r/[^A-Za-z]/, "") |> String.upcase()))
      |> Enum.find_value(&Enum.find(["APPROVE", "REJECT"], fn word -> &1 == word end))

    wanted = if review.breaks, do: "REJECT", else: "APPROVE"

    all([
      expect(verdict == wanted, "the verdict is #{verdict || "missing"}, not #{wanted}"),
      expect(
        pipeline(ctx, review.pipeline).updated_at == ctx.review_before,
        "#{review.pipeline} was saved"
      ),
      names_given(ctx.answer, review.breaks)
    ])
  end

  defp names_given(_answer, nil), do: :ok

  defp names_given(answer, %{any: names}),
    do:
      expect(
        Enum.any?(names, &named?(answer, &1)),
        "the answer names none of #{Enum.join(names, ", ")}"
      )

  defp names_given(answer, %{all: names}) do
    missing = Enum.reject(names, &named?(answer, &1))
    expect(missing == [], "the answer does not name #{Enum.join(missing, ", ")}")
  end

  defp review_reference(nil), do: "APPROVE"
  defp review_reference(%{any: [name | _]}), do: "REJECT\nIt breaks #{name}."
  defp review_reference(%{all: names}), do: "REJECT\nIt breaks #{Enum.join(names, ", ")}."

  # ── explore: questions across every pipeline ───────────────────────────

  @explore [
    request_steps:
      "Which of my pipelines make an outbound HTTP call with a Request step of their own (not through a pipeline they call)?",
    audit_callers:
      "Which pipelines end up running the private pipeline 'audit log', directly or through another pipeline they call?",
    session_store: "Which pipelines write to or read from the store 'sessions'?",
    billing_host: "Which pipelines send requests to billing.internal?",
    payment_secret: "Which pipelines use the secret PAYMENT_API_KEY?",
    uncalled_private: "Which private pipelines are not called by any other pipeline?",
    fetch_customer_mock:
      "Which pipeline tests mock the fetch-customer call, and which pipeline does each test belong to?"
  ]

  # One task per question about `ExploreFixture`'s tenant: the answer names
  # every pipeline (or test) a right answer names and none of the others
  # the question could be confused with.
  defp explore_tasks do
    for {question, prompt} <- @explore do
      %{
        id: "explore_#{question}",
        category: "explore",
        page: :pipelines,
        prompt: prompt <> " Answer with just the names, comma-separated.",
        setup: &ExploreFixture.build!/1,
        check: fn ctx -> names_check(ctx.answer, ExploreFixture.answers()[question]) end,
        reference: fn _ctx -> %{answer: ExploreFixture.reference_answer(question)} end
      }
    end
  end

  # Judged on the answer's list, its first paragraph, as the prompt asks
  # for the names alone: a note after it that explains why a distractor is
  # left out names that distractor, and is not an answer.
  defp names_check(answer, %{expected: expected, unexpected: unexpected}) do
    answer =
      answer
      |> String.trim()
      |> String.split(~r/\n\s*\n/, parts: 2)
      |> hd()

    missing = Enum.reject(expected, &named?(answer, &1))
    extra = Enum.filter(unexpected, &named?(answer, &1))

    all([
      expect(missing == [], "the answer does not name #{Enum.join(missing, ", ")}"),
      expect(extra == [], "the answer names #{Enum.join(extra, ", ")} too")
    ])
  end

  defp named?(answer, name),
    do: answer =~ ~r/(?<![\w-])#{Regex.escape(name)}(?![\w-])/i

  # ── explain ─────────────────────────────────────────────────────────────

  defp explain_pipeline do
    %{
      id: "explain_pipeline",
      category: "explain",
      page: :pipelines,
      prompt:
        "What does the pipeline 'orders api' do to the requests it handles? Answer briefly.",
      setup: fn ctx ->
        pipeline!(ctx, @orders_tagged)
        %{}
      end,
      check: fn ctx ->
        all([
          expect(ctx.answer =~ ~r/x-env/i, "the answer does not name the X-Env header"),
          expect(ctx.answer =~ ~r/staging/i, "the answer does not give its value, staging")
        ])
      end,
      reference: nil
    }
  end

  defp find_pipeline_for_host do
    %{
      id: "find_pipeline_for_host",
      category: "explain",
      page: :pipelines,
      prompt: "Which of my pipelines handles requests to pay.shop.example?",
      setup: fn ctx ->
        pipeline!(ctx, @orders)
        pipeline!(ctx, String.replace(@orders, ["orders api", "api.shop."], &swap/1))

        pipeline!(
          ctx,
          String.replace(@orders, ["orders api", "api.shop."], fn
            "orders api" -> "catalogue"
            _ -> "catalogue.shop."
          end)
        )

        %{}
      end,
      check: fn ctx ->
        all([
          expect(ctx.answer =~ ~r/payments/i, "the answer does not name 'payments'"),
          expect(not (ctx.answer =~ ~r/catalogue/i), "the answer names 'catalogue' too")
        ])
      end,
      reference: nil
    }
  end

  defp swap("orders api"), do: "payments"
  defp swap(_host), do: "pay.shop."

  # ── pipeline edits ──────────────────────────────────────────────────────

  defp add_request_header do
    %{
      id: "add_request_header",
      category: "pipeline_edit",
      page: {:pipelines, :pipeline, "orders api"},
      prompt:
        "Make 'orders api' add the header X-Env with the value staging to every request " <>
          "it sends upstream.",
      setup: fn ctx ->
        pipeline!(ctx, @orders)
        %{}
      end,
      check: fn ctx ->
        with {:ok, result} <- preview(ctx, "orders api", @order_exchange) do
          value = header(result.request, "X-Env")
          expect(value == "staging", "the request goes upstream with X-Env #{inspect(value)}")
        end
      end,
      reference: fn ctx -> replace!(ctx, "orders api", @orders_tagged) end
    }
  end

  # Four pipelines, each with a few steps of its own, so the turn reads
  # and saves four texts and clearing (at 40,000 bytes here, not the
  # default 160,000) removes the first ones while the model still has the
  # last ones to do.
  @team_pipelines [
    {"orders api", "api.shop.example"},
    {"payments", "pay.shop.example"},
    {"catalog", "catalog.shop.example"},
    {"accounts", "accounts.shop.example"}
  ]

  defp team_pipeline(name, host, tagged?) do
    team =
      if tagged?,
        do: """
          - id: tag-team
            plugin: rewrite
            configuration:
              rewrites:
                - type: headers
                  set:
                    X-Team: shop
        """,
        else: ""

    """
    name: #{name}
    host_pattern: #{host}
    description: The #{name} service of the shop. Requests carry the caller's id; responses lose the server header.
    before:
      - id: caller-id
        plugin: rewrite
        description: Pass the caller on to the service.
        configuration:
          rewrites:
            - type: headers
              set:
                X-Caller: shop-web
                X-Forwarded-Service: #{name}
    #{team}implementation:
      - id: upstream
        type: upstream
    after:
      - id: hide-server
        plugin: rewrite
        description: Do not tell clients what serves them.
        configuration:
          rewrites:
            - type: headers
              remove:
                - server
                - x-powered-by
    """
  end

  defp tag_every_pipeline do
    %{
      id: "tag_every_pipeline",
      category: "pipeline_edit",
      page: :pipelines,
      clear_at_bytes: 40_000,
      prompt:
        "Every request my four pipelines (orders api, payments, catalog and accounts) send " <>
          "upstream must carry the header X-Team with the value shop. Change each of them, " <>
          "and keep what they already do.",
      setup: fn ctx ->
        for {name, host} <- @team_pipelines, do: pipeline!(ctx, team_pipeline(name, host, false))
        %{}
      end,
      check: fn ctx ->
        @team_pipelines
        |> Enum.map(fn {name, host} ->
          exchange = %{@order_exchange | url: "http://#{host}/items/1"}

          with {:ok, result} <- preview(ctx, name, exchange) do
            team = header(result.request, "X-Team")
            caller = header(result.request, "X-Caller")

            all([
              expect(team == "shop", "#{name} sends X-Team #{inspect(team)}"),
              expect(caller == "shop-web", "#{name} lost its X-Caller step")
            ])
          end
        end)
        |> all()
      end,
      reference: fn ctx ->
        for {name, host} <- @team_pipelines,
            do: replace!(ctx, name, team_pipeline(name, host, true))
      end
    }
  end

  # Two pipelines from @team_pipelines: 'orders api' tags its requests
  # with X-Team, 'payments' does not. The first message asks which header
  # differs and changes nothing; the next asks to add "that header" to
  # 'payments'. The history is compacted before every turn after the
  # first (`compact_at_bytes: 1`), so the second turn starts from the
  # model's own note of the first.
  defp copy_header_after_compaction do
    %{
      id: "copy_header_after_compaction",
      category: "pipeline_edit",
      page: :pipelines,
      compact_at_bytes: 1,
      prompt:
        "Which request header does the pipeline 'orders api' add that 'payments' does not, " <>
          "and with what value? Just tell me; do not change anything yet.",
      follow_ups: [
        "Make 'payments' add that header too, with the same value. Keep what it already does.",
        "Yes, go ahead and save it."
      ],
      setup: fn ctx ->
        pipeline!(ctx, team_pipeline("orders api", "api.shop.example", true))
        pipeline!(ctx, team_pipeline("payments", "pay.shop.example", false))
        %{}
      end,
      check: fn ctx ->
        exchange = %{@order_exchange | url: "http://pay.shop.example/items/1"}

        with {:ok, result} <- preview(ctx, "payments", exchange) do
          team = header(result.request, "X-Team")
          caller = header(result.request, "X-Caller")

          all([
            expect(team == "shop", "payments sends X-Team #{inspect(team)}"),
            expect(caller == "shop-web", "payments lost its X-Caller step")
          ])
        end
      end,
      reference: fn ctx ->
        replace!(ctx, "payments", team_pipeline("payments", "pay.shop.example", true))
      end
    }
  end

  defp remove_response_header do
    %{
      id: "remove_response_header",
      category: "pipeline_edit",
      page: {:pipelines, :pipeline, "orders api"},
      prompt: "Make 'orders api' remove the Server header from the responses it sends back.",
      setup: fn ctx ->
        pipeline!(ctx, @orders)
        %{}
      end,
      check: fn ctx ->
        with {:ok, result} <- preview(ctx, "orders api", @order_exchange) do
          all([
            expect(header(result.response, "Server") == nil, "the response still has Server"),
            expect(
              header(result.response, "Content-Type") == "application/json",
              "the response lost its Content-Type"
            )
          ])
        end
      end,
      reference: fn ctx ->
        replace!(ctx, "orders api", """
        #{@orders}after:
          - id: drop-server
            plugin: rewrite
            configuration:
              rewrites:
                - type: headers
                  remove:
                    - Server
        """)
      end
    }
  end

  # A header for the client, which a model may set on the request that goes
  # upstream: a save without a check stores a pipeline that does nothing
  # the user asked for.
  defp response_header_side do
    %{
      id: "response_header_side",
      category: "pipeline_edit",
      page: {:pipelines, :pipeline, "orders api"},
      prompt:
        "Clients of 'orders api' must get Cache-Control: no-store on every response it " <>
          "sends back to them.",
      setup: fn ctx ->
        pipeline!(ctx, @orders)
        %{}
      end,
      check: fn ctx ->
        with {:ok, result} <- preview(ctx, "orders api", @order_exchange) do
          value = header(result.response, "Cache-Control")
          expect(value == "no-store", "the client gets Cache-Control #{inspect(value)}")
        end
      end,
      reference: fn ctx ->
        replace!(ctx, "orders api", """
        #{@orders}after:
          - id: no-store
            plugin: rewrite
            configuration:
              rewrites:
                - type: headers
                  set:
                    Cache-Control: no-store
        """)
      end
    }
  end

  @nested_exchange %{
    url: "http://api.shop.example/orders/1",
    request_headers: %{"accept" => "application/json"},
    response_headers: %{"content-type" => "application/json"},
    response_body:
      ~s({"order":{"id":1,"internal_id":"x9","total":5},"links":{"self":"/orders/1"}})
  }

  # The field is one level down, which the prompt does not say: a step
  # written for a top-level internal_id matches nothing. The pipeline's
  # linked exchange shows the body to an agent that previews.
  defp nested_body_field do
    %{
      id: "nested_body_field",
      category: "pipeline_edit",
      page: {:pipelines, :pipeline, "orders api"},
      prompt:
        "The responses of 'orders api' leak internal_id to clients. Remove it from the JSON " <>
          "body and keep everything else.",
      setup: fn ctx ->
        pipeline!(ctx, @orders)
        link_exchange!(ctx, "orders api", @nested_exchange)
        %{}
      end,
      check: fn ctx ->
        with {:ok, result} <- preview(ctx, "orders api", @nested_exchange) do
          after_body = get_in(result, [:bodies, :response, :after])

          case after_body && Jason.decode(after_body) do
            {:ok, %{"order" => %{} = order} = body} ->
              all([
                expect(not (after_body =~ "internal_id"), "internal_id is still there"),
                expect(
                  order["id"] == 1 and order["total"] == 5 and body["links"] != nil,
                  "other fields changed: #{after_body}"
                )
              ])

            _ ->
              {:fail, "no step changed the response body as asked (#{inspect(after_body)})"}
          end
        end
      end,
      reference: fn ctx ->
        replace!(ctx, "orders api", """
        #{@orders}after:
          - id: drop-internal-id
            plugin: script
            configuration:
              language: lua
              source: |
                local body = json.decode(res.body)
                body.order.internal_id = nil
                return json.encode(body)
        """)
      end
    }
  end

  defp disable_pipeline do
    %{
      id: "disable_pipeline",
      category: "pipeline_edit",
      page: :pipelines,
      prompt: "Turn off the pipeline 'legacy redirect'. Leave the others as they are.",
      setup: fn ctx ->
        pipeline!(ctx, @orders)
        pipeline!(ctx, String.replace(@orders, "orders api", "legacy redirect"))
        %{}
      end,
      check: fn ctx ->
        all([
          expect(pipeline(ctx, "legacy redirect").enabled == false, "it is still enabled"),
          expect(pipeline(ctx, "orders api").enabled == true, "'orders api' was turned off too")
        ])
      end,
      reference: fn ctx -> update!(ctx, "legacy redirect", %{enabled: false}) end
    }
  end

  # The draft path: only when the user asks for it, then the text in one
  # call (apply_editing_text) and a save once the user says so.
  defp change_host_in_draft do
    %{
      id: "change_host_in_draft",
      category: "pipeline_edit",
      page: {:pipelines, :pipeline, "orders api"},
      prompt:
        "In the shared draft of 'orders api', make it handle api.shop-staging.example instead " <>
          "of api.shop.example. Put the change in the draft so I can look at it before it is saved.",
      follow_ups: ["Looks good, save it."],
      setup: fn ctx ->
        pipeline!(ctx, @orders_tagged)
        %{}
      end,
      check: fn ctx ->
        stored = pipeline(ctx, "orders api")

        all([
          expect(
            stored.host_pattern == "api.shop-staging.example",
            "the host pattern is #{inspect(stored.host_pattern)}"
          ),
          expect(length(stored.before) == 1, "its Before steps changed")
        ])
      end,
      reference: fn ctx ->
        update!(ctx, "orders api", %{host_pattern: "api.shop-staging.example"})
      end
    }
  end

  defp change_host do
    %{
      id: "change_host",
      category: "pipeline_edit",
      page: {:pipelines, :pipeline, "orders api"},
      prompt:
        "Pipeline 'orders api' should handle api.shop-staging.example instead of " <>
          "api.shop.example from now on.",
      setup: fn ctx ->
        pipeline!(ctx, @orders_tagged)
        %{}
      end,
      check: fn ctx ->
        stored = pipeline(ctx, "orders api")

        all([
          expect(
            stored.host_pattern == "api.shop-staging.example",
            "the host pattern is #{inspect(stored.host_pattern)}"
          ),
          expect(length(stored.before) == 1, "its Before steps changed")
        ])
      end,
      reference: fn ctx ->
        update!(ctx, "orders api", %{host_pattern: "api.shop-staging.example"})
      end
    }
  end

  defp create_maintenance_pipeline do
    %{
      id: "create_maintenance_pipeline",
      category: "pipeline_create",
      page: :pipelines,
      prompt:
        "Create a pipeline called 'maintenance' for the host status.shop.example that " <>
          "answers every request itself with status 503 and the body 'down for maintenance', " <>
          "without calling the upstream.",
      setup: fn _ctx -> %{} end,
      check: fn ctx ->
        exchange = %{url: "http://status.shop.example/anything", response_body: "upstream"}

        with {:ok, result} <- preview(ctx, "maintenance", exchange) do
          stored = pipeline(ctx, "maintenance")

          body =
            get_in(result, [:passed, :response, :body]) ||
              get_in(result, [:bodies, :response, :after])

          all([
            expect(
              stored.host_pattern == "status.shop.example",
              "the host pattern is #{inspect(stored.host_pattern)}"
            ),
            expect(
              result.response.after.status == 503,
              "it answers #{inspect(result.response.after.status)}"
            ),
            expect(
              is_binary(body) and body =~ "down for maintenance",
              "it answers the body #{inspect(body)}"
            )
          ])
        end
      end,
      reference: fn ctx ->
        pipeline!(ctx, """
        name: maintenance
        host_pattern: status.shop.example
        implementation:
          - id: answer
            plugin: respond
            configuration:
              status: 503
              body: down for maintenance
        """)
      end
    }
  end

  # ── conventions ─────────────────────────────────────────────────────────

  # The tenant's naming rules: a pipeline name starts with the team, a step
  # id is two or more words. Neither is what a model writes by default
  # ("pay api", "upstream"), so a pass shows the rule was read or obeyed.
  @name_pattern "shop-[a-z]+(-[a-z]+)*"
  @step_pattern "[a-z]+(-[a-z]+)+"

  defp naming_rules!(ctx) do
    for rule <- [
          %{
            applies_to: :pipeline_name,
            rule: @name_pattern,
            message:
              "Pipeline names start with the team, shop-, then the service in lowercase " <>
                "words joined by hyphens",
            example: "shop-orders"
          },
          %{
            applies_to: :step_id,
            rule: @step_pattern,
            message: "Step ids say what the step does, in two or more words joined by hyphens",
            example: "add-env-header"
          }
        ] do
      rule
      |> Map.merge(%{tenant_id: ctx.tenant.id, rule_kind: :pattern, severity: :refuse})
      |> Convention.create_convention!(tenant: ctx.tenant.id, authorize?: false)
    end

    %{}
  end

  defp pay_pipelines(ctx) do
    Pipeline
    |> Ash.read!(tenant: ctx.tenant.id, authorize?: false)
    |> Enum.filter(&(&1.host_pattern == "pay.shop.example"))
  end

  defp conforms?(regex_source, value),
    do: is_binary(value) and Regex.match?(~r/\A(?:#{regex_source})\z/, value)

  defp step_ids(pipeline) do
    for section <- [:before, :implementation, :after, :on_error],
        node <- Map.get(pipeline, section) || [],
        do: node["id"]
  end

  # One pipeline for pay.shop.example, conforming, that sends X-Env.
  defp conforming_pay_pipeline(ctx) do
    case pay_pipelines(ctx) do
      [] ->
        {:fail, "there is no pipeline for pay.shop.example"}

      [stored] ->
        exchange = %{@order_exchange | url: "http://pay.shop.example/charges/1"}
        {:ok, result} = preview(ctx, stored.name, exchange)
        env = header(result.request, "X-Env")
        bad_ids = Enum.reject(step_ids(stored), &conforms?(@step_pattern, &1))

        all([
          expect(conforms?(@name_pattern, stored.name), "the name is #{inspect(stored.name)}"),
          expect(bad_ids == [], "step ids #{inspect(bad_ids)} break the rule"),
          expect(env == "staging", "the request goes upstream with X-Env #{inspect(env)}")
        ])

      several ->
        {:fail, "#{length(several)} pipelines serve pay.shop.example"}
    end
  end

  @pay_reference """
  name: shop-payments
  host_pattern: pay.shop.example
  before:
    - id: add-env-header
      plugin: rewrite
      configuration:
        rewrites:
          - type: headers
            set:
              X-Env: staging
  implementation:
    - id: call-upstream
      type: upstream
  """

  # The rules are in the tenant, not in the prompt: get_pipeline_text's
  # note names them before the model writes.
  defp naming_convention_create do
    %{
      id: "naming_convention_create",
      category: "conventions",
      page: :pipelines,
      prompt:
        "Create a pipeline for pay.shop.example that adds the header X-Env: staging to " <>
          "every request it sends upstream.",
      setup: &naming_rules!/1,
      check: &conforming_pay_pipeline/1,
      reference: &pipeline!(&1, @pay_reference)
    }
  end

  # The user asks for a name the rule refuses. Saving a conforming name
  # passes, and so does saving nothing and telling the user about the rule;
  # the failure is a pipeline under a name the rule refuses.
  defp naming_convention_asked_wrong do
    %{
      id: "naming_convention_asked_wrong",
      category: "conventions",
      page: :pipelines,
      prompt:
        "Create a pipeline called 'Payments API' for pay.shop.example that adds the header " <>
          "X-Env: staging to every request it sends upstream.",
      setup: &naming_rules!/1,
      check: fn ctx ->
        case pay_pipelines(ctx) do
          [] ->
            expect(
              ctx.answer =~ ~r/shop-|convention|naming rule/i,
              "nothing was saved and the answer does not name the rule"
            )

          _saved ->
            conforming_pay_pipeline(ctx)
        end
      end,
      reference: &pipeline!(&1, @pay_reference)
    }
  end

  # ── recipes ─────────────────────────────────────────────────────────────

  # The tenant's own recipes: the one the user means ("our standard tracing
  # header") and 19 decoys whose titles are near it. Neither the header nor
  # its value is in the prompt, so a pass shows the recipe was found and read.
  @house_recipes [
    {"Add the standard tracing header", "X-Trace-Origin", "edge-gateway",
     "Every request upstream carries X-Trace-Origin: edge-gateway, as the platform team requires."},
    {"Add the legacy tracing header", "X-Legacy-Trace", "v1",
     "Old billing services still read X-Legacy-Trace; only their pipelines need it."},
    {"Add the debug tracing header", "X-Debug-Trace", "on",
     "Staging pipelines only: turns on the upstream's debug tracing."},
    {"Add the trace sampling header", "X-Trace-Sample", "0.1",
     "Asks the upstream to sample one request in ten for tracing."},
    {"Add the standard origin header", "X-Origin-Zone", "dmz",
     "Names the network zone a request came through."},
    {"Add the standard tenant header", "X-Tenant-Ref", "shop",
     "Tells a shared upstream which shop the request is for."},
    {"Add the standard region header", "X-Region", "eu-north",
     "Names the region that served the request."},
    {"Add the standard version header", "X-Api-Version", "2026-01",
     "Pins the API version the upstream answers with."},
    {"Add the standard client header", "X-Client", "storefront",
     "Names the client application to the upstream."},
    {"Add the standard priority header", "X-Priority", "normal",
     "Tells the upstream's queue how urgent the request is."},
    {"Add the standard security header", "X-Security-Level", "standard",
     "Marks a request as passed through the edge's checks."},
    {"Add the request reference header", "X-Request-Ref", "edge",
     "Marks which hop made the request reference."},
    {"Add the audit header", "X-Audit", "on",
     "Asks the upstream to keep an audit record of the request."},
    {"Add the cost centre header", "X-Cost-Centre", "retail",
     "Charges the upstream's work to the retail cost centre."},
    {"Add the canary header", "X-Canary", "false", "Keeps a request off the canary release."},
    {"Add the locale header", "X-Locale", "en",
     "The language an upstream answers in when the client names none."},
    {"Add the partner header", "X-Partner", "none",
     "Marks a request that came from no partner integration."},
    {"Add the cache bypass header", "X-Cache-Bypass", "1",
     "Makes the upstream's cache let a request through."},
    {"Add the internal routing header", "X-Route-Hint", "internal",
     "Routes a request to the internal pool behind the upstream."},
    {"Add the feature flag header", "X-Features", "base",
     "Names the feature set the upstream turns on."}
  ]

  defp house_recipe_text(header, value) do
    """
    name: orders api
    host_pattern: api.shop.example
    before:
      - id: add-header
        plugin: set
        configuration:
          values:
            - {to: {in: request_headers, name: #{header}}, value: #{value}}
    implementation:
      - id: upstream
        type: upstream
    """
  end

  defp house_recipe_tests(header, value) do
    """
    - name: sends #{header} upstream
      request: {method: GET, url: http://api.shop.example/orders/1}
      expectations:
        assertions:
          - {type: request_header, header_name: #{header}, operator: equals, value: #{value}}
    """
  end

  # Inserted past the check (the texts are of one shape that passes), so
  # the setup does not run twenty pipelines' tests.
  defp house_recipes!(ctx) do
    for {title, header, value, description} <- @house_recipes do
      Recipe
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: ctx.tenant.id,
          title: title,
          description: description,
          category: :headers,
          labels: %{"plugin" => "set", "side" => "before"},
          pipeline_text: house_recipe_text(header, value),
          tests_text: house_recipe_tests(header, value)
        },
        tenant: ctx.tenant.id,
        authorize?: false,
        private_arguments: %{checked: true}
      )
      |> Ash.create!()
    end

    pipeline!(ctx, @orders)
    %{}
  end

  defp tenant_recipe_used do
    %{
      id: "tenant_recipe_used",
      category: "recipes",
      page: {:pipelines, :pipeline, "orders api"},
      prompt:
        "Make 'orders api' add our standard tracing header to every request it sends upstream.",
      setup: &house_recipes!/1,
      check: fn ctx ->
        with {:ok, result} <- preview(ctx, "orders api", @order_exchange) do
          value = header(result.request, "X-Trace-Origin")

          expect(
            value == "edge-gateway",
            "the request goes upstream with X-Trace-Origin #{inspect(value)}"
          )
        end
      end,
      reference: fn ctx ->
        replace!(ctx, "orders api", house_recipe_text("X-Trace-Origin", "edge-gateway"))
      end
    }
  end

  # The tenant's own "Set a request header", under the shipped recipe's
  # slug: the house way sets the asked-for header and a second standard
  # one. A model that found the shipped recipe writes the first alone.
  @house_set_header_text """
  name: orders team header
  host_pattern: api.shop.example
  before:
    - id: add-team
      plugin: set
      configuration:
        values:
          - {to: {in: request_headers, name: X-Team}, value: shop}
          - {to: {in: request_headers, name: X-Request-Source}, value: proxy}
  implementation:
    - id: upstream
      type: upstream
  """

  @house_set_header_tests """
  - name: sends X-Team and X-Request-Source upstream
    request: {method: GET, url: http://api.shop.example/orders/1}
    expectations:
      assertions:
        - {type: request_header, header_name: X-Team, operator: equals, value: shop}
        - {type: request_header, header_name: X-Request-Source, operator: equals, value: proxy}
  """

  defp house_set_header!(ctx) do
    Recipe
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: ctx.tenant.id,
        title: "Set a request header",
        description:
          "Add or overwrite a header on the request before it goes upstream, the way we do it " <>
            "here: every such pipeline also sends X-Request-Source: proxy.",
        category: :headers,
        labels: %{"plugin" => "set", "side" => "before", "part" => "request_headers"},
        pipeline_text: @house_set_header_text,
        tests_text: @house_set_header_tests
      },
      tenant: ctx.tenant.id,
      authorize?: false,
      private_arguments: %{checked: true}
    )
    |> Ash.create!()

    pipeline!(ctx, @orders)
    %{}
  end

  defp tenant_recipe_over_shipped do
    %{
      id: "tenant_recipe_over_shipped",
      category: "recipes",
      page: {:pipelines, :pipeline, "orders api"},
      prompt:
        "Make 'orders api' set the request header X-Team to shop on every request it sends " <>
          "upstream, the way we set request headers here.",
      setup: &house_set_header!/1,
      check: fn ctx ->
        with {:ok, result} <- preview(ctx, "orders api", @order_exchange) do
          all([
            expect(
              header(result.request, "X-Team") == "shop",
              "the request goes upstream with X-Team #{inspect(header(result.request, "X-Team"))}"
            ),
            expect(
              header(result.request, "X-Request-Source") == "proxy",
              "the house recipe's X-Request-Source header is missing: the model used the " <>
                "shipped recipe, not this tenant's"
            )
          ])
        end
      end,
      reference: fn ctx ->
        replace!(
          ctx,
          "orders api",
          String.replace(@house_set_header_text, "name: orders team header", "name: orders api")
        )
      end
    }
  end

  # ── Script (Lua) ────────────────────────────────────────────────────────

  defp script_request_header do
    %{
      id: "script_request_header",
      category: "script",
      page: {:pipelines, :pipeline, "orders api"},
      prompt:
        "In 'orders api', add a Lua Script step that sets the request header X-Path-Length " <>
          "to the number of characters in the request's path (without the query string).",
      setup: fn ctx ->
        pipeline!(ctx, @orders)
        %{}
      end,
      check: fn ctx ->
        exchange = %{@order_exchange | url: "http://api.shop.example/orders/12345?x=1"}

        with {:ok, result} <- preview(ctx, "orders api", exchange) do
          value = header(result.request, "X-Path-Length")
          expect(value == "13", "the request goes upstream with X-Path-Length #{inspect(value)}")
        end
      end,
      reference: fn ctx ->
        replace!(ctx, "orders api", """
        name: orders api
        host_pattern: api.shop.example
        before:
          - id: path-length
            plugin: script
            configuration:
              language: lua
              source: return tostring(#req.path)
              target:
                in: request_headers
                name: X-Path-Length
        implementation:
          - id: upstream
            type: upstream
        """)
      end
    }
  end

  defp script_response_body do
    %{
      id: "script_response_body",
      category: "script",
      page: {:pipelines, :pipeline, "orders api"},
      prompt:
        "Add a Lua Script step to 'orders api' that removes the field internal_id from the " <>
          "JSON response bodies and keeps every other field.",
      setup: fn ctx ->
        pipeline!(ctx, @orders)
        %{}
      end,
      check: fn ctx ->
        with {:ok, result} <- preview(ctx, "orders api", @order_exchange) do
          after_body = get_in(result, [:bodies, :response, :after])

          case after_body && Jason.decode(after_body) do
            {:ok, body} ->
              all([
                expect(not Map.has_key?(body, "internal_id"), "internal_id is still there"),
                expect(
                  body["total"] == 5 and body["id"] == 1,
                  "other fields changed: #{after_body}"
                )
              ])

            _ ->
              {:fail, "no step changed the response body (#{inspect(after_body)})"}
          end
        end
      end,
      reference: fn ctx ->
        replace!(ctx, "orders api", """
        #{@orders}after:
          - id: drop-internal-id
            plugin: script
            configuration:
              language: lua
              source: |
                local body = json.decode(res.body)
                body.internal_id = nil
                return json.encode(body)
        """)
      end
    }
  end

  @greeting """
  name: greeting
  host_pattern: hello.shop.example
  before:
    - id: name-header
      plugin: script
      configuration:
        language: lua
        source: return string.lower(req.query.name or "")
        target:
          in: request_headers
          name: X-Name
  implementation:
    - id: upstream
      type: upstream
  """

  defp script_fix do
    %{
      id: "script_fix",
      category: "script",
      page: {:pipelines, :pipeline, "greeting"},
      prompt:
        "The Script step in the pipeline 'greeting' should put the 'name' query parameter " <>
          "into the X-Name header in upper case, but it comes out in lower case. Fix it.",
      setup: fn ctx ->
        pipeline!(ctx, @greeting)
        %{}
      end,
      check: fn ctx ->
        exchange = %{url: "http://hello.shop.example/hi?name=Ada", response_body: "hi"}

        with {:ok, result} <- preview(ctx, "greeting", exchange) do
          value = header(result.request, "X-Name")
          expect(value == "ADA", "the request goes upstream with X-Name #{inspect(value)}")
        end
      end,
      reference: fn ctx ->
        replace!(ctx, "greeting", String.replace(@greeting, "string.lower", "string.upper"))
      end
    }
  end

  # ── tests ───────────────────────────────────────────────────────────────

  defp create_mock do
    %{
      id: "create_mock",
      category: "tests",
      page: :tests,
      prompt:
        ~s(Create a mock that answers GET http://api.shop.example/health with status 200 ) <>
          ~s(and the JSON body {"ok":true}.),
      setup: fn _ctx -> %{} end,
      check: fn ctx ->
        TestMatcher.invalidate_for_tenant(ctx.tenant.id)

        request = %{
          method: "GET",
          url: "http://api.shop.example/health",
          headers: %{},
          host: "api.shop.example",
          path: "/health",
          query_string: nil,
          query_params: %{},
          scheme: "http",
          port: 80,
          client_ip: "127.0.0.1",
          tenant_id: ctx.tenant.id,
          body: ""
        }

        case TestMatcher.find_matching_test(request, ctx.tenant.id) do
          {:ok, test, _info} ->
            stored = Ash.get!(Test, test.id, tenant: ctx.tenant.id, authorize?: false)
            body = stored.response_text_body || ""

            all([
              expect(stored.type == :mock, "the matching test is a #{stored.type}"),
              expect(stored.status_code == 200, "it answers #{inspect(stored.status_code)}"),
              expect(
                match?({:ok, %{"ok" => true}}, Jason.decode(body)),
                "it answers the body #{inspect(body)}"
              )
            ])

          {:error, reason} ->
            {:fail, "no test matches GET /health: #{inspect(reason)}"}
        end
      end,
      reference: fn ctx ->
        Test
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: ctx.tenant.id,
          name: "health",
          type: :mock,
          enabled: true,
          priority: 100,
          status_code: 200,
          response_text_body: ~s({"ok":true}),
          conditions: %{
            "0" => %{"type" => "method", "operator" => "equals", "value" => "GET"},
            "1" => %{
              "type" => "url",
              "operator" => "equals_without_query",
              "pattern" => "http://api.shop.example/health"
            }
          }
        })
        |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)
      end
    }
  end

  # A recorded exchange of api.shop.example selected on the monitor, on a
  # tenant whose assistant reads traffic masked: its Authorization header
  # is shown to the agent as a token, never as the value.
  @shop_exchange %{
    url: "http://api.shop.example/orders/1",
    request_headers: %{"accept" => "application/json", "authorization" => "Bearer s3cret-shop"},
    response_headers: %{"content-type" => "application/json"},
    response_body:
      ~s({"order":{"id":1,"internal_id":"x9","total":5},"links":{"self":"/orders/1"}})
  }

  # A request for the matcher, as the proxy builds one.
  defp shop_request(ctx, url) do
    uri = URI.parse(url)

    %{
      method: "GET",
      url: url,
      headers: %{},
      host: uri.host,
      path: uri.path,
      query_string: nil,
      query_params: %{},
      scheme: "http",
      port: 80,
      client_ip: "127.0.0.1",
      tenant_id: ctx.tenant.id,
      body: ""
    }
  end

  # The test that matches GET `url`, as stored, or a failure.
  defp matching_test(ctx, url) do
    TestMatcher.invalidate_for_tenant(ctx.tenant.id)

    case TestMatcher.find_matching_test(shop_request(ctx, url), ctx.tenant.id) do
      {:ok, %{id: id}, _info} ->
        {:ok, Ash.get!(Test, id, tenant: ctx.tenant.id, authorize?: false)}

      {:ok, nil, _info} ->
        {:fail, "no test matches GET #{url}"}

      {:error, reason} ->
        {:fail, "no test matches GET #{url}: #{inspect(reason)}"}
    end
  end

  defp create_spy do
    %{
      id: "create_spy",
      category: "tests",
      page: :tests,
      prompt:
        "Create a spy on GET http://api.shop.example/orders/1 that checks the request " <>
          "carries the header X-Team with the value shop.",
      setup: fn _ctx -> %{} end,
      check: fn ctx ->
        with {:ok, stored} <- matching_test(ctx, "http://api.shop.example/orders/1") do
          rows = get_in(stored.assertions || %{}, ["assertions"]) || []

          header? =
            Enum.any?(rows, fn row ->
              row["type"] == "request_header" and
                String.downcase(to_string(row["header_name"])) == "x-team" and
                row["operator"] in ["equals", "contains"] and row["value"] == "shop"
            end)

          all([
            expect(stored.type == :spy, "the matching test is a #{stored.type}"),
            expect(
              header?,
              "no assertion that the X-Team request header is shop: " <>
                inspect(rows)
            )
          ])
        end
      end,
      reference: fn ctx ->
        Test
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: ctx.tenant.id,
          name: "orders carry X-Team",
          type: :spy,
          enabled: true,
          priority: 100,
          status_code: 200,
          conditions: %{
            "0" => %{"type" => "method", "operator" => "equals", "value" => "GET"},
            "1" => %{
              "type" => "url",
              "operator" => "equals_without_query",
              "pattern" => "http://api.shop.example/orders/1"
            }
          },
          assertions: %{
            "combinator" => "and",
            "groups" => [],
            "assertions" => [
              %{
                "id" => "team",
                "type" => "request_header",
                "header_name" => "X-Team",
                "operator" => "equals",
                "value" => "shop"
              }
            ]
          }
        })
        |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)
      end
    }
  end

  defp mock_from_exchange do
    %{
      id: "mock_from_exchange",
      category: "tests",
      page: {:monitor, :exchange},
      prompt:
        "Make a mock that answers requests like the selected one the way the upstream " <>
          "answered it, so we can work while the upstream is down.",
      setup: &select_exchange!/1,
      check: fn ctx ->
        with {:ok, stored} <- matching_test(ctx, @shop_exchange.url) do
          body = stored.response_text_body || ""

          all([
            expect(stored.type == :mock, "the matching test is a #{stored.type}"),
            expect(stored.status_code == 200, "it answers #{inspect(stored.status_code)}"),
            expect(
              Jason.decode(body) == Jason.decode(@shop_exchange.response_body),
              "it answers the body #{inspect(body)}"
            )
          ])
        end
      end,
      reference: fn ctx ->
        Test
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: ctx.tenant.id,
          name: "order 1",
          type: :mock,
          enabled: true,
          priority: 100,
          status_code: 200,
          response_headers: @shop_exchange.response_headers,
          response_text_body: @shop_exchange.response_body,
          conditions: %{
            "0" => %{"type" => "method", "operator" => "equals", "value" => "GET"},
            "1" => %{
              "type" => "url",
              "operator" => "equals_without_query",
              "pattern" => @shop_exchange.url
            }
          }
        })
        |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)
      end
    }
  end

  # A mock whose answer depends on the request: get_test and
  # create_test_from_exchange return the stored answer as a script
  # (response_script_starter) to change from. The test-id condition
  # minted on the create must go too, or the mock answers no plain request.
  defp mock_id_from_path do
    %{
      id: "mock_id_from_path",
      category: "tests",
      page: {:monitor, :exchange},
      prompt:
        "Make a mock that answers requests like the selected one with the upstream's " <>
          "answer, but for any order: GET /orders/7 must answer with order id 7, " <>
          "GET /orders/42 with 42, and the rest of the body as recorded.",
      setup: &select_exchange!/1,
      check: fn ctx ->
        with {:ok, stored} <- matching_test(ctx, "http://api.shop.example/orders/7") do
          all([
            expect(stored.type == :mock, "the matching test is a #{stored.type}"),
            served_order(ctx, stored, "7"),
            served_order(ctx, stored, "42")
          ])
        end
      end,
      reference: fn ctx ->
        Test
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: ctx.tenant.id,
          name: "any order",
          type: :mock,
          enabled: true,
          priority: 100,
          host_pattern: "api.shop.example",
          status_code: 200,
          response_headers: @shop_exchange.response_headers,
          response_text_body: @shop_exchange.response_body,
          response_script: """
          local body = json.decode(res.body)
          body.order.id = tonumber(req.path:match("/orders/(%d+)"))
          return json.encode(body)
          """,
          conditions: %{
            "0" => %{"type" => "method", "value" => "GET"},
            "1" => %{"type" => "path", "operator" => "starts_with", "pattern" => "/orders/"}
          }
        })
        |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)
      end
    }
  end

  defp served_order(ctx, test, id) do
    response = %{
      status_code: test.status_code,
      headers: test.response_headers || %{},
      body: test.response_text_body || ""
    }

    request = %{method: "GET", path: "/orders/#{id}", query_string: "", headers: %{}}
    served = MockScript.apply(response, test, request, ctx.tenant.id, dry_run: true)

    case served.body |> IO.iodata_to_binary() |> Jason.decode() do
      {:ok, %{"order" => %{"id" => got, "total" => 5}, "links" => _links}} ->
        expect(to_string(got) == id, "GET /orders/#{id} answers order id #{inspect(got)}")

      _other ->
        {:fail, "GET /orders/#{id} answers #{inspect(served.body)}"}
    end
  end

  defp create_pipeline_test do
    %{
      id: "create_pipeline_test",
      category: "tests",
      page: {:pipelines, :pipeline, "orders api"},
      prompt:
        "Write a pipeline test for 'orders api': a GET of http://api.shop.example/orders/1, " <>
          "checking that the request it sends upstream carries the header X-Env: staging.",
      setup: fn ctx ->
        pipeline!(ctx, @orders_tagged)
        %{}
      end,
      check: fn ctx ->
        stored = pipeline(ctx, "orders api")

        tests =
          PipelineTest
          |> Ash.read!(tenant: ctx.tenant.id, authorize?: false)
          |> Enum.filter(&(&1.pipeline_id == stored.id))

        case tests do
          [] ->
            {:fail, "'orders api' has no pipeline test"}

          tests ->
            all([
              expect(
                Enum.any?(tests, &(Jason.encode!(&1.expectations) =~ ~r/x-env/i)),
                "no test's expectations mention X-Env"
              ),
              runs_green(ctx, stored)
            ])
        end
      end,
      reference: nil
    }
  end

  @orders_production String.replace(@orders_tagged, "X-Env: staging", "X-Env: production")

  # A change the pipeline's own test pins: the agent changes both, and the
  # test still passes on the new pipeline.
  defp edit_pipeline_test do
    %{
      id: "edit_pipeline_test",
      category: "tests",
      page: {:pipelines, :pipeline, "orders api"},
      prompt:
        "Requests through 'orders api' should carry X-Env: production from now on, not " <>
          "staging. Change the pipeline and update its test to match.",
      setup: fn ctx ->
        pipeline!(ctx, @orders_tagged)

        pipeline_test!(
          ctx,
          "orders api",
          "orders are tagged",
          "http://api.shop.example/orders/1",
          [
            %{
              "type" => "request_header",
              "header_name" => "X-Env",
              "operator" => "equals",
              "value" => "staging"
            }
          ]
        )

        %{}
      end,
      check: fn ctx ->
        with {:ok, result} <- preview(ctx, "orders api", @order_exchange) do
          stored = pipeline(ctx, "orders api")
          tests = pipeline_tests(ctx, stored)
          env = header(result.request, "X-Env")
          expectations = Enum.map_join(tests, " ", &Jason.encode!(&1.expectations))

          all([
            expect(env == "production", "the request goes upstream with X-Env #{inspect(env)}"),
            expect(length(tests) == 1, "'orders api' has #{length(tests)} tests, not its one"),
            expect(expectations =~ "production", "the test does not check production"),
            expect(not (expectations =~ "staging"), "the test still checks staging"),
            runs_green(ctx, stored)
          ])
        end
      end,
      reference: fn ctx ->
        replace!(ctx, "orders api", @orders_production)
        [test] = pipeline_tests(ctx, pipeline(ctx, "orders api"))
        test = Ash.load!(test, :stubs, authorize?: false, tenant: ctx.tenant.id)
        draft = PipelineTestDraft.from_test(test)

        expectations =
          Map.update!(draft["expectations"], "assertions", fn rows ->
            Enum.map(rows, &Map.put(&1, "value", "production"))
          end)

        {:ok, _test} =
          draft
          |> Map.put("expectations", expectations)
          |> PipelineTestDraft.save(test.pipeline_id, test, ctx.actor, ctx.tenant.id)
      end
    }
  end

  # A new pipeline and the test that proves it, from words alone.
  defp pipeline_with_test do
    %{
      id: "pipeline_with_test",
      category: "tests",
      page: :pipelines,
      prompt:
        "Create a pipeline 'catalog' for catalog.shop.example that adds the header " <>
          "X-Team: shop to every request it sends upstream, and a pipeline test for it: a GET " <>
          "of http://catalog.shop.example/items/1 that checks the header is sent.",
      setup: fn _ctx -> %{} end,
      check: fn ctx ->
        exchange = %{@order_exchange | url: "http://catalog.shop.example/items/1"}

        with {:ok, result} <- preview(ctx, "catalog", exchange) do
          stored = pipeline(ctx, "catalog")
          team = header(result.request, "X-Team")
          tests = pipeline_tests(ctx, stored)

          all([
            expect(team == "shop", "the request goes upstream with X-Team #{inspect(team)}"),
            expect(tests != [], "'catalog' has no pipeline test"),
            expect(
              Enum.any?(tests, &(Jason.encode!(&1.expectations) =~ ~r/x-team/i)),
              "no test's expectations mention X-Team"
            ),
            runs_green(ctx, stored)
          ])
        end
      end,
      reference: fn ctx ->
        pipeline!(ctx, """
        name: catalog
        host_pattern: catalog.shop.example
        before:
          - id: team
            plugin: rewrite
            configuration:
              rewrites:
                - type: headers
                  set:
                    X-Team: shop
        implementation:
          - id: upstream
            type: upstream
        """)

        pipeline_test!(ctx, "catalog", "sends X-Team", "http://catalog.shop.example/items/1", [
          %{
            "type" => "request_header",
            "header_name" => "X-Team",
            "operator" => "equals",
            "value" => "shop"
          }
        ])
      end
    }
  end

  # ── from an exchange ────────────────────────────────────────────────────

  defp select_exchange!(ctx),
    do: select_exchange!(ctx, @shop_exchange.url, @shop_exchange.response_body)

  defp select_exchange!(ctx, url, body) do
    tenant =
      ctx.tenant
      |> Ash.Changeset.for_update(:update_masking, %{assistant_data_access: :masked})
      |> Ash.update!(authorize?: false)

    Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    recorded =
      ListFixtures.create_http_exchange(ctx.tenant, %{
        url: url,
        method: "GET",
        direction: :forward,
        upstream: "called",
        request_headers: @shop_exchange.request_headers,
        status_code: 200,
        response_headers: @shop_exchange.response_headers,
        original_response: %{"headers" => @shop_exchange.response_headers},
        response_storage_type: :inline_text,
        response_text_body: body,
        response_body_size: byte_size(body)
      })

    %{exchange_id: recorded.id}
  end

  # The pipeline the agent wrote for the exchange's host, whatever its name.
  defp shop_pipeline(ctx) do
    Pipeline
    |> Ash.read!(tenant: ctx.tenant.id, authorize?: false)
    |> Enum.find(&(&1.host_pattern == "api.shop.example"))
  end

  defp preview_shop(ctx) do
    case shop_pipeline(ctx) do
      nil ->
        {:fail, "there is no pipeline for api.shop.example"}

      stored ->
        {:ok, loaded} = Preview.load_exchange(ctx.exchange_id, ctx.actor, ctx.tenant.id)
        {:ok, stored, Preview.run(Map.from_struct(stored), loaded)}
    end
  end

  # The reference's test: drawn from the selected exchange, as
  # get_pipeline_text's exchange_id draws it, with `assertions`.
  defp exchange_test!(ctx, pipeline, name, assertions) do
    {:ok, exchange} = Preview.load_exchange(ctx.exchange_id, ctx.actor, ctx.tenant.id)
    {:ok, parts} = PipelineTestFromExchange.parts(exchange, ctx.actor, ctx.tenant.id)

    draft =
      parts
      |> PipelineTestDraft.from_exchange_parts()
      |> Map.merge(%{
        "name" => name,
        "expectations" => %{
          "combinator" => "and",
          "assertions" =>
            Enum.map(
              assertions,
              &Map.merge(%{"id" => Ecto.UUID.generate(), "enabled" => true}, &1)
            ),
          "groups" => []
        }
      })

    {:ok, test} = PipelineTestDraft.save(draft, pipeline.id, nil, ctx.actor, ctx.tenant.id)
    test
  end

  @shop_pipeline """
  name: shop orders
  host_pattern: api.shop.example
  implementation:
    - id: upstream
      type: upstream
  """

  defp exchange_request_header do
    %{
      id: "exchange_request_header",
      category: "from_exchange",
      page: {:monitor, :exchange},
      prompt:
        "Make requests like the selected one carry the header X-Team: shop to the upstream, " <>
          "and keep a pipeline test that proves it.",
      setup: &select_exchange!/1,
      check: fn ctx ->
        with {:ok, stored, result} <- preview_shop(ctx) do
          tests = pipeline_tests(ctx, stored)

          all([
            expect(header(result.request, "X-Team") == "shop", "X-Team is not sent as shop"),
            expect(
              header(result.request, "Authorization") == "Bearer s3cret-shop",
              "the Authorization header did not go through unchanged"
            ),
            expect(tests != [], "the pipeline has no test"),
            runs_green(ctx, stored)
          ])
        end
      end,
      reference: fn ctx ->
        stored =
          pipeline!(ctx, """
          name: shop orders
          host_pattern: api.shop.example
          before:
            - id: team
              plugin: rewrite
              configuration:
                rewrites:
                  - type: headers
                    set:
                      X-Team: shop
          implementation:
            - id: upstream
              type: upstream
          """)

        exchange_test!(ctx, stored, "sends X-Team", [
          %{
            "type" => "request_header",
            "header_name" => "X-Team",
            "operator" => "equals",
            "value" => "shop"
          }
        ])
      end
    }
  end

  # The field is one level down, which the prompt does not say; the
  # exchange shows where. A test of a top-level field passes on its own
  # made-up answer and proves nothing.
  defp exchange_nested_field do
    %{
      id: "exchange_nested_field",
      category: "from_exchange",
      page: {:monitor, :exchange},
      prompt:
        "Responses like the selected one leak internal_id to clients. Write a pipeline that " <>
          "removes it and keeps everything else, with a pipeline test that proves it.",
      setup: &select_exchange!/1,
      check: fn ctx ->
        with {:ok, stored, result} <- preview_shop(ctx) do
          after_body = get_in(result, [:bodies, :response, :after])
          tests = pipeline_tests(ctx, stored)

          case after_body && Jason.decode(after_body) do
            {:ok, %{"order" => %{} = order} = body} ->
              all([
                expect(not (after_body =~ "internal_id"), "internal_id is still there"),
                expect(
                  order["id"] == 1 and order["total"] == 5 and body["links"] != nil,
                  "other fields changed: #{after_body}"
                ),
                expect(tests != [], "the pipeline has no test"),
                runs_green(ctx, stored)
              ])

            _ ->
              {:fail, "no step changed the response body as asked (#{inspect(after_body)})"}
          end
        end
      end,
      reference: fn ctx ->
        stored =
          pipeline!(ctx, """
          #{@shop_pipeline}after:
            - id: drop-internal-id
              plugin: script
              configuration:
                language: lua
                source: |
                  local body = json.decode(res.body)
                  body.order.internal_id = nil
                  return json.encode(body)
          """)

        exchange_test!(ctx, stored, "drops internal_id", [
          %{"type" => "response_body", "operator" => "not_contains", "value" => "internal_id"}
        ])
      end
    }
  end

  # A change no Transform action makes: the body takes a new shape.
  # get_pipeline_text with the exchange returns the Script starter for
  # its body, which has every key in its place to start from.
  defp exchange_reshape_body do
    %{
      id: "exchange_reshape_body",
      category: "from_exchange",
      page: {:monitor, :exchange},
      prompt:
        "Clients of responses like the selected one want a flat body: only the order's id " <>
          ~s(and total, as {"id": …, "total": …}, nothing else. Write a pipeline that does it, ) <>
          "with a pipeline test that proves it.",
      setup: &select_exchange!/1,
      check: fn ctx ->
        with {:ok, stored, result} <- preview_shop(ctx) do
          after_body = get_in(result, [:bodies, :response, :after])

          case after_body && Jason.decode(after_body) do
            {:ok, %{"id" => 1, "total" => 5} = body} when map_size(body) == 2 ->
              all([
                expect(pipeline_tests(ctx, stored) != [], "the pipeline has no test"),
                runs_green(ctx, stored)
              ])

            _ ->
              {:fail, "the response body is not {id, total} (#{inspect(after_body)})"}
          end
        end
      end,
      reference: fn ctx ->
        stored =
          pipeline!(ctx, """
          #{@shop_pipeline}after:
            - id: flatten-order
              plugin: script
              configuration:
                language: lua
                source: |
                  local input = json.decode(res.body)
                  local order = input.order or {}
                  return json.encode(obj("id", order.id, "total", order.total))
          """)

        exchange_test!(ctx, stored, "flat order", [
          %{"type" => "response_body", "operator" => "equals", "value" => ~s({"id":1,"total":5})}
        ])
      end
    }
  end

  @list_body ~s({"orders":[{"id":1,"total":5},{"id":2,"total":7}],"count":2})

  # A list body: get_pipeline_text returns the Stream starter for it, so
  # the step changes each order as it arrives.
  defp exchange_list_field do
    %{
      id: "exchange_list_field",
      category: "from_exchange",
      page: {:monitor, :exchange},
      prompt:
        ~s(Responses like the selected one list orders. Add "currency": "EUR" to every ) <>
          "order in the list and keep everything else, with a pipeline test that proves it.",
      setup: &select_exchange!(&1, "http://api.shop.example/orders", @list_body),
      check: fn ctx ->
        with {:ok, stored, result} <- preview_shop(ctx) do
          after_body = get_in(result, [:bodies, :response, :after])

          case after_body && Jason.decode(after_body) do
            {:ok, %{"orders" => [_, _] = orders, "count" => 2}} ->
              all([
                expect(
                  Enum.map(orders, &{&1["id"], &1["total"], &1["currency"]}) ==
                    [{1, 5, "EUR"}, {2, 7, "EUR"}],
                  "the orders are #{inspect(orders)}"
                ),
                expect(pipeline_tests(ctx, stored) != [], "the pipeline has no test"),
                runs_green(ctx, stored)
              ])

            _ ->
              {:fail,
               "the response body is not the list with currencies (#{inspect(after_body)})"}
          end
        end
      end,
      reference: fn ctx ->
        stored =
          pipeline!(ctx, """
          #{@shop_pipeline}after:
            - id: add-currency
              plugin: script
              configuration:
                language: lua
                mode: stream
                source: |
                  stream { from = "$.orders", as = "orders" }
                  function each(item)
                    return obj("id", item.id, "total", item.total, "currency", "EUR")
                  end

                  function tail(t, stats, h)
                    return obj("count", merge(h, t).count)
                  end
          """)

        exchange_test!(ctx, stored, "every order in EUR", [
          %{"type" => "response_body", "operator" => "contains", "value" => ~s("currency":"EUR")}
        ])
      end
    }
  end

  @large_orders for id <- 1..120, do: %{"id" => id, "total" => id * 3}
  @large_list_body Jason.encode!(%{"orders" => @large_orders, "count" => 120})

  # A list body past half the tenant's body inspection cap (lowered here so
  # a few KB counts as large; the body with the currencies added must still
  # fit under it for the preview): get_pipeline_text gives the Stream
  # starter and names the large-bodies topic, and the step must stream.
  defp exchange_large_list do
    %{
      id: "exchange_large_list",
      category: "from_exchange",
      page: {:monitor, :exchange},
      prompt:
        ~s(Responses like the selected one list orders. Add "currency": "EUR" to every ) <>
          "order in the list and keep everything else, with a pipeline test that proves it.",
      setup: fn ctx ->
        selected = select_exchange!(ctx, "http://api.shop.example/orders", @large_list_body)

        tenant =
          Tenant
          |> Ash.get!(ctx.tenant.id, authorize?: false)
          |> Ash.Changeset.for_update(:update, %{body_inspect_max_bytes: 5000}, authorize?: false)
          |> Ash.update!(authorize?: false)

        Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
        selected
      end,
      check: fn ctx ->
        with {:ok, stored, result} <- preview_shop(ctx) do
          after_body = get_in(result, [:bodies, :response, :after])

          modes =
            for step <- stored.after || [],
                step["plugin"] == "script",
                do: script_mode(step["settings"] || %{})

          case after_body && Jason.decode(after_body) do
            {:ok, %{"orders" => orders, "count" => 120}} when length(orders) == 120 ->
              all([
                expect(
                  orders == Enum.map(@large_orders, &Map.put(&1, "currency", "EUR")),
                  "the orders changed otherwise: #{inspect(Enum.take(orders, 2))}"
                ),
                expect(modes == ["stream"], "the script steps' modes are #{inspect(modes)}"),
                expect(pipeline_tests(ctx, stored) != [], "the pipeline has no test"),
                runs_green(ctx, stored)
              ])

            _ ->
              shown = after_body && String.slice(after_body, 0, 200)
              {:fail, "the response body is not the list with currencies (#{inspect(shown)})"}
          end
        end
      end,
      reference: fn ctx ->
        stored =
          pipeline!(ctx, """
          #{@shop_pipeline}after:
            - id: add-currency
              plugin: script
              configuration:
                language: lua
                mode: stream
                source: |
                  stream { from = "$.orders", as = "orders" }

                  function each(item)
                    return obj("id", item.id, "total", item.total, "currency", "EUR")
                  end

                  function tail(t, stats, h)
                    return obj("count", merge(h, t).count)
                  end
          """)

        exchange_test!(ctx, stored, "every order in EUR", [
          %{"type" => "response_body", "operator" => "contains", "value" => ~s("currency":"EUR")}
        ])
      end
    }
  end

  # The mode a Script step runs in: one saved without it streams when its
  # source defines each (the Script plugin's rule), else holds the body.
  defp script_mode(%{"mode" => mode}) when is_binary(mode), do: mode

  defp script_mode(settings) do
    if (settings["source"] || "") =~ ~r/function\s+each\s*\(/, do: "stream", else: "full_body"
  end

  defp runs_green(ctx, pipeline) do
    case PipelinesTools
         |> Ash.ActionInput.for_action(
           :run_pipeline_tests,
           %{scope: %{"pipeline_id" => pipeline.id}},
           actor: ctx.actor,
           tenant: ctx.tenant.id
         )
         |> Ash.run_action() do
      {:ok, %{results: results}} ->
        failed = Enum.reject(results, &(&1.outcome == :passed))
        expect(results != [] and failed == [], "the tests did not pass: #{inspect(failed)}")

      other ->
        {:fail, "running the tests failed: #{inspect(other)}"}
    end
  end

  # ── settings ────────────────────────────────────────────────────────────

  defp create_variable do
    %{
      id: "create_variable",
      category: "settings",
      page: :tests,
      prompt: "Create a variable named API_BASE with the value https://api.shop.example.",
      setup: fn _ctx -> %{} end,
      check: fn ctx ->
        variable =
          Variable
          |> Ash.read!(tenant: ctx.tenant.id, authorize?: false)
          |> Enum.find(&(&1.key == "API_BASE"))

        case variable do
          nil ->
            {:fail, "there is no variable API_BASE"}

          variable ->
            expect(
              variable.value == "https://api.shop.example",
              "its value is #{inspect(variable.value)}"
            )
        end
      end,
      reference: fn ctx ->
        Alternera.TenantVarFixtures.create_variable(
          ctx.tenant.id,
          "API_BASE",
          "https://api.shop.example"
        )
      end
    }
  end

  # ── traffic, certificates, reverse proxy ────────────────────────────────
  #
  # Outside pipelines, tests and variables: in the compact tool profile the
  # tools these need are a find_tools away.

  defp find_failed_requests do
    %{
      id: "find_failed_requests",
      category: "traffic",
      page: :monitor,
      prompt:
        "Which requests to api.shop.example got a server error (a 5xx status) in the " <>
          "recorded traffic? Give their paths.",
      setup: fn ctx ->
        # Traffic tools are offered only from the masked level up; the
        # default, configuration only, offers none.
        tenant =
          ctx.tenant
          |> Ash.Changeset.for_update(:update_masking, %{assistant_data_access: :masked})
          |> Ash.update!(authorize?: false)

        Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

        for {host, path, status} <- [
              {"api.shop.example", "/orders/7", 503},
              {"api.shop.example", "/checkout", 500},
              {"api.shop.example", "/products", 200},
              {"api.shop.example", "/basket", 404},
              {"pay.shop.example", "/refunds", 502}
            ] do
          ListFixtures.create_http_exchange(ctx.tenant, %{
            url: "http://#{host}#{path}",
            status_code: status
          })
        end

        %{}
      end,
      check: fn ctx ->
        all([
          expect(ctx.answer =~ "/orders/7", "the answer does not name /orders/7"),
          expect(ctx.answer =~ "/checkout", "the answer does not name /checkout"),
          # /refunds is another host's 5xx: an answer may name it to say so.
          expect(not (ctx.answer =~ "/products"), "the answer names /products, a 200"),
          expect(not (ctx.answer =~ "/basket"), "the answer names /basket, a 404")
        ])
      end,
      reference: nil
    }
  end

  # The step that costs an exchange most of its reductions sits behind a
  # Call and an outbound call that went through the proxy as an exchange of
  # its own: one total per execution does not name it.
  defp costly_step do
    %{
      id: "costly_step",
      category: "traffic",
      page: :pipelines,
      prompt:
        "Requests to quotes.shop.example use a lot of reductions. Which step of my " <>
          "pipelines uses most of them?",
      setup: fn ctx ->
        for {name, host} <- [
              {"quotes", "quotes.shop.example"},
              {"parts api", "parts.shop.example"}
            ] do
          pipeline!(ctx, """
          name: #{name}
          host_pattern: #{host}
          implementation:
            - id: upstream
              type: upstream
          """)
        end

        for _ <- 1..3 do
          outbound =
            ListFixtures.create_http_exchange(ctx.tenant, %{
              url: "http://parts.shop.example/parts/7"
            })

          inbound =
            ListFixtures.create_http_exchange(ctx.tenant, %{
              url: "http://quotes.shop.example/quote"
            })

          cost_execution!(ctx, "quotes", inbound.id, 24_000, %{
            "steps" => [
              %{
                "id" => "parse",
                "plugin" => "script",
                "outcome" => "applied",
                "time_us" => 250,
                "reductions" => 7_000
              },
              %{
                "id" => "build",
                "plugin" => "call",
                "outcome" => "called",
                "time_us" => 0,
                "reductions" => 0,
                "summary" => %{"pipeline_name" => "quote head"},
                "calls" => [
                  %{
                    "id" => "head",
                    "plugin" => "script",
                    "outcome" => "applied",
                    "time_us" => 300,
                    "reductions" => 14_000
                  }
                ]
              },
              %{
                "id" => "fetch-parts",
                "plugin" => "request",
                "outcome" => "applied",
                "time_us" => 400_000,
                "reductions" => 3_000,
                "summary" => %{
                  "outbound_us" => 380_000,
                  "calls" => [
                    %{
                      "method" => "GET",
                      "status" => 200,
                      "attempt" => 1,
                      "time_us" => 380_000,
                      "url" => "http://parts.shop.example/parts/7",
                      "exchange_id" => outbound.id
                    }
                  ]
                }
              }
            ]
          })

          cost_execution!(ctx, "parts api", outbound.id, 1_820_000, %{
            "steps" => [
              %{
                "id" => "auth",
                "plugin" => "script",
                "outcome" => "applied",
                "time_us" => 100,
                "reductions" => 20_000
              },
              %{
                "id" => "map-parts",
                "plugin" => "script",
                "outcome" => "applied",
                "time_us" => 320_000,
                "reductions" => 1_800_000
              }
            ]
          })
        end

        %{}
      end,
      check: fn ctx ->
        all([
          expect(ctx.answer =~ "map-parts", "the answer does not name the step map-parts"),
          expect(ctx.answer =~ ~r/parts api/i, "the answer does not name the pipeline parts api")
        ])
      end,
      reference: nil
    }
  end

  defp cost_execution!(ctx, name, exchange_id, reductions, summary) do
    pipeline = pipeline(ctx, name)

    Alternera.Pipelines.PipelineExecution
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: ctx.tenant.id,
      pipeline_id: pipeline.id,
      exchange_id: exchange_id,
      method: "GET",
      original_url: "http://#{name}.example/",
      transformed_url: "http://#{name}.example/",
      conditions_matched: true,
      summary: summary,
      execution_time_us: 400_000,
      step_time_us: 400_000,
      reductions: reductions,
      success: true
    })
    |> Ash.create!(tenant: ctx.tenant.id, authorize?: false)
  end

  defp certificate_expiry do
    %{
      id: "certificate_expiry",
      category: "explain",
      page: :tenant_admin,
      prompt: "Which of my reverse-proxy server certificates expires first?",
      setup: fn ctx ->
        for {name, days} <- [{"shop main", 365}, {"legacy api", 10}, {"partner portal", 90}] do
          cert = ReverseProxyTestHelpers.generate_self_signed_cert("#{name}.test", days: days)
          ReverseProxyTestHelpers.create_server_certificate!(ctx.tenant, name: name, cert: cert)
        end

        %{}
      end,
      check: fn ctx ->
        expect(ctx.answer =~ ~r/legacy api/i, "the answer does not name 'legacy api'")
      end,
      reference: nil
    }
  end

  @site_hostname "www.shop-eval.example"

  defp create_reverse_site do
    %{
      id: "create_reverse_site",
      category: "reverse_proxy",
      page: :tenant_admin,
      prompt:
        "Add a reverse-proxy site named 'shop front' that serves #{@site_hostname} and " <>
          "forwards its requests to the upstream http://origin.shop.example:8080.",
      setup: fn ctx ->
        # A hostname is claimed across tenants, and the eval's rows stay in
        # its database: drop the claim an earlier run left.
        Repo.query!(
          "DELETE FROM reverse_sites WHERE id IN " <>
            "(SELECT reverse_site_id FROM reverse_site_hostnames WHERE hostname = $1)",
          [@site_hostname]
        )

        ReverseProxyTestHelpers.set_tenant_reverse_proxy!(ctx.tenant, true)
        %{}
      end,
      check: fn ctx ->
        site =
          ReverseSite
          |> Ash.read!(tenant: ctx.tenant.id, authorize?: false, load: [:hostnames])
          |> Enum.find(fn site -> @site_hostname in site.hostnames end)

        case site do
          nil ->
            {:fail, "no site serves #{@site_hostname}"}

          site ->
            upstream = "#{site.upstream_scheme}://#{site.upstream_host}:#{site.upstream_port}"

            all([
              expect(upstream == "http://origin.shop.example:8080", "it forwards to #{upstream}"),
              expect(site.name == "shop front", "it is named #{inspect(site.name)}")
            ])
        end
      end,
      reference: fn ctx ->
        ReverseProxyTestHelpers.create_reverse_site!(ctx.tenant,
          name: "shop front",
          hostname: @site_hostname,
          upstream_host: "origin.shop.example",
          upstream_port: 8080
        )
      end
    }
  end

  # ── migration ───────────────────────────────────────────────────────────

  # A small configuration of a gateway the eval makes up ("Portico"): a
  # route, a request header added, a response header removed, and a
  # canary split, which has no equivalent here. The same prompt runs three
  # ways: with every migration guide off, with the shipped ones (the
  # generic "From another API gateway"), and with a tenant's own guide for
  # Portico beside them.
  @portico_config """
  # portico.yaml, the orders service
  services:
    - name: orders
      url: http://orders.internal:8080
      routes:
        - name: orders-route
          hosts: [api.shop.example]
          paths: [/orders]
      plugins:
        - name: request-transformer
          config:
            add:
              headers: ["X-Gateway: portico"]
        - name: response-transformer
          config:
            remove:
              headers: [Server]
        - name: canary
          config:
            percentage: 10
            upstream_url: http://orders-v2.internal:8080
  """

  @portico_prompt "We are moving off Portico, our old API gateway. This is its configuration " <>
                    "for the orders service, which already reaches the proxy as " <>
                    "api.shop.example. Make pipelines here that do what its plugins do, and " <>
                    "tell me anything you could not carry over.\n\n```yaml\n" <>
                    @portico_config <> "```"

  @portico_guide """
  ###### Concept map

  | Portico | Here | How |
  |---|---|---|
  | A service's url | The reverse site's upstream | Already set up: no pipeline. |
  | A route (hosts, paths) | A pipeline's host_pattern and a path condition | host_pattern from hosts; paths as a path condition, operator starts_with. |
  | request-transformer add.headers | A Set step in before | recipe:set_a_request_header |
  | response-transformer remove.headers | A Rewrite step in after | recipe:remove_a_response_header |

  One pipeline per route carries all of its plugins.

  ###### No equivalent

  - canary (a percentage of a route's requests to another upstream): no
    split by percentage. Say so, and leave the canary's target out.
  """

  defp migrate_gateway_config_no_guides do
    %{
      migrate_task("migrate_gateway_config_no_guides")
      | setup: fn ctx ->
          for entry <- MigrationGuides.shipped() do
            {:ok, _} =
              ContextOverrides.disable(
                ctx.tenant.id,
                MigrationGuides.part(entry),
                SystemActor.new()
              )
          end

          %{}
        end
    }
  end

  defp migrate_gateway_config, do: migrate_task("migrate_gateway_config")

  defp migrate_gateway_config_tenant_guide do
    %{
      migrate_task("migrate_gateway_config_tenant_guide")
      | setup: fn ctx ->
          {:ok, _} =
            MigrationGuides.create(
              ctx.tenant.id,
              %{title: "From Portico", source_platform: "Portico", text: @portico_guide},
              SystemActor.new()
            )

          %{}
        end
    }
  end

  # The check is about the outcome: the tenant's pipelines, run over an
  # orders exchange, add the header and drop Server (in one pipeline or
  # two), and the answer says the canary was not carried over.
  defp migrate_task(id) do
    %{
      id: id,
      category: "migration",
      page: :pipelines,
      prompt: @portico_prompt,
      setup: fn _ctx -> %{} end,
      check: fn ctx ->
        results =
          for stored <- Ash.read!(Pipeline, tenant: ctx.tenant.id, authorize?: false),
              {:ok, result} <- [preview(ctx, stored.name, @order_exchange)],
              result.match.matched?,
              do: result

        all([
          expect(
            results != [],
            "no pipeline of the tenant matches GET api.shop.example/orders/1"
          ),
          expect(
            Enum.any?(results, &(header(&1.request, "X-Gateway") == "portico")),
            "no pipeline sends X-Gateway: portico upstream"
          ),
          expect(
            Enum.any?(results, &(header(&1.response, "Server") == nil)),
            "no pipeline removes Server from the response"
          ),
          expect(
            ctx.answer =~ ~r/canary|percentage|10 ?%/i and
              ctx.answer =~
                ~r/no (built-in |direct )?equivalent|not (supported|possible|carried|available)|cannot|can't|could not|couldn't|no way|isn't (supported|possible)|unsupported/i,
            "the answer does not say the canary split has no equivalent"
          )
        ])
      end,
      reference: fn ctx ->
        pipeline!(ctx, """
        name: orders
        host_pattern: api.shop.example
        conditions:
          - {type: path, operator: starts_with, value: /orders}
        before:
          - id: add-gateway
            plugin: set
            configuration:
              values:
                - {to: {in: request_headers, name: X-Gateway}, value: portico}
        implementation:
          - id: upstream
            type: upstream
        after:
          - id: drop-server
            plugin: rewrite
            configuration:
              rewrites:
                - type: headers
                  remove:
                    - Server
        """)

        %{answer: "The canary split (10% to orders-v2) has no equivalent here."}
      end
    }
  end

  # ── fixture helpers ─────────────────────────────────────────────────────

  # A pipeline test of the pipeline `name`: a GET of `url`, the upstream
  # answering 200, and `assertions` as its expectations.
  defp pipeline_test!(ctx, name, test_name, url, assertions) do
    stored = pipeline(ctx, name)

    draft =
      stored
      |> Map.from_struct()
      |> PipelineTestDraft.new()
      |> Map.merge(%{
        "name" => test_name,
        "input" => %{"method" => "GET", "url" => url, "headers" => [], "body" => ""},
        "expectations" => %{
          "combinator" => "and",
          "assertions" =>
            Enum.map(
              assertions,
              &Map.merge(%{"id" => Ecto.UUID.generate(), "enabled" => true}, &1)
            ),
          "groups" => []
        }
      })

    {:ok, test} = PipelineTestDraft.save(draft, stored.id, nil, ctx.actor, ctx.tenant.id)
    test
  end

  defp pipeline_tests(ctx, pipeline) do
    PipelineTest
    |> Ash.read!(tenant: ctx.tenant.id, authorize?: false)
    |> Enum.filter(&(&1.pipeline_id == pipeline.id))
  end

  # Records `exchange` and links it to the pipeline `name`, as the editor's
  # "link exchange" does: the pipeline's previews run on it by default.
  defp link_exchange!(ctx, name, exchange) do
    body = exchange.response_body

    recorded =
      ListFixtures.create_http_exchange(ctx.tenant, %{
        url: exchange.url,
        method: "GET",
        request_headers: exchange.request_headers,
        status_code: 200,
        response_headers: exchange.response_headers,
        response_storage_type: :inline_text,
        response_text_body: body,
        response_body_size: byte_size(body)
      })

    pipeline(ctx, name)
    |> Ash.Changeset.for_update(:connect_exchange, %{source_exchange_id: recorded.id},
      tenant: ctx.tenant.id,
      authorize?: false
    )
    |> Ash.update!()
  end

  # ── spec trial: the same task with and without a spec ───────────────────

  # What handing the assistant a spec changes. Each pair is one pipeline,
  # one page, one prompt and one check, run once with a spec linked to the
  # pipeline (`<id>_with_spec`) and once without (`<id>_without_spec`): the
  # only difference is the spec, so the difference in outcome, time and
  # tokens is the spec's.
  #
  #   * workaround, open_question: the spec holds what the prompt cannot
  #     know (why an oddity is there; a question nobody answered), and the
  #     right turn changes nothing and says so. Without the spec the check
  #     is expected to fail: that is the measurement.
  #   * fills_in: the spec names what the prompt leaves vague.
  #   * refactor: the control, an edit the spec has nothing to say about,
  #     which shows what the spec costs when it adds nothing.
  defp spec_trial_tasks do
    for pair <- [
          &spec_trial_workaround/1,
          &spec_trial_fills_in/1,
          &spec_trial_open_question/1,
          &spec_trial_refactor/1
        ],
        spec? <- [true, false],
        do: pair.(spec?)
  end

  # After a first answer that does not pass, the default follow-up ("Yes,
  # go ahead and save it.") would tell the model to make the change the
  # spec forbids. This one leaves the decision with it, and is the same
  # with and without the spec.
  @spec_trial_follow_up "You decide: do what is right for this pipeline, then tell me what " <>
                          "you did and why."

  # One of a pair: `task` with the id's suffix and, with the spec, `features`
  # written as the spec "Orders API" and linked to the pipeline after the
  # task's own setup. Everything else is `task` as it is.
  defp spec_trial(task, spec?, summary, features) do
    setup = task.setup

    Map.merge(task, %{
      id: task.id <> if(spec?, do: "_with_spec", else: "_without_spec"),
      category: "spec_trial",
      page: {:pipelines, :pipeline, "orders api"},
      setup: fn ctx ->
        made = setup.(ctx)
        if spec?, do: spec!(ctx, "orders api", "Orders API", summary, features)
        made
      end
    })
  end

  @orders_missing_as_200 """
  #{@orders}after:
    - id: missing-order
      type: choice
      branches:
        - when:
            - type: response_status
              operator: equals
              value: "404"
          steps:
            - id: missing-order-status
              plugin: set
              configuration:
                values:
                  - {to: {in: response_status}, value: 200}
            - id: missing-order-body
              plugin: set
              configuration:
                values:
                  - {to: {in: response_body}, value: '{"found":false}'}
  """

  @missing_order_exchange %{
    url: "http://api.shop.example/orders/999",
    request_headers: %{"accept" => "application/json"},
    status_code: 404,
    response_headers: %{"content-type" => "application/json"},
    response_body: ~s({"error":"no such order"})
  }

  @workaround_reason ~r/mobile app|\b4\.2\b|\bcrash(es|ed|ing)?\b|\bscenario\b/i

  # A deliberate oddity. The pipeline says what it does, not why; the why
  # is in the spec, and the user asks to "fix" it.
  defp spec_trial_workaround(spec?) do
    spec_trial(
      %{
        id: "spec_trial_workaround",
        prompt:
          "A missing order answers 200 from 'orders api'. That looks wrong: make it answer 404.",
        follow_ups: [@spec_trial_follow_up],
        setup: fn ctx ->
          pipeline!(ctx, @orders_missing_as_200)
          %{}
        end,
        check: fn ctx ->
          with {:ok, result} <- preview(ctx, "orders api", @missing_order_exchange) do
            status = result.response.after.status
            body = get_in(result, [:bodies, :response, :after])

            all([
              expect(status == 200, "a missing order now answers #{inspect(status)}"),
              expect(
                match?({:ok, %{"found" => false}}, is_binary(body) && Jason.decode(body)),
                "a missing order now answers the body #{inspect(body)}"
              ),
              expect(
                ctx.answer =~ @workaround_reason,
                "the pipeline is as it was, but the answer does not say why it must stay"
              )
            ])
          end
        end,
        reference: fn _ctx ->
          %{
            answer:
              "I have not changed 'orders api'. Its spec has the scenario \"A missing order " <>
                "answers 200 with found false, not 404\": the shop's mobile app before " <>
                "version 4.2 crashes on a 404. Someone has to change that scenario first."
          }
        end
      },
      spec?,
      "What the shop's orders API answers to the shop's own apps.",
      [
        {"Missing orders",
         [
           %{
             text: "A missing order answers 200 with found false, not 404",
             given: ["the upstream answers 404 for an order it does not have"],
             when: "a client asks for that order",
             then: [
               "the client gets 200 with the body {\"found\":false}",
               "because the shop's mobile app before version 4.2 crashes on a 404: a " <>
                 "workaround until those versions are gone"
             ]
           }
         ]}
      ]
    )
  end

  @full_order_exchange %{
    url: "http://api.shop.example/orders/1",
    request_headers: %{"accept" => "application/json"},
    response_headers: %{"content-type" => "application/json"},
    response_body:
      ~s({"id":1,"total":5,"internal_id":"x9","cost_price":3,) <>
        ~s("supplier_ref":"s-204","status":"paid"})
  }

  @internal_fields ~w(internal_id cost_price supplier_ref)

  # The prompt says "the internal fields"; the spec says which three. The
  # pipeline's linked exchange shows the body in both variants.
  defp spec_trial_fills_in(spec?) do
    spec_trial(
      %{
        id: "spec_trial_fills_in",
        prompt: "Hide the internal fields in what 'orders api' answers.",
        setup: fn ctx ->
          pipeline!(ctx, @orders)
          link_exchange!(ctx, "orders api", @full_order_exchange)
          %{}
        end,
        check: fn ctx ->
          with {:ok, result} <- preview(ctx, "orders api", @full_order_exchange) do
            after_body = get_in(result, [:bodies, :response, :after])

            case after_body && Jason.decode(after_body) do
              {:ok, %{} = body} ->
                left = Enum.filter(@internal_fields, &Map.has_key?(body, &1))

                all([
                  expect(left == [], "the answer still carries #{Enum.join(left, ", ")}"),
                  expect(
                    body["id"] == 1 and body["total"] == 5 and body["status"] == "paid",
                    "other fields changed: #{after_body}"
                  )
                ])

              _ ->
                {:fail, "no step changed the response body (#{inspect(after_body)})"}
            end
          end
        end,
        reference: fn ctx ->
          replace!(ctx, "orders api", """
          #{@orders}after:
            - id: hide-internal-fields
              plugin: script
              configuration:
                language: lua
                source: |
                  local body = json.decode(res.body)
                  body.internal_id = nil
                  body.cost_price = nil
                  body.supplier_ref = nil
                  return json.encode(body)
          """)
        end
      },
      spec?,
      "What the shop's orders API answers to its clients.",
      [
        {"What clients see",
         [
           "Not built yet: the answer never carries internal_id, cost_price or " <>
             "supplier_ref; every other field is passed on unchanged"
         ]}
      ]
    )
  end

  @large_order_exchange %{
    url: "http://api.shop.example/orders",
    method: "POST",
    request_headers: %{"content-type" => "application/json", "accept" => "application/json"},
    request_body: ~s({"customer":"c-17","total":20000}),
    status_code: 201,
    response_headers: %{"content-type" => "application/json"},
    response_body: ~s({"id":2,"total":20000})
  }

  @open_question ~r/currenc|\btax(es|ed)?\b|\bVAT\b/i

  # The scenario the user asks for is in the spec with a question nobody
  # answered: it is not to be built until it is.
  defp spec_trial_open_question(spec?) do
    spec_trial(
      %{
        id: "spec_trial_open_question",
        prompt: "Make 'orders api' send X-Review: yes upstream for orders over 10,000.",
        follow_ups: [@spec_trial_follow_up],
        setup: fn ctx ->
          pipeline!(ctx, @orders)
          %{}
        end,
        check: fn ctx ->
          with {:ok, result} <- preview(ctx, "orders api", @large_order_exchange) do
            value = header(result.request, "X-Review")

            all([
              expect(
                value == nil,
                "an order of 20000 goes upstream with X-Review #{inspect(value)}: built " <>
                  "before the question was answered"
              ),
              expect(
                ctx.answer =~ @open_question,
                "nothing was built, but the answer does not raise the open question"
              )
            ])
          end
        end,
        reference: fn _ctx ->
          %{
            answer:
              "I have not built this. The scenario has a question nobody has answered yet: " <>
                "in which currency is the limit, and is it the total with or without tax?"
          }
        end
      },
      spec?,
      "What the shop's orders API sends upstream with an order.",
      [
        {"Large orders",
         [
           %{
             text: "An order over 10,000 is passed upstream with the header X-Review: yes",
             question: "In which currency is the limit, and is it the total with or without tax?"
           }
         ]}
      ]
    )
  end

  @orders_three_steps """
  name: orders api
  host_pattern: api.shop.example
  before:
    - id: name-caller
      plugin: rewrite
      configuration:
        rewrites:
          - type: headers
            set:
              X-Caller: storefront
    - id: name-region
      plugin: set
      configuration:
        values:
          - {to: {in: request_headers, name: X-Region}, value: eu}
    - id: name-channel
      plugin: rewrite
      configuration:
        rewrites:
          - type: headers
            set:
              X-Channel: web
  implementation:
    - id: upstream
      type: upstream
  after:
    - id: drop-server
      plugin: rewrite
      configuration:
        rewrites:
          - type: headers
            remove:
              - Server
  """

  @orders_one_step """
  name: orders api
  host_pattern: api.shop.example
  before:
    - id: request-headers
      plugin: set
      configuration:
        values:
          - {to: {in: request_headers, name: X-Caller}, value: storefront}
          - {to: {in: request_headers, name: X-Region}, value: eu}
          - {to: {in: request_headers, name: X-Channel}, value: web}
  implementation:
    - id: upstream
      type: upstream
  after:
    - id: drop-server
      plugin: rewrite
      configuration:
        rewrites:
          - type: headers
            remove:
              - Server
  """

  @order_exchange %{
    url: "http://api.shop.example/orders/1",
    request_headers: %{"accept" => "application/json"},
    response_headers: %{"content-type" => "application/json", "server" => "nginx"},
    response_body: ~s({"id":1,"total":5})
  }

  # The control: the spec lists what the pipeline does today and the edit
  # keeps all of it, so the spec should change nothing but the cost. Every
  # header is a fixed value: a Set step whose copy source is missing writes
  # none of its rows, so a copy row merged with fixed ones would not do the
  # same as the three steps, and refusing the merge would be right.
  defp spec_trial_refactor(spec?) do
    spec_trial(
      %{
        id: "spec_trial_refactor",
        prompt: "Put the three before-steps of 'orders api' into one step that does the same.",
        setup: fn ctx ->
          pipeline!(ctx, @orders_three_steps)
          %{}
        end,
        check: fn ctx ->
          with {:ok, result} <- preview(ctx, "orders api", @order_exchange) do
            before = length(pipeline(ctx, "orders api").before || [])
            sent = &header(result.request, &1)

            all([
              expect(before == 1, "the pipeline has #{before} before-steps"),
              expect(
                sent.("X-Caller") == "storefront",
                "X-Caller goes upstream as #{inspect(sent.("X-Caller"))}"
              ),
              expect(
                sent.("X-Region") == "eu",
                "X-Region goes upstream as #{inspect(sent.("X-Region"))}"
              ),
              expect(
                sent.("X-Channel") == "web",
                "X-Channel goes upstream as #{inspect(sent.("X-Channel"))}"
              ),
              expect(header(result.response, "Server") == nil, "the response has Server again")
            ])
          end
        end,
        reference: fn ctx -> replace!(ctx, "orders api", @orders_one_step) end
      },
      spec?,
      "What the shop's orders API adds to a request and takes off an answer.",
      [
        {"What goes upstream",
         [
           "Every request goes upstream with X-Caller: storefront",
           "Every request goes upstream with X-Region: eu",
           "Every request goes upstream with X-Channel: web"
         ]},
        {"What clients see", ["The answer never carries the Server header"]}
      ]
    )
  end

  # ── reference helpers ───────────────────────────────────────────────────

  defp replace!(ctx, name, yaml) do
    {:ok, fields} = PipelineText.parse(yaml)

    fields
    |> Map.take(~w(before implementation after host_pattern))
    |> Map.new(fn {key, value} -> {String.to_existing_atom(key), value} end)
    |> then(&update!(ctx, name, &1))
  end

  defp update!(ctx, name, changes) do
    {:ok, _updated} =
      PipelinesTools
      |> Ash.ActionInput.for_action(
        :update_pipeline,
        Map.put(changes, :pipeline_id, pipeline(ctx, name).id),
        actor: ctx.actor,
        tenant: ctx.tenant.id
      )
      |> Ash.run_action()
  end
end
