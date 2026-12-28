defmodule AlterneraWeb.PipelinesLive.EditorRequestTest do
  @moduledoc """
  The Request step editor in the pipeline editor (`RequestEditor`): its
  fields render with the new step's defaults; the client picker lists
  only the users granted to pipelines; a URL whose origin holds a template
  is refused as it is typed; a valid step is saved as the plugin reads it;
  and the preview says what the step would call, and as whom, without
  sending anything.

  The forward side is stubbed for this test's process tree only
  (`Alternera.ScopedEnv`).
  """
  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.PipelineFactory
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Proxy.HttpExchange
  alias Alternera.ScopedEnv

  defmodule StubCall do
    @moduledoc false

    # Tells the test, whose pid its override holds, that a call went out.
    def request(call, _opts) do
      send(ScopedEnv.get(:request_editor_test_pid), {:called, call})
      {:ok, %{status: 200, headers: [], body: ~s({"ok":true}), exchange_id: nil}}
    end
  end

  setup %{conn: conn} do
    ScopedEnv.put_test_override(:forward_call, StubCall)
    ScopedEnv.put_test_override(:request_editor_test_pid, self())

    tenant = create_tenant(%{name: "Request Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "request_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant, pipeline: create_pipeline(tenant)}
  end

  defp create_pipeline(tenant, attrs \\ %{}) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      PipelineFactory.to_flow(
        Map.merge(
          %{
            tenant_id: tenant.id,
            name: "Main #{System.unique_integer([:positive])}",
            host_pattern: "main.example.com",
            priority: 50,
            on_receive: []
          },
          attrs
        )
      ),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp granted(tenant, name),
    do:
      create_client(tenant, %{
        display_name: name,
        auth_methods: [:password],
        auth_match: :any,
        pipelines_may_act_as: true
      })

  defp stored(pipeline, tenant),
    do: Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: tenant.id)

  # The stored steps of Before.
  defp request_steps(pipeline, tenant),
    do: stored(pipeline, tenant) |> Flow.split() |> Map.fetch!(:request)

  # Appends the step to Before, on the request side.
  defp add_step(view, plugin) do
    list = "before"

    view
    |> element("#pipeline-add-step-before")
    |> render_change(%{"_target" => ["add_step", list], "add_step" => %{list => plugin}})
  end

  defp type_into(view, name, value) do
    view
    |> element("##{name}")
    |> render_change(%{"_target" => [name], name => value})
  end

  defp save(view, pipeline) do
    view
    |> form("#pipeline-editor-form", %{
      "pipeline" => %{
        "name" => pipeline.name,
        "host_pattern" => pipeline.host_pattern,
        "priority" => "50"
      }
    })
    |> render_submit()
  end

  @card "pipeline-step-before-0"

  test "renders its fields with the new step's defaults, and the step's Timeout", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    only = granted(tenant, "Billing bot")
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    add_step(view, "request")

    assert has_element?(view, "##{@card} [data-step-editor='request'][data-side='request']")
    assert has_element?(view, "##{@card}-method option[value='GET'][selected]")

    for method <- ~w(POST PUT PATCH DELETE HEAD OPTIONS),
        do: assert(has_element?(view, "##{@card}-method option[value='#{method}']"))

    assert has_element?(view, "##{@card}-url[value='https://']")
    refute has_element?(view, "##{@card}-url-error")
    assert has_element?(view, "##{@card}-header-add")
    assert has_element?(view, "##{@card}-send-body")
    refute has_element?(view, "##{@card}-loc-source-in")
    # One To row: the response body to the variable `response`.
    assert has_element?(view, "##{@card}-to-0-output option[value='body'][selected]")
    refute has_element?(view, "##{@card}-to-1")
    refute has_element?(view, "##{@card}-to-0-key")
    assert has_element?(view, "##{@card}-to-0-loc-target-in option[value='vars'][selected]")
    assert has_element?(view, "##{@card}-to-0-loc-target-address[value='response']")
    assert has_element?(view, "##{@card}-success[value='2xx']")
    assert has_element?(view, "##{@card}-follow-redirects")
    # The only granted user is preselected.
    assert has_element?(view, "##{@card}-client option[value='#{only.id}'][selected]")

    assert has_element?(view, "##{@card}-retry-max[value='1']")
    assert has_element?(view, "##{@card}-retry-delay")
    assert has_element?(view, "##{@card}-retry-backoff option[value='exponential']")
    # Empty: the attempt may take the step's whole timeout.
    assert has_element?(view, "##{@card}-retry-attempt-timeout[value='']")

    for kind <- ~w(5xx 4xx connection timeout unavailable tls),
        do: assert(has_element?(view, "##{@card}-retry-on-#{kind}"))

    # Request is stoppable: the step's Timeout (ms) is offered.
    assert has_element?(view, "##{@card}-timeout")
  end

  test "the client picker lists the granted users only", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    allowed = granted(tenant, "Allowed bot")
    second = granted(tenant, "Second bot")

    ungranted =
      create_client(tenant, %{
        display_name: "Not granted",
        auth_methods: [:password],
        auth_match: :any
      })

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    add_step(view, "request")

    select = "##{@card}-client"
    assert has_element?(view, "#{select} option[value='#{allowed.id}']", "Allowed bot")
    assert has_element?(view, "#{select} option[value='#{second.id}']", "Second bot")
    refute has_element?(view, "#{select} option[value='#{ungranted.id}']")
    # Two granted: none is preselected.
    refute has_element?(view, "#{select} option[selected][value='#{allowed.id}']")
    refute has_element?(view, "##{@card}-no-clients")
  end

  test "without a granted user, a note says how to grant one", %{
    conn: conn,
    pipeline: pipeline
  } do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    add_step(view, "request")

    assert has_element?(view, "##{@card}-no-clients", "Pipelines may act as this client")
  end

  test "a URL whose origin holds a template is refused as it is typed", %{
    conn: conn,
    pipeline: pipeline
  } do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    add_step(view, "request")

    type_into(view, "#{@card}-url", "https://${var.host}/x")

    assert has_element?(
             view,
             "##{@card}-url-error",
             "The scheme, host and port take no ${…} and no secret"
           )

    type_into(view, "#{@card}-url", "https://api.example.test/items/${var.id}")
    refute has_element?(view, "##{@card}-url-error")
  end

  test "saving a valid step persists its settings as the plugin reads them", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    first = granted(tenant, "A bot")
    _other = granted(tenant, "B bot")
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    add_step(view, "request")

    type_into(view, "#{@card}-method", "POST")
    type_into(view, "#{@card}-url", "https://api.example.test/translate?lang=${var.translation}")
    view |> element("##{@card}-header-add") |> render_click()
    type_into(view, "#{@card}-header-0-name", "Accept")
    type_into(view, "#{@card}-header-0-value", "application/json")
    type_into(view, "#{@card}-send-body", "true")
    assert has_element?(view, "##{@card}-loc-source-in")
    type_into(view, "#{@card}-to-0-loc-target-address", "translation")
    type_into(view, "#{@card}-client", first.id)
    type_into(view, "#{@card}-success", "2xx, 304")
    type_into(view, "#{@card}-follow-redirects", "true")
    type_into(view, "#{@card}-retry-max", "3")
    type_into(view, "#{@card}-retry-delay", "200")
    type_into(view, "#{@card}-retry-backoff", "exponential")
    type_into(view, "#{@card}-retry-on-tls", "true")
    type_into(view, "#{@card}-retry-on-timeout", "false")
    # Cleared, the key goes; typed again, it is kept.
    type_into(view, "#{@card}-retry-attempt-timeout", "4000")
    type_into(view, "#{@card}-retry-attempt-timeout", "")
    refute has_element?(view, "##{@card}-retry-attempt-timeout[value='4000']")
    type_into(view, "#{@card}-retry-attempt-timeout", "2500")

    save(view, pipeline)

    assert [%{"plugin" => "request", "settings" => settings}] =
             request_steps(pipeline, tenant)

    assert settings == %{
             "method" => "POST",
             "url" => "https://api.example.test/translate?lang=${var.translation}",
             "headers" => [%{"name" => "Accept", "value" => "application/json"}],
             "source" => %{"in" => "request_body"},
             "targets" => [
               %{"output" => "body", "to" => %{"in" => "vars", "name" => "translation"}}
             ],
             "as_client_id" => first.id,
             "success_statuses" => ["2xx", "304"],
             "follow_redirects" => true,
             "retry" => %{
               "max_attempts" => 3,
               "delay_ms" => 200,
               "backoff" => "exponential",
               "on" => ["5xx", "connection", "tls"],
               "attempt_timeout_ms" => 2_500
             }
           }
  end

  test "Retry takes other statuses and what the answer's body must say", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    granted(tenant, "Retry bot")
    view = trace_step(conn, pipeline)

    for kind <- ~w(5xx connection timeout),
        do: type_into(view, "#{@card}-retry-on-#{kind}", "false")

    refute has_element?(view, "##{@card}-retry-summary")
    type_into(view, "#{@card}-retry-max", "2")
    type_into(view, "#{@card}-retry-statuses", "409, 500-504")

    assert has_element?(
             view,
             "##{@card}-retry-summary",
             "Tries again when the status is 409 or 500-504."
           )

    refute has_element?(view, "##{@card}-retry-when-path")
    type_into(view, "#{@card}-retry-when", "true")
    type_into(view, "#{@card}-retry-when-path", "$.error.code")
    type_into(view, "#{@card}-retry-when-values", "EXIST2\nLOCKED2\n")
    type_into(view, "#{@card}-retry-on-connection", "true")

    assert has_element?(
             view,
             "##{@card}-retry-summary",
             "Tries again when the status is 409 or 500-504 and $.error.code is EXIST2 or LOCKED2, and on a failed connection."
           )

    type_into(view, "#{@card}-retry-when-operator", "contains")

    assert saved_settings(view, pipeline, tenant)["retry"] == %{
             "max_attempts" => 2,
             "delay_ms" => 0,
             "backoff" => "none",
             "on" => ["connection", "409", "500-504"],
             "when" => %{
               "path" => "$.error.code",
               "operator" => "contains",
               "values" => ["EXIST2", "LOCKED2"]
             }
           }

    # What it reads after a reload is what was stored.
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    assert has_element?(view, "##{@card}-retry-statuses[value='409, 500-504']")
    assert has_element?(view, "##{@card}-retry-when-values", ~r/EXIST2\s+LOCKED2/)

    # Not ticked any more, the condition goes.
    type_into(view, "#{@card}-retry-when", "false")
    refute has_element?(view, "##{@card}-retry-when-path")
    refute Map.has_key?(saved_settings(view, pipeline, tenant)["retry"], "when")
  end

  test "a retry condition left empty or a status that is none is refused on save", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    granted(tenant, "Retry bot")
    view = trace_step(conn, pipeline)

    type_into(view, "#{@card}-retry-statuses", "40x")
    save(view, pipeline)
    assert has_element?(view, "##{@card}-retry[data-error='true']")
    assert render(view) =~ "&quot;40x&quot; is neither"

    type_into(view, "#{@card}-retry-statuses", "409")
    type_into(view, "#{@card}-retry-when", "true")
    save(view, pipeline)
    assert has_element?(view, "##{@card}-retry[data-error='true']")
    assert request_steps(pipeline, tenant) == []
  end

  test "a stored retry with keys left null reads as the plugin reads it", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    client = granted(tenant, "Retry bot")

    Ash.update!(
      pipeline,
      %{
        before: [
          %{
            "plugin" => "request",
            "settings" => %{
              "url" => "https://api.example.test/items",
              "as_client_id" => client.id,
              "retry" => %{"max_attempts" => nil, "on" => nil}
            }
          }
        ]
      },
      action: :update,
      authorize?: false,
      tenant: tenant.id
    )

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    assert has_element?(view, "##{@card}-retry-on-timeout[checked]")
    refute has_element?(view, "##{@card}-retry-summary")

    type_into(view, "#{@card}-retry-statuses", "409")

    assert saved_settings(view, pipeline, tenant)["retry"]["on"] ==
             ["5xx", "connection", "timeout", "409"]
  end

  # One attempt is what a step with no retry runs, so Retry fields put back to
  # their defaults leave no retry behind for the draft to count as a change.
  test "Retry fields put back to their defaults store no retry", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    granted(tenant, "Retry bot")
    view = trace_step(conn, pipeline)

    type_into(view, "#{@card}-retry-attempt-timeout", "4000")
    type_into(view, "#{@card}-retry-attempt-timeout", "")
    type_into(view, "#{@card}-retry-delay", "200")
    type_into(view, "#{@card}-retry-delay", "0")
    type_into(view, "#{@card}-retry-on-tls", "true")
    type_into(view, "#{@card}-retry-on-tls", "false")

    refute Map.has_key?(saved_settings(view, pipeline, tenant), "retry")

    # An attempt timeout alone, with every other field at its default, stays.
    type_into(view, "#{@card}-retry-attempt-timeout", "4000")

    assert saved_settings(view, pipeline, tenant)["retry"] ==
             %{
               "max_attempts" => 1,
               "delay_ms" => 0,
               "backoff" => "none",
               "on" => ["5xx", "connection", "timeout"],
               "attempt_timeout_ms" => 4_000
             }
  end

  describe "Authorize with the auth profile for this URL" do
    setup %{tenant: tenant} do
      granted(tenant, "Authorize bot")
      :ok
    end

    # It decides whether the step can fail `auth_failed`: the step's own
    # choice (`configurable: false`), so a checkbox, off as no key.
    test "starts off, stored as no key", %{conn: conn, tenant: tenant, pipeline: pipeline} do
      view = trace_step(conn, pipeline)

      assert has_element?(view, "input[type=checkbox]##{@card}-authorize")
      refute has_element?(view, "input##{@card}-authorize[checked]")

      refute Map.has_key?(saved_settings(view, pipeline, tenant), "authorize")
    end

    test "On stores authorize: true", %{conn: conn, tenant: tenant, pipeline: pipeline} do
      view = trace_step(conn, pipeline)

      type_into(view, "#{@card}-authorize", "true")
      assert has_element?(view, "input##{@card}-authorize[checked]")
      assert saved_settings(view, pipeline, tenant)["authorize"] == true
    end

    test "Off again removes the key", %{conn: conn, tenant: tenant, pipeline: pipeline} do
      view = trace_step(conn, pipeline)

      type_into(view, "#{@card}-authorize", "true")
      type_into(view, "#{@card}-authorize", "")
      refute Map.has_key?(saved_settings(view, pipeline, tenant), "authorize")
    end
  end

  describe "Send traceparent" do
    setup %{tenant: tenant} do
      granted(tenant, "Trace bot")
      :ok
    end

    defp trace_step(conn, pipeline) do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      add_step(view, "request")
      type_into(view, "#{@card}-url", "https://api.example.test/items")
      view
    end

    defp saved_settings(view, pipeline, tenant) do
      save(view, pipeline)

      assert [%{"plugin" => "request", "settings" => settings}] =
               request_steps(pipeline, tenant)

      settings
    end

    test "starts From Configuration, stored as no key", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      view = trace_step(conn, pipeline)

      assert has_element?(
               view,
               "##{@card}-trace-context option[value=''][selected]",
               "From Configuration (off, as the tenant's setting)"
             )

      assert has_element?(view, "##{@card}-trace-context option[value='tenant']")
      assert has_element?(view, "##{@card}-trace-context option[value='send']", "Always")
      assert has_element?(view, "##{@card}-trace-context option[value='off']", "Never")
      refute Map.has_key?(saved_settings(view, pipeline, tenant), "trace_context")
    end

    test "follows a Configuration step's Pipeline call traceparent before it", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline =
        create_pipeline(tenant, %{
          on_receive: [
            %{
              "id" => "cfg",
              "plugin" => "configuration",
              "settings" => %{"pipeline_calls_send_traceparent" => true}
            }
          ]
        })

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      add_step(view, "request")
      card = "pipeline-step-before-1"

      assert has_element?(
               view,
               "##{card}-trace-context option[value=''][selected]",
               "From Configuration (always)"
             )
    end

    # Saving navigates away, so each choice is saved from a view of its own.
    for {label, value} <- [{"Always", "send"}, {"Never", "off"}, {"tenant's setting", "tenant"}] do
      test "#{label} stores #{value}", %{conn: conn, tenant: tenant, pipeline: pipeline} do
        view = trace_step(conn, pipeline)

        type_into(view, "#{@card}-trace-context", unquote(value))

        assert has_element?(
                 view,
                 "##{@card}-trace-context option[value='#{unquote(value)}'][selected]"
               )

        assert saved_settings(view, pipeline, tenant)["trace_context"] == unquote(value)
      end
    end

    test "back to From Configuration removes the key", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      view = trace_step(conn, pipeline)

      type_into(view, "#{@card}-trace-context", "send")
      type_into(view, "#{@card}-trace-context", "")
      assert has_element?(view, "##{@card}-trace-context option[value=''][selected]")
      refute Map.has_key?(saved_settings(view, pipeline, tenant), "trace_context")
    end

    test "a traceparent or tracestate header row gets a note unless the trace is off", %{
      conn: conn,
      pipeline: pipeline
    } do
      view = trace_step(conn, pipeline)
      note = "##{@card}-trace-context-header-note"

      view |> element("##{@card}-header-add") |> render_click()
      type_into(view, "#{@card}-header-0-name", "Accept")
      refute has_element?(view, note)

      type_into(view, "#{@card}-header-0-name", "TraceParent")
      assert has_element?(view, note, "When the tenant sends it")

      type_into(view, "#{@card}-trace-context", "send")
      assert has_element?(view, note, "when it sends the trace")

      type_into(view, "#{@card}-trace-context", "off")
      refute has_element?(view, note)

      type_into(view, "#{@card}-trace-context", "send")
      type_into(view, "#{@card}-header-0-name", "tracestate")
      assert has_element?(view, note)

      view |> element("##{@card}-header-0-remove") |> render_click()
      refute has_element?(view, note)
    end
  end

  describe "the To list" do
    test "offers the Request step's outputs only", %{conn: conn, pipeline: pipeline} do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      add_step(view, "request")

      values =
        view
        |> element("##{@card}-to-0-output")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("option")
        |> LazyHTML.attribute("value")

      assert values == ["body", "status", "headers"]
    end

    test "a status row and two header rows are saved, and load back as rows", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      _bot = granted(tenant, "Only bot")
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      add_step(view, "request")
      type_into(view, "#{@card}-url", "https://api.example.test/orders")

      # The next output no row writes, to a suggested variable.
      view |> element("##{@card}-to-add") |> render_click()
      assert has_element?(view, "##{@card}-to-1-output option[value='status'][selected]")
      assert has_element?(view, "##{@card}-to-1-loc-target-address[value='request_status']")
      refute has_element?(view, "##{@card}-to-1-key")

      view |> element("##{@card}-to-add") |> render_click()
      assert has_element?(view, "##{@card}-to-2-output option[value='headers'][selected]")
      # Without a call or an exchange to take names from: the common ones.
      assert has_element?(view, ~s(##{@card}-to-2-key[data-suggestions*='"etag"']))
      # The whole headers go to a variable only.
      refute has_element?(view, "##{@card}-to-2-loc-target-in option[value='request_headers']")

      # The suggested variable follows the key while it is untouched.
      type_into(view, "#{@card}-to-2-key", "ETag")
      assert has_element?(view, "##{@card}-to-2-loc-target-address[value='request_etag']")

      # Every output written: another header row.
      view |> element("##{@card}-to-add") |> render_click()
      assert has_element?(view, "##{@card}-to-3-output option[value='headers'][selected]")
      type_into(view, "#{@card}-to-3-key", "Location")
      type_into(view, "#{@card}-to-3-loc-target-in", "request_headers")
      type_into(view, "#{@card}-to-3-loc-target-address", "X-Order-Location")

      save(view, pipeline)

      assert [%{"plugin" => "request", "settings" => settings}] =
               request_steps(pipeline, tenant)

      assert settings["targets"] == [
               %{"output" => "body", "to" => %{"in" => "vars", "name" => "response"}},
               %{"output" => "status", "to" => %{"in" => "vars", "name" => "request_status"}},
               %{
                 "output" => "headers",
                 "key" => "ETag",
                 "to" => %{"in" => "vars", "name" => "request_etag"}
               },
               %{
                 "output" => "headers",
                 "key" => "Location",
                 "to" => %{"in" => "request_headers", "name" => "X-Order-Location"}
               }
             ]

      refute Map.has_key?(settings, "target")

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      assert has_element?(view, "##{@card}-to-1-output option[value='status'][selected]")
      assert has_element?(view, "##{@card}-to-2-key[value='ETag']")

      assert has_element?(
               view,
               "##{@card}-to-3-loc-target-in option[value='request_headers'][selected]"
             )

      assert has_element?(view, "##{@card}-to-3-loc-target-address[value='X-Order-Location']")
    end

    test "a step stored with a single target shows as one Body row and saves as targets", %{
      conn: conn,
      tenant: tenant
    } do
      bot = granted(tenant, "Only bot")

      pipeline =
        create_pipeline(tenant, %{
          on_receive: [
            %{
              "id" => "lookup",
              "plugin" => "request",
              "settings" => %{
                "method" => "GET",
                "url" => "https://api.example.test/lookup",
                "target" => %{"in" => "vars", "name" => "lookup"},
                "as_client_id" => bot.id
              }
            }
          ]
        })

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      assert has_element?(view, "##{@card}-to-0-output option[value='body'][selected]")
      assert has_element?(view, "##{@card}-to-0-loc-target-address[value='lookup']")
      refute has_element?(view, "##{@card}-to-1")

      type_into(view, "#{@card}-url", "https://api.example.test/lookup/v2")
      save(view, pipeline)

      assert [%{"settings" => settings}] = request_steps(pipeline, tenant)

      assert settings["targets"] == [
               %{"output" => "body", "to" => %{"in" => "vars", "name" => "lookup"}}
             ]

      refute Map.has_key?(settings, "target")
    end

    test "two rows to one variable show the error under the second row", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      _bot = granted(tenant, "Only bot")
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      add_step(view, "request")
      type_into(view, "#{@card}-url", "https://api.example.test/orders")

      view |> element("##{@card}-to-add") |> render_click()
      type_into(view, "#{@card}-to-1-loc-target-address", "response")

      save(view, pipeline)

      assert has_element?(view, "##{@card}-to-1-error", "Writes where row 1 writes")
      refute has_element?(view, "##{@card}-to-0-error")
      # Shown at its row, not in the step's error box.
      refute has_element?(view, "##{@card}-errors", "To row")
      assert request_steps(pipeline, tenant) == []

      # Removing the row clears the clash.
      view |> element("##{@card}-to-1-remove") |> render_click()
      refute has_element?(view, "##{@card}-to-1")
    end

    test "with no row, the step says its outputs are kept for the steps after it", %{
      conn: conn,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      add_step(view, "request")

      if has_element?(view, "##{@card}-to-0"),
        do: view |> element("##{@card}-to-0-remove") |> render_click()

      assert has_element?(view, "##{@card}-to-empty", "kept for the steps after it")
    end
  end

  test "the preview says what the step would call and as whom, and sends nothing", %{
    conn: conn,
    tenant: tenant
  } do
    bot = granted(tenant, "Lookup bot")

    exchange =
      HttpExchange
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        method: "GET",
        url: "https://shop.example.test/orders/7",
        status_code: 200,
        request_headers: %{},
        response_headers: %{"content-type" => "application/json"},
        response_text_body: ~s({"ok":true}),
        response_content_type: "application/json",
        client_ip: "127.0.0.1",
        requested_at: DateTime.utc_now()
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    {:ok, view, _html} =
      live(
        conn,
        "/pipelines/new/flow?pipeline_layout=parallel&" <>
          URI.encode_query(from_exchange: exchange.id)
      )

    add_step(view, "request")
    type_into(view, "#{@card}-url", "https://api.example.test/lookup")

    assert has_element?(
             view,
             "#pipeline-preview [data-would-call]",
             "would call GET https://api.example.test/lookup as Lookup bot"
           )

    refute has_element?(view, "#pipeline-preview [data-would-call]", bot.id)
    refute_received {:called, _call}
  end

  describe "From Configuration" do
    setup %{tenant: tenant} do
      granted(tenant, "Configured bot")
      :ok
    end

    test "an empty URL says a Configuration step must set it", %{
      conn: conn,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      add_step(view, "request")

      type_into(view, "#{@card}-url", "")

      assert has_element?(
               view,
               "##{@card}-url[placeholder='From Configuration, e.g. https://api.example.com/v2']"
             )

      assert has_element?(view, "##{@card}-url-by-match", "a Configuration step must set it")

      type_into(view, "#{@card}-url", "https://api.example.test/items")
      refute has_element?(view, "##{@card}-url-by-match")
    end

    test "the method's first choice leaves it out", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      view = trace_step(conn, pipeline)

      assert has_element?(view, "##{@card}-method option[value='']", "From Configuration (GET)")
      type_into(view, "#{@card}-method", "")
      assert has_element?(view, "##{@card}-method option[value=''][selected]")
      assert has_element?(view, "##{@card}-headers-by-match", "may set them")

      refute Map.has_key?(saved_settings(view, pipeline, tenant), "method")
    end
  end
end
