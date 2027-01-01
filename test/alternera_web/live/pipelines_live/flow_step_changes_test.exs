defmodule AlterneraWeb.PipelinesLive.FlowStepChangesTest do
  @moduledoc """
  What each step changed in the flow's Preview (`FlowStepChanges`,
  `Pipelines.Preview`'s `:trace_steps`, `Runner`'s `trace_steps?`), and
  the whole pipeline's change list on the Response end (`PreviewPanel`),
  masked as the preview is: a value a step set on a masked header stays
  masked for a viewer, and body steps (body transformations on, a fresh
  tenant's default) give their bodies, JSON paths and Script starters.

  The LiveView process, like `Preview.mask/2` called here in the test
  process, reads the tenant's masking and body transformations setting
  from this test's own settings cache instance.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import Alternera.ListFixtures, only: [create_http_exchange: 2]

  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.MaskingFixtures
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Preview
  alias Alternera.SettingsCache

  @secret "s3cr3t-value"

  # A measured duration as `Components.Duration` shows it: under a millisecond
  # in µs, past one (a loaded async phase) in ms.
  @duration ~r/\d (µs|ms)/u

  defp rewrite(id, set),
    do: %{
      "id" => id,
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => set}]}
    }

  setup do
    tenant = create_tenant(%{mask_headers: ["x-secret"]})
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Changes #{System.unique_integer([:positive])}",
          host_pattern: "changes-#{tenant.id}.example.com",
          priority: 100,
          before: [
            rewrite("tag", %{"X-Flow" => "tagged"}),
            rewrite("secret", %{"X-Secret" => @secret})
          ],
          implementation: [%{"id" => "upstream", "type" => "upstream"}],
          after: [rewrite("out", %{"X-Out" => "done"})]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    exchange =
      create_http_exchange(tenant, %{
        url: "https://changes-#{tenant.id}.example.com/a",
        status_code: 200,
        response_headers: %{"content-type" => "text/plain"}
      })

    {:ok, tenant: tenant, pipeline: pipeline, exchange: exchange}
  end

  # Configuration previews on the exchange the flow is opened with.
  defp open_preview(conn, user, pipeline, exchange) do
    {:ok, view, _html} =
      live(log_in_user(conn, user), ~p"/pipelines/#{pipeline}/flow?exchange=#{exchange.id}")

    view
  end

  test "a step's details show what it changed", %{conn: conn, tenant: tenant} = ctx do
    view =
      open_preview(
        conn,
        MaskingFixtures.member(tenant, "tenant_admin"),
        ctx.pipeline,
        ctx.exchange
      )

    render_hook(view, "select_node", %{"path" => "before/0"})
    assert has_element?(view, "#pipeline-flow-preview-changes", "Request head")
    assert has_element?(view, "#pipeline-flow-preview-changes", "X-Flow")
    assert has_element?(view, "#pipeline-flow-preview-changes", "tagged")
    refute has_element?(view, "#pipeline-flow-preview-changes", "X-Secret")

    render_hook(view, "select_node", %{"path" => "after/0"})
    assert has_element?(view, "#pipeline-flow-preview-changes", "Response head")
    assert has_element?(view, "#pipeline-flow-preview-changes", "X-Out")
  end

  test "Response shows the whole pipeline's changes", %{conn: conn, tenant: tenant} = ctx do
    view =
      open_preview(
        conn,
        MaskingFixtures.member(tenant, "tenant_admin"),
        ctx.pipeline,
        ctx.exchange
      )

    render_hook(view, "select_node", %{"path" => "response"})

    assert has_element?(view, "#pipeline-flow-pipeline-changes", "X-Flow")
    assert has_element?(view, "#pipeline-flow-pipeline-changes", "X-Out")

    # The recording comes second, named so and folded: no edit changes it.
    assert has_element?(view, "#pipeline-flow-recorded-toggle", "Recorded response")
    assert has_element?(view, "#pipeline-flow-recorded.hidden #pipeline-flow-exchange")

    # Its Refresh runs the dry run again.
    render_hook(view, "run_preview", %{})
    assert has_element?(view, "#pipeline-flow-pipeline-changes", "X-Out")
  end

  test "the response's source shows what went to the upstream and what came back",
       %{conn: conn, tenant: tenant} = ctx do
    exchange =
      create_http_exchange(tenant, %{
        url: "https://changes-#{tenant.id}.example.com/c",
        status_code: 201,
        response_headers: %{"content-type" => "application/json"},
        response_storage_type: :inline_text,
        response_text_body: ~s({"part":"P-2"}),
        response_body_size: 12
      })

    view =
      open_preview(conn, MaskingFixtures.member(tenant, "tenant_admin"), ctx.pipeline, exchange)

    render_hook(view, "select_node", %{"path" => "implementation/0"})

    assert has_element?(view, "#pipeline-flow-preview-upstream-sent", "GET")
    assert has_element?(view, "#pipeline-flow-preview-upstream-sent", "X-Flow")
    assert has_element?(view, "#pipeline-flow-preview-steps", "201")
    assert has_element?(view, "#pipeline-flow-preview-upstream-response", "P-2")
  end

  test "an upstream that answered with an empty body says so",
       %{conn: conn, tenant: tenant} = ctx do
    # Eight bytes of deflate, decoded to nothing: an empty body, not a missing one.
    exchange =
      create_http_exchange(tenant, %{
        url: "https://changes-#{tenant.id}.example.com/empty",
        status_code: 200,
        response_headers: %{"content-type" => "application/json", "content-encoding" => "deflate"},
        response_body_size: 8,
        response_body_decompressed: true
      })

    view =
      open_preview(conn, MaskingFixtures.member(tenant, "tenant_admin"), ctx.pipeline, exchange)

    render_hook(view, "select_node", %{"path" => "implementation/0"})

    assert has_element?(
             view,
             "#pipeline-flow-preview-upstream-response-empty",
             "The upstream answered with an empty body"
           )

    render_hook(view, "select_node", %{"path" => "response"})
    assert render(view) =~ "there is nothing to run on: the response has an empty body"
  end

  test "the match shows whether it held and how long matching took",
       %{conn: conn, tenant: tenant} = ctx do
    view =
      open_preview(
        conn,
        MaskingFixtures.member(tenant, "tenant_admin"),
        ctx.pipeline,
        ctx.exchange
      )

    assert has_element?(view, "#pipeline-flow-node-match-result", "matched")
    assert has_element?(view, "#pipeline-flow-node-match-result", @duration)

    render_hook(view, "select_node", %{"path" => "match"})
    assert has_element?(view, "#pipeline-flow-match-live", "matched")
    assert has_element?(view, "#pipeline-flow-match-time", @duration)
    assert has_element?(view, ~s|#pipeline-flow-match-live-host[data-holds="true"]|)

    render_hook(view, "select_node", %{"path" => "response"})

    assert has_element?(
             view,
             "#pipeline-flow-pipeline-changes-pipeline-preview-match-time",
             @duration
           )
  end

  test "Response and Upstream show the exchange's response time, the details every time",
       %{conn: conn, tenant: tenant} = ctx do
    exchange =
      create_http_exchange(tenant, %{
        url: "https://changes-#{tenant.id}.example.com/timed",
        status_code: 200,
        response_headers: %{"content-type" => "text/plain"},
        response_time_us: 866_000,
        first_byte_response_time_us: 865_000
      })

    {:ok, view, _html} =
      live(
        log_in_user(conn, MaskingFixtures.member(tenant, "tenant_admin")),
        ~p"/pipelines/#{ctx.pipeline}/flow?exchange=#{exchange.id}"
      )

    # On the Response end, the last box: the exchange's whole time.
    assert has_element?(view, "#pipeline-flow-response-times", "866 ms")
    assert has_element?(view, "#pipeline-flow-response-times", @duration)
    refute has_element?(view, ~s|[data-flow-node="request"] .alternera-pill-purple|)

    assert has_element?(
             view,
             ~s|[data-flow-node="implementation/0"] .alternera-pill-purple|,
             "866 ms"
           )

    # Not on a step that calls nothing.
    refute has_element?(view, ~s|[data-flow-node="before/0"] .alternera-pill-purple|)

    render_hook(view, "select_node", %{"path" => "implementation/0"})
    assert has_element?(view, "#pipeline-flow-timing", "Time to first byte")
    assert has_element?(view, "#pipeline-flow-timing", "865 ms")
    assert has_element?(view, "#pipeline-flow-timing", "Response time")

    render_hook(view, "select_node", %{"path" => "response"})
    assert has_element?(view, "#pipeline-flow-timing", "This pipeline (dry run)")
    # The exchange's own details (the monitor's) name it the same way.
    assert has_element?(view, "#pipeline-flow-exchange", "Time To First Byte")
    refute has_element?(view, "#pipeline-flow-exchange", "First Byte Sent")

    render_hook(view, "select_node", %{"path" => "request"})
    refute has_element?(view, "#pipeline-flow-timing")
  end

  test "Request says who made it and when, Response the status the client gets",
       %{conn: conn, tenant: tenant} = ctx do
    user = create_client(tenant, %{display_name: "Ada the tester"})

    exchange =
      create_http_exchange(tenant, %{
        url: "https://changes-#{tenant.id}.example.com/who",
        status_code: 201,
        client_id: user.id,
        requested_at: DateTime.add(DateTime.utc_now(), -2 * 3600, :second),
        response_headers: %{"content-type" => "text/plain"}
      })

    {:ok, view, _html} =
      live(
        log_in_user(conn, MaskingFixtures.member(tenant, "tenant_admin")),
        ~p"/pipelines/#{ctx.pipeline}/flow?exchange=#{exchange.id}"
      )

    assert has_element?(view, "#pipeline-flow-node-request", "GET")
    assert has_element?(view, "#pipeline-flow-request-facts", "Ada the tester")
    assert has_element?(view, "#pipeline-flow-request-facts", "2 h ago")
    # The dry run's status: the pipeline as drawn answers what was recorded.
    assert has_element?(view, "#pipeline-flow-response-status", "201")
  end

  test "a masked value a step set stays masked for a viewer",
       %{conn: conn, tenant: tenant} = ctx do
    {:ok, view, _html} =
      live(
        log_in_user(conn, MaskingFixtures.member(tenant, "log_viewer")),
        ~p"/pipelines/#{ctx.pipeline}/flow?exchange=#{ctx.exchange.id}"
      )

    render_async(view)
    render_hook(view, "select_node", %{"path" => "before/1"})

    assert_eventually(fn ->
      render_async(view)
      assert has_element?(view, "#pipeline-flow-preview-changes", "X-Secret")
    end)

    # What it set on the exchange, in its details and on the canvas. (The
    # step's own settings, which Configuration shows as the editor does,
    # are the pipeline's, not recorded traffic.)
    refute has_element?(view, "#pipeline-flow-preview-changes", @secret)
    refute has_element?(view, "[data-flow-result]", @secret)
    refute has_element?(view, "#pipeline-flow-canvas", @secret)
  end

  test "a body step's details show its body before and after",
       %{conn: conn, tenant: tenant} = ctx do
    script = %{
      "id" => "rename",
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "mode" => "full_body",
        "source" =>
          ~s|local input = json.decode(res.body)\nreturn json.encode(obj("renamed", input.part))|
      }
    }

    ctx.pipeline
    |> Ash.Changeset.for_update(:update, %{after: [script]}, authorize?: false, tenant: tenant.id)
    |> Ash.update!()

    exchange =
      create_http_exchange(tenant, %{
        url: "https://changes-#{tenant.id}.example.com/b",
        status_code: 200,
        response_headers: %{"content-type" => "application/json"},
        response_storage_type: :inline_text,
        response_text_body: ~s({"part":"P-1"}),
        response_body_size: 12
      })

    view =
      open_preview(conn, MaskingFixtures.member(tenant, "tenant_admin"), ctx.pipeline, exchange)

    render_async(view)
    render_hook(view, "select_node", %{"path" => "after/0"})

    # The preview is filled by tasks that can still be running.
    assert_eventually(fn ->
      render_async(view)
      assert has_element?(view, "#pipeline-flow-preview-changes", "Response body")
      assert has_element?(view, "#pipeline-flow-preview-changes", "renamed")
    end)
  end

  test "a step's JSON fields offer the exchange body's paths as completions",
       %{conn: conn, tenant: tenant} do
    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Paths #{System.unique_integer([:positive])}",
          host_pattern: "paths-#{tenant.id}.example.com",
          priority: 100,
          implementation: [%{"id" => "upstream", "type" => "upstream"}],
          after: [
            %{
              "id" => "strip",
              "plugin" => "transform",
              "settings" => %{"actions" => [%{"action" => "json_remove", "field" => "items"}]}
            }
          ]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    exchange =
      create_http_exchange(tenant, %{
        url: "https://paths-#{tenant.id}.example.com/a",
        status_code: 200,
        response_headers: %{"content-type" => "application/json"},
        response_text_body: ~s({"items":[{"id":1}],"total":1}),
        response_content_type: "application/json"
      })

    {:ok, view, _html} =
      live(
        log_in_user(conn, MaskingFixtures.member(tenant, "tenant_admin")),
        ~p"/pipelines/#{pipeline}/flow?exchange=#{exchange.id}"
      )

    render_async(view)
    render_hook(view, "select_node", %{"path" => "after/0"})

    assert_eventually(fn ->
      render_async(view)
      assert has_element?(view, ~s|input[aria-label="JSON field"][data-suggestions*="$.items"]|)
      assert has_element?(view, ~s|input[aria-label="JSON field"][data-suggestions*="$.total"]|)
    end)
  end

  describe "a Script step's starter" do
    setup %{tenant: tenant} = ctx do
      ctx.pipeline
      |> Ash.Changeset.for_update(:update, %{after: []}, authorize?: false, tenant: tenant.id)
      |> Ash.update!()

      exchange =
        create_http_exchange(tenant, %{
          url: "https://changes-#{tenant.id}.example.com/s",
          status_code: 200,
          response_headers: %{"content-type" => "application/json"},
          response_storage_type: :inline_text,
          response_text_body: ~s({"part":"P-1","count":2}),
          response_body_size: 24
        })

      key = Sessions.key(tenant.id, :pipeline, ctx.pipeline.id)

      on_exit(fn ->
        if pid = Sessions.lookup(key),
          do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
      end)

      {:ok, script_exchange: exchange, key: key}
    end

    defp script_source(key) do
      key
      |> Sessions.lookup()
      |> Session.snapshot()
      |> Map.fetch!(:document)
      |> Map.fetch!("after")
      |> Enum.find(&(&1["plugin"] == "script"))
      |> get_in(["settings", "source"])
    end

    test "one added is given the starter of the body it gets, once the dry run reaches it",
         %{conn: conn, tenant: tenant, key: key} = ctx do
      {:ok, view, _html} =
        live(
          log_in_user(conn, MaskingFixtures.member(tenant, "tenant_admin")),
          ~p"/pipelines/#{ctx.pipeline}/flow?exchange=#{ctx.script_exchange.id}"
        )

      render_hook(view, "flow_add_at", %{"list" => "after", "index" => "0"})
      view |> element("#pipeline-flow-add-script") |> render_click()

      # A dry run's result starts the work that follows from it, and
      # `render_async/2` waits only for the tasks running when it is called.
      assert_eventually(fn ->
        render_async(view)
        source = script_source(key)
        assert source =~ "json.decode"
        assert source =~ "part"
      end)
    end

    test "Generate from step input builds it again from the dry run's body",
         %{conn: conn, tenant: tenant, key: key} = ctx do
      script = %{
        "id" => "mine",
        "plugin" => "script",
        "settings" => %{"language" => "lua", "mode" => "full_body", "source" => "return res.body"}
      }

      ctx.pipeline
      |> Ash.Changeset.for_update(:update, %{after: [script]},
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.update!()

      {:ok, view, _html} =
        live(
          log_in_user(conn, MaskingFixtures.member(tenant, "tenant_admin")),
          ~p"/pipelines/#{ctx.pipeline}/flow?exchange=#{ctx.script_exchange.id}"
        )

      render_async(view)
      render_hook(view, "select_node", %{"path" => "after/0"})

      # Generate reads the dry run's step input, which a preview task may
      # still be filling; generating again is harmless.
      assert_eventually(fn ->
        render_async(view)
        view |> element("[id$='-generate']") |> render_click()
        assert script_source(key) =~ "count"
      end)
    end

    test "Generate from a recorded body: its shape, read on the step's own side",
         %{conn: conn, tenant: tenant, key: key} = ctx do
      script = %{
        "id" => "early",
        "plugin" => "script",
        "settings" => %{"language" => "lua", "mode" => "full_body", "source" => "return req.body"}
      }

      ctx.pipeline
      |> Ash.Changeset.for_update(:update, %{before: [script], after: []},
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.update!()

      {:ok, view, _html} =
        live(
          log_in_user(conn, MaskingFixtures.member(tenant, "tenant_admin")),
          ~p"/pipelines/#{ctx.pipeline}/flow?exchange=#{ctx.script_exchange.id}"
        )

      # The preview against the exchange is filled by tasks; Generate
      # from a recorded body reads it. `render_async/2` waits only for the
      # tasks running when it is called, and under a loaded async phase a
      # later one can still be running, so Generate is retried until the
      # preview it reads is there.
      render_async(view)
      render_hook(view, "select_node", %{"path" => "before/0"})

      # The request has no body: the step input gives nothing.
      assert_eventually(fn ->
        render_async(view)
        view |> element("[id$='-generate']") |> render_click()
        assert has_element?(view, "[id$='-generate-note']", "No body before this step")
      end)

      view
      |> element("[id$='-generate-source']")
      |> render_change(%{"generate_source" => "response"})

      # The recorded response comes from a preview task that can still be
      # running after the `render_async/1` calls above (it waits only for
      # tasks already started): until it lands, Generate finds no body and
      # leaves the source alone. Generating again is harmless, so click
      # until it has.
      assert_eventually(
        fn ->
          render_async(view)
          view |> element("[id$='-generate']") |> render_click()

          source =
            key
            |> Sessions.lookup()
            |> Session.snapshot()
            |> Map.fetch!(:document)
            |> Map.fetch!("before")
            |> hd()
            |> get_in(["settings", "source"])

          assert source =~ "json.decode(req.body, { lazy = false })"
          assert source =~ "count"
        end,
        timeout: 5_000
      )
    end
  end

  describe "Configuration's live preview" do
    test "the canvas shows the outcomes, and a step its result on the exchange",
         %{conn: conn, tenant: tenant} = ctx do
      {:ok, view, _html} =
        live(
          log_in_user(conn, MaskingFixtures.member(tenant, "tenant_admin")),
          ~p"/pipelines/#{ctx.pipeline}/flow?exchange=#{ctx.exchange.id}"
        )

      assert has_element?(view, "#pipeline-flow-preview-bar")
      assert has_element?(view, ~s|[data-flow-node="before/0"] .alternera-pill|, "applied")
      # Its time beside the outcome.
      assert has_element?(view, ~s|[data-flow-node="before/0"]|, @duration)

      render_hook(view, "select_node", %{"path" => "before/0"})
      assert has_element?(view, "#pipeline-flow-live", "applied")
      # Preview's section for the step: its outcome line with the time.
      assert has_element?(view, "#pipeline-flow-live #pipeline-flow-preview-steps", @duration)
      assert has_element?(view, "#pipeline-flow-live #pipeline-flow-preview-changes", "X-Flow")
    end

    test "the selected step shows what it changed under its box, while Inline diff is on",
         %{conn: conn, tenant: tenant} = ctx do
      {:ok, view, _html} =
        live(
          log_in_user(conn, MaskingFixtures.member(tenant, "tenant_admin")),
          ~p"/pipelines/#{ctx.pipeline}/flow?exchange=#{ctx.exchange.id}"
        )

      # Nothing until a step is selected; then, edit mode or not, its card.
      refute has_element?(view, ".alternera-flow-node-result")
      assert has_element?(view, "#pipeline-flow-results[aria-checked='true']")
      render_hook(view, "select_node", %{"path" => "before/0"})

      assert has_element?(view, "[id='pipeline-flow-result-before/0']", "X-Flow: tagged")
      assert has_element?(view, ~s|.alternera-flow-node-anchor [data-flow-node="before/0"]|)
      # Only that step's.
      refute has_element?(view, "[id='pipeline-flow-result-after/0']")

      render_hook(view, "select_node", %{"path" => "after/0"})
      assert has_element?(view, "[id='pipeline-flow-result-after/0']", "X-Out: done")
      refute has_element?(view, "[id='pipeline-flow-result-before/0']")

      # Off: no card, the step still selected.
      view |> element("#pipeline-flow-results") |> render_click()
      assert has_element?(view, "#pipeline-flow-results[aria-checked='false']")
      refute has_element?(view, ".alternera-flow-node-result")
      assert has_element?(view, "#pipeline-flow-details")

      view |> element("#pipeline-flow-results") |> render_click()
      assert has_element?(view, "[id='pipeline-flow-result-after/0']")
    end

    test "a change in edit mode runs again in the background and the result follows",
         %{conn: conn, tenant: tenant} = ctx do
      {:ok, view, _html} =
        live(
          log_in_user(conn, MaskingFixtures.member(tenant, "tenant_admin")),
          ~p"/pipelines/#{ctx.pipeline}/flow?exchange=#{ctx.exchange.id}"
        )

      render_hook(view, "select_node", %{"path" => "before/0"})

      # The step's header value changed in the draft: the dry run is due
      # again and runs off the page's process.
      render_hook(view, "flow_move_by", %{"path" => "before/0", "step" => "1"})
      # Twice: a dry run's result starts the work that follows from it, and
      # `render_async/2` waits only for the tasks running when it is called.
      render_async(view)
      render_async(view)

      render_hook(view, "select_node", %{"path" => "before/1"})

      # Under load the follow-on work can still be running after the two
      # waits above: wait for it to settle rather than count the steps.
      assert_eventually(fn ->
        render_async(view)
        assert has_element?(view, "#pipeline-flow-live #pipeline-flow-preview-changes", "X-Flow")
        refute has_element?(view, "#pipeline-flow-live-updating")
      end)
    end
  end

  test "a preview not asked for the steps' changes carries none", %{tenant: tenant} = ctx do
    _tenant = tenant
    result = ctx.pipeline |> Preview.run(ctx.exchange) |> Preview.mask(:unmasked)

    refute Enum.any?(result.request_outcomes, &Map.has_key?(&1, :changes))
    refute Enum.any?(result.request_outcomes, &Map.has_key?(&1, :trace))
  end

  describe "what a step's templates give" do
    alias Alternera.Pipelines.Runner.Prepare

    setup %{tenant: tenant} do
      set = %{
        "id" => "keep",
        "plugin" => "set",
        "settings" => %{
          "values" => [
            %{
              "to" => %{"in" => "vars", "name" => "token"},
              "from" => %{"in" => "request_headers", "name" => "X-Secret"}
            }
          ]
        }
      }

      pipeline =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            name: "Templates #{System.unique_integer([:positive])}",
            host_pattern: "templates-#{tenant.id}.example.com",
            priority: 100,
            before: [
              set,
              rewrite("say", %{
                "X-Where" => "${method} ${path}",
                "X-Auth" => "Bearer ${var.token}",
                "X-Empty" => "${input.missing}",
                "X-Gone" => "{{NOT_DEFINED}}",
                "X-Plain" => "plain"
              })
            ],
            implementation: [%{"id" => "upstream", "type" => "upstream"}]
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.create!(tenant: tenant.id)

      exchange =
        create_http_exchange(tenant, %{
          url: "https://templates-#{tenant.id}.example.com/a",
          request_headers: %{"x-secret" => @secret},
          status_code: 200,
          response_headers: %{"content-type" => "text/plain"}
        })

      {:ok, templated: pipeline, exchange: exchange}
    end

    defp templates_of(result, id),
      do: Enum.find(result.request_outcomes, &(&1.id == id)).templates

    test "Prepare lists the templates a step's settings hold, each once" do
      assert Prepare.templates(%{
               "a" => "${path}",
               "b" => ["plain", "{{NAME}}", %{"c" => "${path}"}],
               "d" => 1
             }) == ["${path}", "{{NAME}}"]
    end

    test "a dry run resolves them against the view the step starts with", ctx do
      result =
        ctx.templated
        |> Preview.run(ctx.exchange, trace_steps: true)
        |> Preview.mask(:unmasked)

      templates = templates_of(result, "say")
      assert templates["${method} ${path}"] == {:ok, "GET /a"}
      assert templates["Bearer ${var.token}"] == {:ok, "Bearer #{@secret}"}
      assert templates["${input.missing}"] == {:ok, ""}
      assert {:error, message} = templates["{{NOT_DEFINED}}"]
      assert message =~ "NOT_DEFINED"
      refute Map.has_key?(templates, "plain")
    end

    test "a value a viewer sees masked stays masked in what a template gives",
         %{tenant: tenant} = ctx do
      result =
        ctx.templated
        |> Preview.run(ctx.exchange, trace_steps: true)
        |> Preview.mask(tenant.id)

      assert {:ok, text} = templates_of(result, "say")["Bearer ${var.token}"]
      assert text =~ "Bearer "
      refute text =~ @secret
    end

    test "a masked header read at a path or through a step output stays masked",
         %{tenant: tenant} do
      all_headers = %{
        "id" => "keep-all",
        "plugin" => "set",
        "settings" => %{
          "values" => [
            %{"to" => %{"in" => "vars", "name" => "h"}, "from" => %{"in" => "request_headers"}}
          ]
        }
      }

      copy = %{
        "id" => "copy",
        "plugin" => "transform",
        "settings" => %{
          "source" => %{"in" => "request_headers", "name" => "X-Secret"},
          "target" => %{"in" => "request_headers", "name" => "X-Seen"}
        }
      }

      pipeline =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            name: "Template paths #{System.unique_integer([:positive])}",
            host_pattern: "template-paths-#{tenant.id}.example.com",
            priority: 100,
            before: [
              all_headers,
              copy,
              rewrite("say", %{
                "X-Path" => "h=${var.h.x-secret}",
                "X-Output" => "o=${steps.copy.body}",
                "X-Whole" => "${var.h}"
              })
            ],
            implementation: [%{"id" => "upstream", "type" => "upstream"}]
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.create!(tenant: tenant.id)

      exchange =
        create_http_exchange(tenant, %{
          url: "https://template-paths-#{tenant.id}.example.com/a",
          request_headers: %{"x-secret" => @secret, "x-other" => "plain-1"},
          status_code: 200,
          response_headers: %{"content-type" => "text/plain"}
        })

      raw = pipeline |> Preview.run(exchange, trace_steps: true) |> Preview.mask(:unmasked)
      assert templates_of(raw, "say")["h=${var.h.x-secret}"] == {:ok, "h=#{@secret}"}
      assert templates_of(raw, "say")["o=${steps.copy.body}"] == {:ok, "o=#{@secret}"}

      masked = pipeline |> Preview.run(exchange, trace_steps: true) |> Preview.mask(tenant.id)
      templates = templates_of(masked, "say")

      for template <- ["h=${var.h.x-secret}", "o=${steps.copy.body}", "${var.h}"] do
        assert {:ok, text} = templates[template]
        refute text =~ @secret, "#{template} showed #{text}"
      end

      assert {:ok, "h=" <> _masked} = templates["h=${var.h.x-secret}"]
      assert {:ok, whole} = templates["${var.h}"]
      assert whole =~ "plain-1"
    end

    test "a preview not asked for the steps' changes resolves none", ctx do
      result = ctx.templated |> Preview.run(ctx.exchange) |> Preview.mask(:unmasked)
      refute Enum.any?(result.request_outcomes, &Map.has_key?(&1, :templates))
    end

    test "the step editor carries them for its fields' hover",
         %{conn: conn, tenant: tenant} = ctx do
      view =
        open_preview(
          conn,
          MaskingFixtures.member(tenant, "tenant_admin"),
          ctx.templated,
          ctx.exchange
        )

      render_hook(view, "select_node", %{"path" => "before/1"})

      [json] =
        view
        |> element("#pipeline-flow-step-editor-form")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.attribute("data-template-values")

      values = Jason.decode!(json)
      assert values["${method} ${path}"] == %{"ok" => "GET /a"}
      assert values["${input.missing}"] == %{"ok" => ""}
      assert %{"error" => _} = values["{{NOT_DEFINED}}"]
    end
  end

  describe "a Call step's inputs on the canvas" do
    alias AlterneraWeb.PipelinesLive.FlowStepChanges

    test "compact/1 leaves them to the box (`FlowCallInputs`)" do
      assert [%{label: "Failed"}] =
               FlowStepChanges.compact([
                 %{inputs: %{"a" => 1}, outcome: :failed, error: "no"}
               ])

      assert FlowStepChanges.compact([%{inputs: %{"a" => 1}}, %{outcome: :applied}]) == []
    end

    test "the selected Call step's card does not draw them again",
         %{conn: conn} do
      tenant = create_tenant(%{mask_headers: ["item_number"]})
      SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

      exchange =
        create_http_exchange(tenant, %{url: "https://changes-#{tenant.id}.example.com/a"})

      callee =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            name: "Callee #{System.unique_integer([:positive])}",
            host_pattern: "callee-#{tenant.id}.example.com",
            priority: 100,
            parameters: [
              %{"name" => "item_number", "type" => "text"},
              %{"name" => "plain", "type" => "text"}
            ],
            implementation: [
              %{"id" => "answer", "plugin" => "respond", "settings" => %{"status" => 200}}
            ]
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.create!(tenant: tenant.id)

      caller =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            name: "Caller #{System.unique_integer([:positive])}",
            host_pattern: "changes-#{tenant.id}.example.com",
            priority: 90,
            implementation: [
              %{
                "id" => "get",
                "plugin" => "call",
                "settings" => %{
                  "pipeline_id" => callee.id,
                  "inputs" => [
                    %{"name" => "item_number", "value" => @secret},
                    %{"name" => "plain", "value" => "shown"}
                  ]
                }
              }
            ]
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.create!(tenant: tenant.id)

      view = open_preview(conn, MaskingFixtures.member(tenant, "log_viewer"), caller, exchange)

      render_hook(view, "select_node", %{"path" => "implementation/0"})

      refute has_element?(view, "[data-flow-result]", "plain")
      refute has_element?(view, "[data-flow-result]", @secret)
    end
  end
end
