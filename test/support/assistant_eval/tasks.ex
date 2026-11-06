defmodule AlterneraProxy.AssistantEval.Tasks do
  @moduledoc """
  The assistant eval's tasks (`AlterneraProxy.AssistantEval`): what users
  ask the assistant to do, each with what it starts from and a check of the
  result that asks no model.

  A task is a map:

    * `:id`, `:category` (`explain`, `pipeline_edit`, `pipeline_create`,
      `script`, `tests`, `settings`, `traffic`, `reverse_proxy`) and
      `:prompt`, the user's message;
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
      without a model. The eval's own test applies it to show the check
      fails before it and passes after (`assistant_eval_reference_test.exs`),
      so a check that cannot fail, or that a right answer cannot pass, is
      caught without spending a model run. Nil when there is none yet.

  Add a task here when users ask for something the assistant gets wrong;
  keep its check about the outcome, never about which tools were called.
  """

  use Boundary, top_level?: true, check: [in: false, out: false]

  import AlterneraProxy.AssistantEval

  alias AlterneraProxy.ExportImport.PipelineText
  alias AlterneraProxy.ListFixtures
  alias AlterneraProxy.Mcp.PipelinesTools
  alias AlterneraProxy.Proxy.ReverseSite
  alias AlterneraProxy.Repo
  alias AlterneraProxy.ReverseProxyTestHelpers
  alias AlterneraProxy.Testing.PipelineTest
  alias AlterneraProxy.Testing.Test
  alias AlterneraProxy.Testing.TestMatcher
  alias AlterneraProxy.Testing.Variable

  @orders """
  name: orders api
  host_pattern: api.shop.example
  implementation:
    - id: upstream
      plugin: upstream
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
      plugin: upstream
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
      disable_pipeline(),
      change_host(),
      change_host_in_draft(),
      create_maintenance_pipeline(),
      script_request_header(),
      script_response_body(),
      script_fix(),
      create_mock(),
      create_pipeline_test(),
      create_variable(),
      find_failed_requests(),
      certificate_expiry(),
      create_reverse_site()
    ]
  end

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
        plugin: upstream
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
            plugin: upstream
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
      plugin: upstream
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
        AlterneraProxy.TenantVarFixtures.create_variable(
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

        AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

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
