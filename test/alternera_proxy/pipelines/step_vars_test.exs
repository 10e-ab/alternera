defmodule AlterneraProxy.Pipelines.StepVarsTest do
  @moduledoc """
  A step's variables are treated like headers named after them: the
  tenant's header redaction applies when the execution is recorded, its
  header masking when they are shown, and `step_outcomes/1` lists them
  after the step's last phase that wrote them.
  """
  # async: false — the settings are read from the application-wide cache.
  use AlterneraProxy.DataCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.DataRedactor
  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.StepVars
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxyWeb.Components.PipelineExecutionComponents

  setup do
    tenant =
      create_tenant()
      |> Ash.Changeset.for_update(
        :update,
        %{mask_headers: ["token"], redaction_enabled: true, redact_headers: ["secret"]},
        authorize?: false
      )
      |> Ash.update!(authorize?: false)

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    {:ok, tenant: tenant}
  end

  test "recorded: a variable named like a redacted header is redacted, in every phase", ctx do
    summary = %{
      steps: [
        %{vars: %{"secret" => "s3cr3t", "user" => "ann"}},
        %{response_body: %{vars: %{"Secret" => %{"a" => 1}}}}
      ]
    }

    %{steps: [first, second]} = StepVars.redact_summary(summary, ctx.tenant.id)
    assert first.vars == %{"secret" => DataRedactor.redacted_value(), "user" => "ann"}
    assert second.response_body.vars["Secret"] == DataRedactor.redacted_value()
  end

  test "shown: a masked name's value is masked, a JSON value is JSON text", ctx do
    shown = StepVars.shown(%{"token" => "t", "ids" => [1, 2]}, ctx.tenant.id, ctx.tenant.id)
    assert shown["ids"] == "[1,2]"
    refute shown["token"] == "t"
    assert StepVars.shown(%{"token" => "t"}, ctx.tenant.id, :unmasked)["token"] == "t"
  end

  test "step_outcomes/1 lists the variables after the step's last phase, masked", ctx do
    steps = [
      %{
        "plugin" => "transform",
        "outcome" => "applied",
        "vars" => %{"token" => "t-1"},
        "response" => %{"outcome" => "applied", "vars" => %{"token" => "t-2", "n" => 3}}
      }
    ]

    html =
      render_component(&PipelineExecutionComponents.step_outcomes/1,
        id: "s",
        steps: steps,
        vars_scope: ctx.tenant.id
      )

    doc = LazyHTML.from_fragment(html)
    assert doc |> LazyHTML.query("#s-1-vars [data-var='n']") |> LazyHTML.text() =~ "n = 3"
    token = doc |> LazyHTML.query("#s-1-vars [data-var='token']") |> LazyHTML.text()
    refute token =~ "t-2"
    refute token =~ "t-1"
  end

  test "step_outcomes/1 masks a JSON variable before folding: the marker stays inline", ctx do
    steps = [
      %{
        "plugin" => "transform",
        "outcome" => "applied",
        "vars" => %{"token" => %{"access" => "s3cret"}, "body" => %{"id" => 1}}
      }
    ]

    doc =
      render_component(&PipelineExecutionComponents.step_outcomes/1,
        id: "s",
        steps: steps,
        vars_scope: ctx.tenant.id
      )
      |> LazyHTML.from_fragment()

    token = LazyHTML.query(doc, "#s-1-vars [data-var='token']")
    assert Enum.count(LazyHTML.query(doc, "#s-1-vars span[data-var='token']")) == 1
    refute LazyHTML.text(token) =~ "s3cret"
    assert Enum.count(LazyHTML.query(doc, "#s-1-vars details[data-var='body']")) == 1
  end

  test "step_outcomes/1 masks an output the step's summary marks as a header", ctx do
    steps = [
      %{
        "plugin" => "transform",
        "outcome" => "applied",
        "summary" => %{"header_outputs" => %{"body" => "token"}},
        "outputs" => %{"body" => "abc-123"}
      }
    ]

    doc =
      render_component(&PipelineExecutionComponents.step_outcomes/1,
        id: "s",
        steps: steps,
        vars_scope: ctx.tenant.id
      )
      |> LazyHTML.from_fragment()

    body = doc |> LazyHTML.query("#s-1-outputs [data-output='body']") |> LazyHTML.text()
    assert body =~ "body"
    refute body =~ "abc-123"
  end

  describe "variables from response headers" do
    test "recorded: a marked variable is redacted as its header, all headers key by key", ctx do
      summary = %{
        steps: [
          %{
            summary: %{header_vars: %{"cookie_var" => "secret", "all" => "*"}},
            vars: %{
              "cookie_var" => "c=1",
              "all" => %{"secret" => "x", "etag" => "v1"},
              "plain" => %{"secret" => "kept: a plain variable is redacted by its name only"}
            }
          },
          # A later step's snapshot of the same variables is redacted alike.
          %{response: %{vars: %{"cookie_var" => "c=1"}}}
        ]
      }

      %{steps: [first, second]} = StepVars.redact_summary(summary, ctx.tenant.id)
      redacted = DataRedactor.redacted_value()
      assert first.vars["cookie_var"] == redacted
      assert first.vars["all"] == %{"secret" => redacted, "etag" => "v1"}
      assert first.vars["plain"]["secret"] =~ "kept"
      assert second.response.vars["cookie_var"] == redacted
    end

    # What a real step records: its outcome goes through the redaction.
    defp recorded(plugin, settings, request, tenant_id),
      do: recorded_entry([step(plugin, settings)], request, tenant_id).vars

    defp step(plugin, settings), do: %{"plugin" => plugin, "settings" => settings}

    # The first step's entry of a pipeline of `steps`.
    defp recorded_entry(steps, request, tenant_id, pipeline \\ %{}) do
      pipeline =
        %{id: "p", name: "t", tenant_id: nil}
        |> Map.merge(Runner.prepare(Map.put(pipeline, :on_receive, steps)))
        |> Map.merge(pipeline)

      %Runner.Result{outcomes: [outcome | _]} = Runner.run_request(pipeline, request)

      %{steps: [entry]} =
        StepVars.redact_summary(
          %{steps: [Map.take(outcome, [:summary, :vars, :context, :outputs])]},
          tenant_id
        )

      entry
    end

    defp header(name \\ "Secret"), do: %{"in" => "request_headers", "name" => name}
    defp var(name), do: %{"in" => "vars", "name" => name}

    @request %{headers: %{"Secret" => "s3cr3t", "Etag" => "v1"}}

    test "recorded: a Transform's copy of a header is redacted as that header", ctx do
      vars =
        recorded(
          "transform",
          %{"source" => header(), "target" => var("copy")},
          @request,
          ctx.tenant.id
        )

      assert vars["copy"] == DataRedactor.redacted_value()
    end

    test "recorded: so is one a Transform changed on the way", ctx do
      vars =
        recorded(
          "transform",
          %{
            "source" => header(),
            "target" => var("copy"),
            "actions" => [%{"action" => "prepend", "value" => "x-"}]
          },
          @request,
          ctx.tenant.id
        )

      assert vars["copy"] == DataRedactor.redacted_value()
    end

    test "recorded: a path inside the variable marks all of it", ctx do
      target = %{"in" => "vars", "name" => "copy", "path" => "a.b"}

      vars =
        recorded(
          "transform",
          %{"source" => header(), "target" => target},
          @request,
          ctx.tenant.id
        )

      assert vars["copy"] == DataRedactor.redacted_value()
    end

    test "recorded: all the headers are redacted key by key", ctx do
      all = %{"in" => "request_headers"}

      for {plugin, settings} <- [
            {"transform", %{"source" => all, "target" => var("copy")}},
            {"set", %{"values" => [%{"to" => var("copy"), "from" => all}]}}
          ] do
        vars = recorded(plugin, settings, @request, ctx.tenant.id)

        assert inspect(vars["copy"]) =~ "v1"
        refute inspect(vars["copy"]) =~ "s3cr3t"
      end
    end

    test "recorded: a Set's copy of a header is redacted as that header", ctx do
      vars =
        recorded(
          "set",
          %{"values" => [%{"to" => var("copy"), "from" => header()}]},
          @request,
          ctx.tenant.id
        )

      assert vars["copy"] == DataRedactor.redacted_value()
    end

    test "recorded: a header copied to a context name is redacted as that header", ctx do
      context = %{"in" => "context", "name" => "copy"}

      for {plugin, settings} <- [
            {"transform", %{"source" => header(), "target" => context}},
            {"set", %{"values" => [%{"to" => context, "from" => header()}]}}
          ] do
        entry =
          recorded_entry([step(plugin, settings)], @request, ctx.tenant.id, %{
            context: [%{"name" => "copy", "type" => "text"}]
          })

        assert entry.context["copy"] == DataRedactor.redacted_value(), plugin
      end
    end

    test "recorded: a variable and a context name of one name keep their own headers' marks",
         ctx do
      summary = %{
        steps: [
          %{
            summary: %{header_vars: %{"copy" => "secret", "context.copy" => "etag"}},
            vars: %{"copy" => "s3cr3t"},
            context: %{"copy" => "v1"}
          }
        ]
      }

      %{steps: [entry]} = StepVars.redact_summary(summary, ctx.tenant.id)
      assert entry.vars["copy"] == DataRedactor.redacted_value()
      assert entry.context["copy"] == "v1"
    end

    test "recorded: a header copied to an outer pipeline parameter is redacted as that header",
         ctx do
      outer = %{"in" => "outer", "name" => "copy"}

      for {plugin, settings} <- [
            {"transform", %{"source" => header(), "target" => outer}},
            {"set", %{"values" => [%{"to" => outer, "from" => header()}]}}
          ] do
        entry = recorded_entry([step(plugin, settings)], @request, ctx.tenant.id)

        assert entry.summary.header_vars == %{"outer.copy" => "secret"}, plugin
        assert entry.vars["@outer"]["copy"] == DataRedactor.redacted_value(), plugin
      end
    end

    test "recorded: all the headers at a path inside a variable are redacted key by key", ctx do
      target = %{"in" => "vars", "name" => "copy", "path" => "a.b"}

      vars =
        recorded(
          "transform",
          %{"source" => %{"in" => "request_headers"}, "target" => target},
          @request,
          ctx.tenant.id
        )

      assert inspect(vars["copy"]) =~ "v1"
      refute inspect(vars["copy"]) =~ "s3cr3t"
    end

    test "recorded: a Transform's body output holding a header is redacted as that header",
         ctx do
      # The output is kept only when a later step reads it.
      steps = [
        Map.put(step("transform", %{"source" => header(), "target" => var("copy")}), "id", "t"),
        step("set", %{
          "values" => [
            %{
              "to" => %{"in" => "request_headers", "name" => "X-Out"},
              "value" => "${steps.t.body}"
            }
          ]
        })
      ]

      entry = recorded_entry(steps, @request, ctx.tenant.id)

      assert entry.summary.header_outputs == %{"body" => "secret"}
      assert entry.outputs["body"] == DataRedactor.redacted_value()
    end

    test "recorded: so is it when the Transform writes a header, not a variable", ctx do
      target = %{"in" => "request_headers", "name" => "X-Copy"}

      steps = [
        Map.put(step("transform", %{"source" => header(), "target" => target}), "id", "t"),
        step("set", %{"values" => [%{"to" => var("later"), "value" => "${steps.t.body}"}]})
      ]

      entry = recorded_entry(steps, @request, ctx.tenant.id)

      assert entry.summary.header_outputs == %{"body" => "secret"}
      refute Map.has_key?(entry.summary, :header_vars)
      assert entry.outputs["body"] == DataRedactor.redacted_value()
    end

    test "recorded: a Transform that reads no header marks nothing", ctx do
      vars =
        recorded(
          "transform",
          %{"source" => %{"in" => "query", "name" => "q"}, "target" => var("copy")},
          Map.put(@request, :query_string, "q=kept"),
          ctx.tenant.id
        )

      assert vars["copy"] == "kept"
    end

    test "recorded: marks from another pipeline's summary apply", ctx do
      summary = %{steps: [%{vars: %{"cookie_var" => "c=1"}}]}

      marks =
        StepVars.header_marks([
          %{steps: [%{summary: %{"header_vars" => %{"cookie_var" => "secret"}}}]}
        ])

      assert marks == %{"cookie_var" => "secret"}

      %{steps: [entry]} = StepVars.redact_summary(summary, ctx.tenant.id, marks)
      assert entry.vars["cookie_var"] == DataRedactor.redacted_value()
    end

    test "recorded: a failed step's selected values on its error are redacted alike", ctx do
      error = %{
        type: "http_status",
        outputs: %{"cookie_var" => "c=1", "st" => 500},
        header_vars: %{"cookie_var" => "secret"}
      }

      %{steps: [entry], error: top} =
        StepVars.redact_summary(%{steps: [%{error: error}], error: error}, ctx.tenant.id)

      redacted = DataRedactor.redacted_value()
      assert entry.error.outputs == %{"cookie_var" => redacted, "st" => 500}
      assert top.outputs["cookie_var"] == redacted
    end

    test "recorded: a failed call's response on its error: headers redacted, a big body cut",
         ctx do
      body = String.duplicate("x", StepVars.recorded_bytes() + 10)

      error = %{
        type: "http_status",
        request: %{"method" => "GET", "url" => "https://s:443/", "query" => %{"a" => "1"}},
        response: %{"status" => 500, "headers" => %{"secret" => "s3cr3t"}, "body" => body}
      }

      %{error: recorded} = StepVars.redact_summary(%{steps: [], error: error}, ctx.tenant.id)

      assert recorded.response["headers"]["secret"] == DataRedactor.redacted_value()
      assert %{"$cut" => true, "bytes" => bytes} = recorded.response["body"]
      assert bytes == byte_size(body)
      assert recorded.request["query"] == %{"a" => "1"}
    end

    test "shown: a marked variable is masked as its header", ctx do
      marks = %{"t" => "token", "all" => "*"}
      vars = %{"t" => "abc", "all" => %{"token" => "abc", "etag" => "v1"}}
      shown = StepVars.shown(vars, ctx.tenant.id, ctx.tenant.id, marks)

      refute shown["t"] == "abc"
      refute shown["all"] =~ "abc"
      assert shown["all"] =~ "v1"
      assert StepVars.shown(vars, ctx.tenant.id, :unmasked, marks)["t"] == "abc"
    end

    test "shown: all the headers at a path are masked key by key, an outer parameter by its mark",
         ctx do
      vars = %{"all" => %{"a" => %{"token" => "abc", "etag" => "v1"}}}
      shown = StepVars.shown(vars, ctx.tenant.id, ctx.tenant.id, %{"all" => "*"})

      refute shown["all"] =~ "abc"
      assert shown["all"] =~ "v1"

      marks = StepVars.outer_marks(%{"outer.p" => "token", "p" => "etag"})
      assert marks == %{"p" => "token"}
      refute StepVars.shown(%{"p" => "abc"}, ctx.tenant.id, ctx.tenant.id, marks)["p"] == "abc"
    end
  end

  describe "what a template read, as shown" do
    setup %{tenant: tenant} do
      tenant =
        tenant
        |> Ash.Changeset.for_update(:update, %{mask_query_params: ["key"]}, authorize?: false)
        |> Ash.update!(authorize?: false)

      SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
      {:ok, tenant: tenant}
    end

    test "a header read at a path inside all the headers is masked as that header", ctx do
      t = ctx.tenant.id
      assert StepVars.shown_read("t-1", "*", ["token"], "h", t, t) != "t-1"
      assert StepVars.shown_read("ok", "*", ["other"], "h", t, t) == "ok"

      whole = StepVars.shown_read(~s({"token":"t-1","other":"ok"}), "*", [], "h", t, t)
      refute whole =~ "t-1"
      assert whole =~ "ok"

      assert StepVars.shown_read("t-1", "*", ["token"], "h", t, :unmasked) == "t-1"
    end

    test "all the headers read whole but not as an object are not shown", ctx do
      t = ctx.tenant.id

      assert StepVars.shown_read("Bearer t-1", "*", [], "h", t, t) ==
               StepVars.secret_placeholder()

      assert StepVars.shown_read(~s(["t-1"]), "*", [], "h", t, t) == StepVars.secret_placeholder()
    end

    test "a header mark, a secret mark and a masked name each mask what was read", ctx do
      t = ctx.tenant.id
      assert StepVars.shown_read("v", "token", ["a", "b"], "x", t, t) != "v"

      assert StepVars.shown_read("v", StepVars.secret_mark(), [], "x", t, t) ==
               StepVars.secret_placeholder()

      assert StepVars.shown_read("v", nil, ["a"], "token", t, t) != "v"
      assert StepVars.shown_read("v", nil, ["a"], nil, t, t) == "v"
      assert StepVars.shown_read("", "token", [], "x", t, t) == ""
    end

    test "a failed call's headers, URL and query parameters are masked", ctx do
      t = ctx.tenant.id
      assert StepVars.shown_error_read("t-1", ["headers", "token"], t, t) != "t-1"
      assert StepVars.shown_error_read("v", ["query", "key"], t, t) != "v"
      refute StepVars.shown_error_read("https://a.test/x?key=k-1", ["url"], t, t) =~ "k-1"

      whole =
        StepVars.shown_error_read(
          Jason.encode!(%{
            "url" => "https://a.test/x?key=k-1",
            "query" => %{"key" => "k-1", "page" => "2"},
            "headers" => %{"token" => "t-1", "accept" => "json"}
          }),
          [],
          t,
          t
        )

      refute whole =~ "k-1"
      refute whole =~ "t-1"
      assert whole =~ "json"
      assert whole =~ ~s("page":"2")
    end

    test "step_output_marks/1 marks every step's headers, header outputs and secret value" do
      result = %{
        request_outcomes: [
          %{id: "copy", summary: %{header_outputs: %{"body" => "token"}}},
          %{id: "read", summary: %{secret_outputs: true}, calls: [%{id: "inner", summary: %{}}]}
        ]
      }

      marks = StepVars.step_output_marks(result)
      assert marks["steps.copy.body"] == "token"
      assert marks["steps.copy.headers"] == "*"
      assert marks["steps.read.value"] == StepVars.secret_mark()
      assert marks["steps.inner.headers"] == "*"
      refute Map.has_key?(marks, "steps.copy.value")
    end

    test "step_output_marks/1 keeps a secret mark over a later step of the same id" do
      result = %{
        request_outcomes: [
          %{id: "read", summary: %{secret_outputs: true}},
          %{id: "read", summary: %{header_outputs: %{"value" => "accept"}}}
        ]
      }

      assert StepVars.step_output_marks(result)["steps.read.value"] == StepVars.secret_mark()
    end
  end
end
