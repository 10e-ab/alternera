defmodule AlterneraWeb.SimulationLiveTest do
  @moduledoc """
  A simulation's page: making one, changing every part of it, what it warns
  of, and who may. Starting one is `SimulationLive.StartTest`'s, the sums and
  the rules' reach `SimulationLive.FormTest`'s.
  """
  use AlterneraWeb.ConnCase, async: true

  import Alternera.SimulatorFixtures
  import Alternera.TestHelpers, only: [log_in_user: 2]
  import Phoenix.LiveViewTest

  alias Alternera.MaskingFixtures
  alias Alternera.Pipelines.Pipeline
  alias Alternera.SettingsCache
  alias Alternera.SystemActor
  alias Alternera.TenantFeatures
  alias Alternera.Testing.Environment
  alias Alternera.Testing.Simulation
  alias Alternera.Testing.SimulationRun
  alias Alternera.Testing.Test

  @unmasked %{mask_headers: [], mask_query_params: [], mask_body_patterns: []}
  @secret "not-to-be-shown"

  setup %{conn: conn} do
    ctx = simulating(@unmasked)
    kim = MaskingFixtures.member(ctx.tenant, "developer", %{name: "Kim"})
    Map.merge(%{ctx | developer: kim}, %{conn: log_in_user(conn, kim)})
  end

  defp open(ctx, id \\ "new") do
    {:ok, view, _html} = live(ctx.conn, "/tests/simulations/#{id}")
    view
  end

  defp click(view, selector), do: view |> element(selector) |> render_click()
  defp type(view, params), do: view |> form("#simulation-form", params) |> render_change()

  defp save(view, params \\ %{}),
    do: view |> form("#simulation-form", params) |> render_submit()

  defp only(ctx) do
    [simulation] = Simulation.list!(actor: ctx.developer, tenant: ctx.tenant.id)
    simulation
  end

  defp stored(ctx, simulation),
    do: Ash.get!(Simulation, simulation.id, actor: ctx.developer, tenant: ctx.tenant.id)

  defp secretive(ctx, attrs) do
    saved_request(
      ctx,
      "https://kim:#{@secret}@orders.example.com/#{@secret}?token=#{@secret}",
      Map.merge(
        %{
          content: %{
            headers: [%{name: "authorization", value: @secret, enabled: true}],
            body: @secret
          }
        },
        attrs
      )
    )
  end

  # Seeded: a step need not be one that could run.
  defp pipeline(ctx, attrs) do
    Ash.Seed.seed!(
      Pipeline,
      Map.merge(%{tenant_id: ctx.tenant.id, host_pattern: "*", enabled: true}, attrs),
      tenant: ctx.tenant.id
    )
  end

  defp add_request(view, saved) do
    click(view, "#simulation-add-request")
    click(view, "#simulation-requests-add-#{saved.id}")
  end

  defp choose(view, key, mocks) do
    click(view, "#simulation-choose-mocks-#{key}")
    for mock <- mocks, do: click(view, "#simulation-mock-#{mock.id}")
    click(view, "#simulation-mocks-use")
  end

  describe "a new one" do
    test "is made part by part and saved", ctx do
      saved = secretive(ctx, %{name: "Create order", method: "POST"})
      payment = mock(ctx, %{name: "Payment accepted"})
      stock = mock(ctx, %{name: "Stock levels", enabled: true})
      pipeline = pipeline(ctx, %{name: "New number", private: true})
      pipeline(ctx, %{name: "Public one"})

      view = open(ctx)
      assert has_element?(view, "h1", "New simulation")
      assert has_element?(view, "#simulation-start[disabled]")
      assert has_element?(view, "#simulation-start-why", "Save it before you start it")
      refute has_element?(view, "#simulation-runs")

      assert has_element?(
               view,
               "#simulation-nav-runs[aria-disabled=true], #simulation-nav-runs[disabled]"
             )

      refute has_element?(view, "#simulation-unsaved-guard")

      add_request(view, saved)
      assert has_element?(view, "#simulation-send-s1-call", "POST orders.example.com")
      assert has_element?(view, "#simulation-unsaved-guard")
      refute has_element?(view, "#simulation-send-s1-pipeline option", "Public one")

      click(view, "#simulation-add-rule")
      rule = "#simulation-rule-r2"
      assert has_element?(view, "#{rule}-editor")
      type(view, %{"rule" => %{"r2" => %{"host" => "*.payments.example.com"}}})

      view
      |> element("#{rule}-editor-add-condition")
      |> render_change(%{"condition_type" => "path"})

      view
      |> element("#{rule}-editor-condition-0-pattern")
      |> render_blur(%{"value" => "/pay"})

      assert has_element?(
               view,
               "#{rule}-conditions",
               "Path Pattern equals without query params /pay"
             )

      click(view, "#{rule}-edit")
      refute has_element?(view, "#{rule}-editor")
      choose(view, "r2", [payment, stock])
      assert has_element?(view, "#simulation-mocks-r2", "Answers only simulations")
      assert has_element?(view, "#simulation-mocks-r2", "Answers ordinary traffic too")

      type(view, %{"rest" => %{"answer" => "mock"}})
      choose(view, "rest", [stock])

      save(view, %{
        "simulation" => %{"name" => "Black Friday", "minutes" => "0.5", "stop" => "20"},
        "send" => %{
          "s1" => %{
            "rate" => "20",
            "per" => "hour",
            "volume" => "1.5",
            "pipeline_id" => pipeline.id
          }
        }
      })

      simulation = only(ctx)
      assert_patch(view, "/tests/simulations/#{simulation.id}")
      assert has_element?(view, "h1", "Black Friday")
      refute has_element?(view, "#simulation-start[disabled]")
      refute has_element?(view, "#simulation-unsaved-guard")
      assert has_element?(view, "#simulation-saved-at")
      refute has_element?(view, "#simulation-latest-run")
      click(view, "#simulation-nav-runs")
      assert has_element?(view, "#simulation-runs-empty")
      click(view, "#simulation-nav-setup")

      assert %{
               name: "Black Friday",
               duration_seconds: 30,
               stop_at_failed_percent: 20,
               environment_id: nil
             } = simulation

      assert [
               %{
                 "rate" => 20,
                 "per" => "hour",
                 "volume" => 1.5,
                 "saved_request_id" => saved_id,
                 "pipeline_id" => pipeline_id
               }
             ] = simulation.send_rows

      assert {saved_id, pipeline_id} == {saved.id, pipeline.id}

      assert [
               %{
                 "host_pattern" => "*.payments.example.com",
                 "conditions" => [%{"type" => "path", "pattern" => "/pay"}],
                 "answer" => "mock",
                 "mock_ids" => mock_ids
               }
             ] = simulation.answer_rules

      assert mock_ids == [payment.id, stock.id]
      assert simulation.rest_mock_ids == [stock.id]
    end

    test "says at the fields what keeps it from being saved", ctx do
      view = open(ctx)
      click(view, "#simulation-add-rule")
      refute has_element?(view, "#simulation-name-error")
      refute has_element?(view, "#simulation-rule-r1-host-error")

      type(view, %{"simulation" => %{"minutes" => "ten"}})
      assert has_element?(view, "#simulation-minutes-error")
      assert has_element?(view, "#simulation-minutes[value='ten']")

      save(view)
      assert has_element?(view, "#simulation-problems", "Not saved")
      assert has_element?(view, "#simulation-name-error")
      assert has_element?(view, "#simulation-rule-r1-host-error")
      assert has_element?(view, "#simulation-mocks-r1-error")
      assert Simulation.list!(actor: ctx.developer, tenant: ctx.tenant.id) == []
    end

    test "cannot take another's name", ctx do
      simulation(ctx, %{name: "Orders"})
      view = open(ctx)
      save(view, %{"simulation" => %{"name" => "Orders"}})
      assert has_element?(view, "#simulation-problems", "Another simulation has this name")
      assert length(Simulation.list!(actor: ctx.developer, tenant: ctx.tenant.id)) == 1
    end
  end

  describe "a saved one" do
    setup ctx do
      environment =
        Environment
        |> Ash.Changeset.for_create(:create, %{name: "QA"}, tenant: ctx.tenant.id)
        |> Ash.create!(tenant: ctx.tenant.id, authorize?: false)

      pipeline = pipeline(ctx, %{name: "Mark", private: true})

      outside =
        pipeline(ctx, %{
          name: "Create order",
          before: [
            %{
              "plugin" => "sqs",
              "id" => "tell",
              "settings" => %{}
            }
          ]
        })

      order = secretive(ctx, %{name: "Create order", method: "POST"})
      list = saved_request(ctx, "http://orders.example.com/list", %{name: "List orders"})

      simulation =
        simulation(ctx, %{
          name: "Orders",
          environment_id: environment.id,
          duration_seconds: 90,
          stop_at_failed_percent: 35,
          send_rows: [
            send_row(order, %{"rate" => 0.5, "volume" => 4, "pipeline_id" => pipeline.id}),
            send_row(list, %{"rate" => 60, "per" => "minute", "volume" => 1, "pipeline_id" => nil})
          ],
          answer_rules: [
            rule("a", "real", %{
              "host_pattern" => "orders.example.com",
              "conditions" => [%{"type" => "method", "value" => "GET"}],
              "pipeline_id" => pipeline.id,
              "allow_writes" => true
            }),
            rule("b", "mock", %{
              "host_pattern" => nil,
              "conditions" => [],
              "mock_ids" => [mock(ctx).id]
            })
          ],
          rest_mock_ids: [mock(ctx).id],
          allowed_steps: ["#{outside.id}/tell"]
        })

      Map.merge(ctx, %{
        simulation: simulation,
        environment: environment,
        outside: outside,
        order: order
      })
    end

    test "is saved again as it was", ctx do
      view = open(ctx, ctx.simulation.id)
      assert has_element?(view, "#simulation-minutes[value='1.5']")
      # What the browser posts is every field as it stands.
      type(view, %{})
      refute has_element?(view, "#simulation-unsaved-guard")
      save(view)

      fields = ~w(name environment_id duration_seconds stop_at_failed_percent send_rows
        answer_rules rest_mock_ids allowed_steps)a

      assert Map.take(stored(ctx, ctx.simulation), fields) == Map.take(ctx.simulation, fields)
    end

    test "is changed in every part", ctx do
      view = open(ctx, ctx.simulation.id)
      click(view, "#simulation-rule-r2-up")
      click(view, "#simulation-send-s2-remove")

      type(view, %{
        "simulation" => %{"environment_id" => "", "minutes" => "2"},
        "rule" => %{"r1" => %{"allow_writes" => "false", "pipeline_id" => ""}},
        "rest" => %{"answer" => "none"},
        "steps" => [""]
      })

      assert has_element?(view, "#simulation-start-why", "Save your changes")
      save(view)

      simulation = stored(ctx, ctx.simulation)
      assert %{environment_id: nil, duration_seconds: 120, rest_mock_ids: []} = simulation
      assert simulation.allowed_steps == []
      assert Enum.map(simulation.answer_rules, & &1["id"]) == ["b", "a"]
      assert %{"allow_writes" => false, "pipeline_id" => nil} = List.last(simulation.answer_rules)
      assert Enum.map(simulation.send_rows, & &1["saved_request_id"]) == [ctx.order.id]
    end

    # As if someone else had saved it from another page.
    defp saved_elsewhere(ctx, attrs) do
      ctx
      |> stored(ctx.simulation)
      |> Simulation.update!(attrs, actor: ctx.developer, tenant: ctx.tenant.id)
    end

    test "that someone else saved since is not overwritten", ctx do
      view = open(ctx, ctx.simulation.id)
      type(view, %{"simulation" => %{"name" => "Mine"}})
      saved_elsewhere(ctx, %{duration_seconds: 300})
      save(view)

      assert has_element?(view, "#simulation-problems", "changed after you opened it")
      assert %{name: "Orders", duration_seconds: 300} = stored(ctx, ctx.simulation)

      click(view, "#simulation-reload")
      assert has_element?(view, "#simulation-minutes[value='5']")
      refute has_element?(view, "#simulation-problems")
      save(view, %{"simulation" => %{"name" => "Mine"}})
      assert %{name: "Mine", duration_seconds: 300} = stored(ctx, ctx.simulation)
      # And again, from what that save left.
      save(view, %{"simulation" => %{"name" => "Mine too"}})
      assert %{name: "Mine too"} = stored(ctx, ctx.simulation)
    end

    test "that someone else saved since is not started, but shown", ctx do
      view = open(ctx, ctx.simulation.id)
      saved_elsewhere(ctx, %{duration_seconds: 300})
      click(view, "#simulation-start")

      assert has_element?(view, "#simulation-problems", "changed after you opened it")
      assert has_element?(view, "#simulation-minutes[value='5']")
      assert has_element?(view, "#simulation-start:not([disabled])")
      assert [] = Ash.read!(SimulationRun, actor: ctx.developer, tenant: ctx.tenant.id)
    end

    # What the browser posts to the page mounted again.
    defp recover(view, params) do
      render_hook(view, "recover", params)
      view
    end

    defp draft(view) do
      [token] =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#simulation-draft")
        |> LazyHTML.attribute("value")

      token
    end

    test "keeps what was not saved when the page is mounted again", ctx do
      extra = saved_request(ctx, "http://stock.example.com/", %{name: "Check stock"})
      view = open(ctx, ctx.simulation.id)
      add_request(view, extra)
      click(view, "#simulation-add-rule")
      token = draft(view)

      fields = %{
        "draft" => token,
        "send" => %{"s3" => %{"rate" => "7"}},
        "rule" => %{"r4" => %{"host" => "stock.example.com"}}
      }

      again = ctx |> open(ctx.simulation.id) |> recover(fields)
      assert has_element?(again, "#simulation-send-s3-call", "GET stock.example.com")
      assert has_element?(again, "#simulation-send-s3-rate[value='7']")
      assert has_element?(again, "#simulation-rule-r4-editor")
      assert has_element?(again, "#simulation-rule-r4-host", "stock.example.com")
      assert has_element?(again, "#simulation-unsaved-guard")

      # Someone else's save in between is still seen.
      saved_elsewhere(ctx, %{duration_seconds: 300})
      late = ctx |> open(ctx.simulation.id) |> recover(fields)
      choose(late, "r4", [mock(ctx)])
      save(late)
      assert has_element?(late, "#simulation-reload")
      assert length(stored(ctx, ctx.simulation).send_rows) == 2
    end

    test "restores nothing where nothing was changed, or the draft is not its own", ctx do
      view = open(ctx, ctx.simulation.id)
      token = draft(view)
      saved_elsewhere(ctx, %{duration_seconds: 300})

      again = ctx |> open(ctx.simulation.id) |> recover(%{"draft" => token})
      assert has_element?(again, "#simulation-minutes[value='5']")
      refute has_element?(again, "#simulation-unsaved-guard")

      recover(again, %{"draft" => "made up", "simulation" => %{"name" => "Other"}})
      refute has_element?(again, "#simulation-unsaved-guard")
      assert render(again) =~ "could not be restored"
    end

    test "is not saved with a condition that is not finished", ctx do
      view = open(ctx, ctx.simulation.id)
      click(view, "#simulation-rule-r1-edit")

      view
      |> element("#simulation-rule-r1-editor-add-condition")
      |> render_change(%{"condition_type" => "path"})

      refute has_element?(view, "#simulation-rule-r1-conditions-error")
      save(view)

      assert has_element?(
               view,
               "#simulation-rule-r1-conditions-error",
               "Path Pattern needs a value."
             )

      assert length(hd(stored(ctx, ctx.simulation).answer_rules)["conditions"]) == 1
    end

    test "reads its runs again after a read that failed", ctx do
      view = open(ctx, ctx.simulation.id)
      click(view, "#simulation-nav-runs")

      read = fn tenant_id ->
        :sys.replace_state(view.pid, &put_in(&1.socket.assigns.tenant_id, tenant_id))
        send(view.pid, :refresh_runs)
        render(view)
        :sys.get_state(view.pid).socket.assigns.refresh
      end

      assert is_reference(read.("unreadable"))
      assert has_element?(view, "#simulation-runs-error")
      assert read.(ctx.tenant.id) == nil
      refute has_element?(view, "#simulation-runs-error")
    end

    test "keeps what is typed while Runs is looked at, and discards it when asked", ctx do
      view = open(ctx, ctx.simulation.id)
      assert has_element?(view, "#simulation-summary-sent")
      refute has_element?(view, "#simulation-discard")

      type(view, %{"simulation" => %{"stop" => "42"}})
      assert has_element?(view, "#simulation-foot #simulation-unsaved")
      assert has_element?(view, "#simulation-summary", "42% failed")

      click(view, "#simulation-nav-runs")
      assert has_element?(view, "#simulation-form.hidden")
      refute has_element?(view, "#simulation-foot")
      click(view, "#simulation-nav-setup")
      refute has_element?(view, "#simulation-form.hidden")
      assert has_element?(view, "#simulation-summary", "42% failed")

      click(view, "#simulation-discard")
      refute has_element?(view, "#simulation-unsaved")

      assert has_element?(
               view,
               "#simulation-summary",
               "#{ctx.simulation.stop_at_failed_percent}% failed"
             )
    end

    test "a stop of a run that is over says nothing went", ctx do
      {:ok, _run} =
        SimulationRun.create(
          %{
            tenant_id: ctx.tenant.id,
            simulation_id: ctx.simulation.id,
            started_by_id: ctx.developer.id,
            setup: %{"name" => "setup"},
            node: "test",
            started_at: DateTime.utc_now(),
            totals: %{}
          },
          actor: SystemActor.new(),
          tenant: ctx.tenant.id
        )

      view = open(ctx, ctx.simulation.id)
      click(view, "#simulation-latest-run-stop")
      # No process sends it, so it is not shown as being stopped.
      assert has_element?(view, "#simulation-latest-run-stop:not([disabled])", "Stop")
    end

    test "leads back to the tests of the tenant in its address", ctx do
      path = "/tests/simulations/#{ctx.simulation.id}?tenant_id=#{ctx.tenant.id}"
      {:ok, view, _html} = live(ctx.conn, path)
      assert has_element?(view, "#simulation-crumb-0[href='/tests?tenant_id=#{ctx.tenant.id}']")
    end

    test "names the pipelines while Pipelines is turned off", ctx do
      {:ok, tenant} = TenantFeatures.put(ctx.tenant, :pipelines, false, SystemActor.new())
      SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
      view = open(ctx, ctx.simulation.id)
      assert has_element?(view, "#simulation-send-s1-pipeline option[selected]", "Mark")
    end

    test "shows what it sends, live", ctx do
      view = open(ctx, ctx.simulation.id)
      # 2 a second and 1 a second for 90 s.
      assert has_element?(view, "#simulation-send-s1-total", "180")
      assert has_element?(view, "#simulation-send-s2-total", "60 a minute")
      assert has_element?(view, "#simulation-total", "270 requests")
      assert has_element?(view, "#simulation-total", "about 3 a second")

      type(view, %{"send" => %{"s1" => %{"volume" => "0"}}})
      assert has_element?(view, "#simulation-send-s1-total", "Not sent")
      assert has_element?(view, "#simulation-total", "90 requests")

      # A part of a request is a request, as the run plans it.
      type(view, %{"send" => %{"s1" => %{"volume" => "0.001"}}})
      assert has_element?(view, "#simulation-send-s1-total", "1")
      assert has_element?(view, "#simulation-total", "91 requests")

      type(view, %{"send" => %{"s1" => %{"volume" => "5000"}}})
      assert has_element?(view, "#simulation-too-fast", "1,000 a second")
    end

    test "never shows a saved request's path, query, headers or body", ctx do
      view = open(ctx, ctx.simulation.id)
      click(view, "#simulation-add-request")
      html = render(view)
      refute html =~ @secret
      refute html =~ "orders.example.com/"
      # Nor does the page's process hold it.
      refute inspect(:sys.get_state(view.pid), limit: :infinity, printable_limit: :infinity) =~
               @secret
    end

    test "says which steps, pipelines and environments it has", ctx do
      view = open(ctx, ctx.simulation.id)
      assert has_element?(view, "#simulation-steps-table", "tell")
      assert has_element?(view, "#simulation-steps-table input[checked]")
      assert has_element?(view, "#simulation-environment option[selected]", "QA")
      assert has_element?(view, "#simulation-send-s1-pipeline option[selected]", "Mark")
    end

    test "a deleted request, pipeline and mock are shown as deleted", ctx do
      for row <- [ctx.order | mocks_and_pipelines(ctx)],
          do: Ash.destroy!(row, authorize?: false, tenant: ctx.tenant.id)

      view = open(ctx, ctx.simulation.id)
      assert has_element?(view, "#simulation-send-s1", "Deleted request")
      assert has_element?(view, "#simulation-send-s1-remove")

      assert has_element?(
               view,
               "#simulation-send-s1-pipeline option[selected]",
               "Deleted pipeline"
             )

      assert has_element?(view, "#simulation-mocks-r2", "Deleted mock")
    end

    defp mocks_and_pipelines(ctx) do
      [rule | _] = ctx.simulation.answer_rules
      [mock_id] = List.last(ctx.simulation.answer_rules)["mock_ids"]

      [
        Ash.get!(Test, mock_id, authorize?: false, tenant: ctx.tenant.id),
        Ash.get!(Pipeline, rule["pipeline_id"],
          authorize?: false,
          tenant: ctx.tenant.id
        )
      ]
    end

    test "lists its runs, newest first, a page at a time", ctx do
      runs =
        for n <- 1..27 do
          {:ok, run} =
            SimulationRun.create(
              %{
                tenant_id: ctx.tenant.id,
                simulation_id: ctx.simulation.id,
                started_by_id: ctx.developer.id,
                setup: %{"name" => "setup"},
                node: "test",
                started_at: DateTime.add(~U[2026-12-01 10:00:00.000000Z], n, :minute),
                totals: %{"sent" => 1000 + n, "failed" => n}
              },
              actor: SystemActor.new(),
              tenant: ctx.tenant.id
            )

          run
        end

      view = open(ctx, ctx.simulation.id)
      # The setup says how the latest one goes; Runs lists them.
      assert has_element?(view, "#simulation-latest-run", "1,027 sent · 27 failed")
      assert has_element?(view, "#simulation-latest-run-open", "Watch")
      assert has_element?(view, "#simulation-latest-run-stop")
      refute has_element?(view, "#simulation-runs")
      click(view, "#simulation-nav-runs")
      assert_patch(view, "/tests/simulations/#{ctx.simulation.id}?simulation_tab=runs")
      refute has_element?(view, "#simulation-latest-run")

      newest = "#simulation-run-#{List.last(runs).id}"
      assert has_element?(view, "#{newest}", "2026-12-01 10:27:00")
      assert has_element?(view, "#{newest}", "Kim")
      assert has_element?(view, "#{newest}", "1,027")
      assert has_element?(view, "#{newest}-open", "Watch")
      refute has_element?(view, "#simulation-run-#{hd(runs).id}")

      # Drawn again while one goes.
      SimulationRun.record!(List.last(runs), %{status: :stopped, stop_reason: "Stopped by Kim."},
        actor: SystemActor.new(),
        tenant: ctx.tenant.id
      )

      send(view.pid, :refresh_runs)
      assert has_element?(view, newest, "Stopped by Kim")
      assert has_element?(view, "#{newest}-open", "Open")

      click(view, "#simulation-runs-older")
      assert has_element?(view, "#simulation-run-#{hd(runs).id}")
      refute has_element?(view, newest)
      assert has_element?(view, "#simulation-runs-older[disabled]")
    end

    test "follows the newest run while an older page of its runs is shown", ctx do
      opts = [actor: SystemActor.new(), tenant: ctx.tenant.id]

      runs =
        for n <- 1..26 do
          {:ok, run} =
            SimulationRun.create(
              %{
                tenant_id: ctx.tenant.id,
                simulation_id: ctx.simulation.id,
                started_by_id: ctx.developer.id,
                setup: %{"name" => "setup"},
                node: "test",
                started_at: DateTime.add(~U[2026-12-01 10:00:00.000000Z], n, :minute),
                totals: %{}
              },
              opts
            )

          if n < 26, do: SimulationRun.record!(run, %{status: :finished}, opts), else: run
        end

      view = open(ctx, ctx.simulation.id)
      click(view, "#simulation-nav-runs")
      click(view, "#simulation-runs-older")
      assert has_element?(view, "#simulation-run-#{hd(runs).id}")
      assert is_reference(:sys.get_state(view.pid).socket.assigns.refresh)

      SimulationRun.record!(List.last(runs), %{status: :finished}, opts)
      send(view.pid, :refresh_runs)
      click(view, "#simulation-nav-setup")

      assert has_element?(view, "#simulation-latest-run", "Latest run")
      refute has_element?(view, "#simulation-latest-run-stop")
      assert :sys.get_state(view.pid).socket.assigns.refresh == nil
    end

    test "says why it did not start", ctx do
      view = open(ctx, ctx.simulation.id)

      type(view, %{
        "send" => %{"s1" => %{"volume" => "0"}, "s2" => %{"volume" => "0"}}
      })

      save(view)
      click(view, "#simulation-start")
      assert has_element?(view, "#simulation-problems", "Not started")
      assert has_element?(view, "#simulation-problems li", "Nothing would be sent")
    end
  end

  test "with no load node it says that this proxy node sends", ctx do
    view = open(ctx)
    assert has_element?(view, "#simulation-sent-from", "Sent from this proxy node.")
    assert has_element?(view, "#simulation-sent-from-help", "Start load nodes")
    refute has_element?(view, "#simulation-sent-from-node-0")
  end

  describe "warnings" do
    test "a request no rule covers, and a host that is not allowed", ctx do
      saved = secretive(ctx, %{name: "Create order", method: "POST"})

      simulation =
        simulation(ctx, %{
          send_rows: [send_row(saved)],
          answer_rules: [rule("a", "real", %{"host_pattern" => "pay.example.com"})]
        })

      view = open(ctx, simulation.id)
      assert has_element?(view, "#simulation-uncovered-0", "No rule covers orders.example.com")
      assert has_element?(view, "#simulation-uncovered-0", "so it fails")
      assert has_element?(view, "#simulation-not-allowed-r1", "pay.example.com")
      assert has_element?(view, "#simulation-rule-r1-reach", "Not allowed")

      allow_host(ctx, "pay.example.com", 6)
      send(view.pid, {:simulator_hosts_changed, ctx.tenant.id})
      refute has_element?(view, "#simulation-not-allowed-r1")
      assert has_element?(view, "#simulation-rule-r1-reach", "At most 6 a second")

      click(view, "#simulation-rule-r1-edit")
      click(view, "#simulation-rule-r1-editor-host-any")
      refute has_element?(view, "#simulation-uncovered-0")
      assert has_element?(view, "#simulation-rule-r1-reach", "Only allowed hosts")
      assert has_element?(view, "#simulation-rule-r1-host", "any host")

      # The host typed before is still there.
      click(view, "#simulation-rule-r1-editor-host-specific")
      assert has_element?(view, "#simulation-rule-r1-host", "pay.example.com")
    end
  end

  test "finds a saved request and a mock by name", ctx do
    list = saved_request(ctx, "http://orders.example.com/", %{name: "List orders"})
    stock = saved_request(ctx, "http://orders.example.com/", %{name: "Check stock"})
    view = open(ctx)
    click(view, "#simulation-add-request")
    view |> element("#simulation-requests-find-form") |> render_change(%{"find" => "STOCK"})
    assert has_element?(view, "#simulation-requests-add-#{stock.id}")
    refute has_element?(view, "#simulation-requests-add-#{list.id}")
    click(view, "#simulation-requests-add-#{stock.id}")
    refute has_element?(view, "#simulation-requests-dialog")

    # The same one again.
    add_request(view, stock)
    assert has_element?(view, "#simulation-send-s2", "Check stock")
  end

  describe "preparing with a pipeline" do
    test "is not offered to who may not see masked values" do
      ctx = simulating()
      kim = MaskingFixtures.member(ctx.tenant, "developer")
      ctx = Map.put(%{ctx | developer: kim}, :conn, log_in_user(build_conn(), kim))
      pipeline = pipeline(ctx, %{name: "Mark", private: true})
      saved = saved_request(ctx, "http://orders.example.com/")
      view = open(ctx, simulation(ctx, %{send_rows: [send_row(saved)]}).id)

      assert has_element?(view, "#simulation-not-permitted", "This tenant masks values")
      assert has_element?(view, "#simulation-send-s1-pipeline[disabled]")

      # Pushed by hand it is not taken.
      render_change(view, "change", %{"send" => %{"s1" => %{"pipeline_id" => pipeline.id}}})
      refute has_element?(view, "#simulation-send-s1-pipeline option[selected]", "Mark")
    end
  end

  describe "who may" do
    test "a log viewer is sent away", ctx do
      viewer = MaskingFixtures.member(ctx.tenant, "log_viewer")
      conn = log_in_user(build_conn(), viewer)

      assert {:error, {:live_redirect, %{to: "/tests?tests_tab=simulations", flash: flash}}} =
               live(conn, "/tests/simulations/new")

      assert flash["error"] =~ "permission"
    end

    test "an event is asked again", ctx do
      view = open(ctx)
      MaskingFixtures.set_role_unannounced(ctx.developer, ctx.tenant, "log_viewer")
      render_click(view, "add_rule", %{})
      refute has_element?(view, "#simulation-rule-r1")
      render_submit(view, "save", %{"simulation" => %{"name" => "Mine"}})
      assert Simulation.list!(actor: SystemActor.new(), tenant: ctx.tenant.id) == []
    end

    test "another tenant's simulation and saved request are not there", ctx do
      other = simulating()
      theirs = simulation(other, %{name: "Theirs"})
      saved = saved_request(other, "http://orders.example.com/")

      for id <- [theirs.id, Ecto.UUID.generate(), "nonsense"] do
        assert {:error, {:live_redirect, %{flash: %{"error" => message}}}} =
                 live(ctx.conn, "/tests/simulations/#{id}")

        assert message =~ "There is no such simulation"
      end

      view = open(ctx)
      render_click(view, "add_request", %{"id" => saved.id})
      refute has_element?(view, "#simulation-send-s1")
    end

    test "nobody with the simulator off", ctx do
      switch_simulator(ctx.tenant, false)

      assert {:error, {:live_redirect, %{to: "/turned-off/simulator"}}} =
               live(ctx.conn, "/tests/simulations/new")
    end
  end
end
