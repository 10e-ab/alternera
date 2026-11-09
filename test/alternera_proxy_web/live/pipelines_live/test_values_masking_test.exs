defmodule AlterneraProxyWeb.PipelinesLive.TestValuesMaskingTest do
  @moduledoc """
  A pipeline test's recorded values as a viewer who may see unmasked
  values sees them (`masked` false): still masked where the tenant's lists
  say, as the API shows them. The failure table of the Tests panel, the
  flow and the test editor (`TestsPanel.result_detail/1`), the rows of
  test review (`PipelineTestApi.hide_failure/2`, which it calls), and an
  update review's header and body diff (`TestReviewUpdate.details/1`).

  async: false — the masking reads the application-wide settings cache.
  """

  use AlterneraProxy.DataCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.SettingsCache
  alias AlterneraProxy.Testing.PipelineTestApi
  alias AlterneraProxyWeb.PipelinesLive.TestReviewUpdate
  alias AlterneraProxyWeb.PipelinesLive.TestsPanel

  @secret "s3cr3t-saved"
  @other "s3cr3t-now"

  setup do
    tenant =
      create_tenant(%{
        mask_headers: ["x-secret"],
        mask_body_patterns: [~S("password"\s*:\s*"[^"]*")]
      })

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    test = %{
      input: %{"method" => "GET", "url" => "https://a.example.test/", "headers" => %{}},
      stubs: [],
      store_seed: [],
      expectations: %{
        "assertions" => [
          %{
            "id" => "a1",
            "type" => "response_header",
            "header_name" => "x-secret",
            "operator" => "equals",
            "value" => @secret
          },
          %{"id" => "a2", "type" => "status", "operator" => "equals", "value" => "200"}
        ]
      }
    }

    failed = [
      %{
        id: "a1",
        type: "response_header",
        expected: @secret,
        actual: @other,
        reason: "expected '#{@secret}', got '#{@other}'"
      },
      %{id: "a2", type: "status", expected: 200, actual: 500, reason: "expected 200, got 500"}
    ]

    {:ok,
     tenant: tenant, pipeline_test: test, result: %{outcome: :failed, detail: %{failed: failed}}}
  end

  test "hide_failure masks both sides of a masked header and keeps the rest",
       %{tenant: tenant, pipeline_test: test, result: result} do
    hiding = PipelineTestApi.failure_hiding(test, tenant.id)
    [header, status] = Enum.map(result.detail.failed, &PipelineTestApi.hide_failure(&1, hiding))

    refute inspect(header) =~ @secret
    refute inspect(header) =~ @other
    assert status.expected == 200
    assert status.actual == 500
  end

  test "the failure table hides the masked values from a viewer who sees values",
       %{tenant: tenant, pipeline_test: test, result: result} do
    html =
      render_component(&TestsPanel.result_detail/1,
        dom_id: "t",
        result: result,
        masked: false,
        tenant_id: tenant.id,
        test: test
      )

    refute html =~ @secret
    refute html =~ @other
    assert html =~ "500"
  end

  test "an update review hides a masked header's values and the body's masked text",
       %{tenant: tenant} do
    candidate = %{
      id: Ecto.UUID.generate(),
      tenant_id: tenant.id,
      headers_diff: %{
        "x-secret" => %{"change" => "changed", "old" => @secret, "new" => @other},
        "content-type" => %{"change" => "changed", "old" => "text/plain", "new" => "text/html"}
      },
      response_diff: ~s(- {"password":"#{@secret}"}\n+ {"password":"#{@other}"}),
      diff_summary: %{},
      status_code_changed: false,
      detected_at: DateTime.utc_now(),
      exchange_id: nil
    }

    html =
      render_component(&TestReviewUpdate.details/1,
        entry: %{candidate: candidate, test: %{}, stub: %{status_code: 200}},
        masked: false,
        target: nil
      )

    refute html =~ @secret
    refute html =~ @other
    assert html =~ "text/html"
    assert html =~ "password"
  end
end
