defmodule AlterneraProxy.Pipelines.PreviewMaskingTest do
  @moduledoc """
  `Preview.mask/2` prepares a preview for display with the shared masking
  code (`DataMasker.shown_*`), after the pipeline ran on the real values:
  the request URL's query, the headers and the bodies, before and after,
  redacted by the tenant and masked under the scope. A value a step wrote
  under a masked name is masked, and what changed is judged on the raw
  values, so a masked value a step replaced still reads as changed.
  """
  use AlterneraProxy.DataCase, async: true
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.DataMasker
  alias AlterneraProxy.DataRedactor
  alias AlterneraProxy.PipelineFactory
  alias AlterneraProxy.Pipelines.Preview

  @mask DataMasker.mask_value()

  setup do
    tenant =
      create_tenant(%{
        mask_headers: ["client-secret", "x-api-key"],
        mask_query_params: ["token"],
        mask_body_patterns: [~S("password"\s*:\s*"[^"]*")],
        redaction_enabled: true,
        redact_headers: ["x-redacted"],
        redact_query_params: [],
        redact_body_patterns: []
      })

    AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    exchange = %{
      id: "019a0000-0000-7000-8000-000000000001",
      tenant_id: tenant.id,
      method: "POST",
      url: "https://api.example.com/orders?page=2&token=client-tok",
      request_headers: %{
        "content-type" => "application/json",
        "client-secret" => "recorded-secret"
      },
      request_text_body: ~s({"password":"pw-recorded","qty":1}),
      request_content_type: "application/json",
      request_body_size: 34,
      status_code: 200,
      response_headers: %{"content-type" => "application/json"},
      response_text_body: ~s({"ok":true})
    }

    steps =
      PipelineFactory.side_steps("request", [
        %{
          "type" => "headers",
          "set" => %{
            "client-secret" => "step-secret",
            "X-Api-Key" => "step-written-key",
            "X-Redacted" => "step-redacted"
          }
        },
        %{"type" => "query", "add" => %{"token" => "step-tok"}},
        %{"type" => "body", "action" => "json_set", "field" => "password", "value" => "pw-step"}
      ])

    pipeline = %{
      id: "p",
      name: "orders",
      tenant_id: tenant.id,
      host_pattern: "api.example.com",
      conditions: [],
      on_receive: PipelineFactory.sections_from(steps).on_receive
    }

    result =
      Preview.run(pipeline, exchange, body_transformations_enabled: true, body_cap: 1_000)

    {:ok,
     tenant: tenant, exchange: exchange, result: result, masked: Preview.mask(result, tenant.id)}
  end

  test "masks a response step's answer, as the body and in its stop", %{
    tenant: tenant,
    exchange: exchange
  } do
    answer = ~s({"password":"pw-answer"})

    pipeline = %{
      id: "p",
      name: "orders",
      tenant_id: tenant.id,
      host_pattern: "api.example.com",
      conditions: [],
      on_send: [
        %{
          "plugin" => "transform",
          "settings" => %{"actions" => [%{"action" => "append", "value" => "!"}]}
        },
        %{"plugin" => "fail", "settings" => %{"type" => "denied", "message" => "no"}}
      ],
      on_error: [
        %{
          "plugin" => "respond",
          "settings" => %{"status" => 504, "body" => answer, "content_type" => "application/json"}
        }
      ]
    }

    result =
      Preview.run(pipeline, exchange, body_transformations_enabled: true, body_cap: 1_000)

    assert result.bodies.response.after == answer
    masked = Preview.mask(result, tenant.id)

    assert masked.response.after.status == 504
    assert masked.bodies.response.after =~ @mask
    refute masked.bodies.response.after =~ "pw-answer"
    refute masked.bodies.response.stop.answer.body =~ "pw-answer"
  end

  test "the run itself holds the raw values", %{result: result} do
    assert result.request.after.headers["client-secret"] == "step-secret"
    assert result.request.after.url =~ "token=step-tok"
    assert result.bodies.request.after =~ "pw-step"
  end

  test "masks the URL's query, the headers and the body, before and after", %{masked: masked} do
    shown = inspect(Map.take(masked, [:request, :bodies, :request_outcomes]))

    for secret <- ~w(client-tok step-tok recorded-secret step-secret step-written-key
                     step-redacted pw-recorded pw-step) do
      refute shown =~ secret, "#{secret} is shown"
    end

    assert masked.request.before.headers["client-secret"] == @mask
    assert masked.request.after.headers["client-secret"] == @mask
    # A header a step wrote under a masked name is masked too, and one under
    # a redacted name is shown as the recording would store it.
    assert masked.request.after.headers["X-Api-Key"] == @mask
    assert masked.request.after.headers["X-Redacted"] == DataRedactor.redacted_value()
    assert masked.request.before.url =~ "token=#{@mask}"
    assert masked.request.after.url =~ "token=#{@mask}"
  end

  test "keeps what changed, judged on the raw values", %{result: result, masked: masked} do
    assert masked.request.changed == result.request.changed
    assert masked.request.changed.url
    assert "client-secret" in masked.request.changed.headers
    assert masked.bodies.request.changed?
  end

  test ":unmasked shows the values the pipeline ran on, still redacted", %{result: result} do
    unmasked = Preview.mask(result, :unmasked)

    assert unmasked.request.before.headers["client-secret"] == "recorded-secret"
    assert unmasked.request.after.headers["client-secret"] == "step-secret"
    assert unmasked.request.after.url =~ "token=step-tok"
    assert unmasked.bodies.request.after =~ "pw-step"
    assert unmasked.request.after.headers["X-Redacted"] == DataRedactor.redacted_value()
  end

  describe "the way out and the outputs" do
    test "an outer pipeline's masked header is masked on the way out", ctx do
      outer = %{
        id: "outer",
        name: "outer",
        tenant_id: ctx.tenant.id,
        host_pattern: "api.example.com",
        conditions: [],
        on_send:
          PipelineFactory.sections_from(
            PipelineFactory.side_steps("response", [
              %{"type" => "headers", "set" => %{"X-Api-Key" => "outer-written-key"}}
            ])
          ).on_send
      }

      pipeline = %{
        id: "p",
        name: "orders",
        tenant_id: ctx.tenant.id,
        host_pattern: "api.example.com",
        conditions: [],
        on_receive: []
      }

      result =
        Preview.run(pipeline, ctx.exchange,
          body_transformations_enabled: true,
          body_cap: 1_000,
          outer: [outer]
        )

      assert result.way_out.response.after.headers["X-Api-Key"] == "outer-written-key"

      masked = Preview.mask(result, ctx.tenant.id)
      assert masked.way_out.response.after.headers["X-Api-Key"] == @mask
      refute inspect(masked.way_out) =~ "outer-written-key"
    end

    test "a variable a recorded step wrote from a masked header is masked by its marks", ctx do
      pipeline = %{
        id: "p",
        name: "orders",
        tenant_id: ctx.tenant.id,
        host_pattern: "api.example.com",
        conditions: [],
        on_receive: []
      }

      result =
        Preview.run(pipeline, ctx.exchange,
          body_transformations_enabled: true,
          body_cap: 1_000,
          inputs: %{start: %{"key" => "recorded-key"}}
        )

      assert Preview.mask(result, ctx.tenant.id).variables.vars["key"] == "recorded-key"

      assert Preview.mask(result, ctx.tenant.id, %{"key" => "x-api-key"}).variables.vars["key"] ==
               @mask
    end
  end
end
