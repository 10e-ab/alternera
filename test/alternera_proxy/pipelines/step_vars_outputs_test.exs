defmodule AlterneraProxy.Pipelines.StepVarsOutputsTest do
  @moduledoc """
  A step's outputs in the recorded execution (spec 056 S2,
  `contracts/step-outputs.md` case 7, FR-005; T067): an outcome carries
  `outputs` next to `vars`, the summary keeps a cut copy of a large value
  (`StepVars.cut/1`), and the recording redacts them: a `headers` output
  under the tenant's header rules, by each header's name.
  """
  # async: false — the settings are read from the application-wide cache.
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.DataRedactor
  alias AlterneraProxy.Pipelines.StepOutcomes
  alias AlterneraProxy.Pipelines.StepVars
  alias AlterneraProxy.SettingsCache

  @limit StepVars.recorded_bytes()

  setup do
    tenant =
      create_tenant()
      |> Ash.Changeset.for_update(
        :update,
        %{
          redaction_enabled: true,
          redact_headers: ["authorization"],
          redact_body_patterns: ["secret=[a-z0-9]+"]
        },
        authorize?: false
      )
      |> Ash.update!(authorize?: false)

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    {:ok, tenant: tenant}
  end

  defp outputs(extra \\ %{}) do
    Map.merge(
      %{
        "body" => ~s({"ok":true}),
        "status" => 200,
        "headers" => %{"authorization" => "Bearer s3cr3t", "etag" => "\"v1\""}
      },
      extra
    )
  end

  describe "case 7: redaction" do
    test "a headers output's redacted header is redacted; the others stay", ctx do
      summary = %{steps: [%{plugin: "request", outcome: :applied, outputs: outputs()}]}

      %{steps: [entry]} = StepVars.redact_summary(summary, ctx.tenant.id)

      assert entry.outputs["headers"]["authorization"] == DataRedactor.redacted_value()
      assert entry.outputs["headers"]["etag"] == "\"v1\""
      assert entry.outputs["status"] == 200
      assert entry.outputs["body"] == ~s({"ok":true})
    end

    test "header names match in any case", ctx do
      headers = %{"Authorization" => "Bearer s3cr3t"}
      summary = %{steps: [%{outputs: %{"headers" => headers}}]}

      %{steps: [entry]} = StepVars.redact_summary(summary, ctx.tenant.id)
      assert entry.outputs["headers"]["Authorization"] == DataRedactor.redacted_value()
    end

    test "outputs in a later phase's entry and in a call's entries are redacted too", ctx do
      summary = %{
        steps: [
          %{
            plugin: "call",
            outcome: :called,
            response: %{outcome: :applied, outputs: outputs()},
            calls: [%{plugin: "request", outcome: :applied, outputs: outputs()}]
          }
        ]
      }

      %{steps: [entry]} = StepVars.redact_summary(summary, ctx.tenant.id)

      assert entry.response.outputs["headers"]["authorization"] == DataRedactor.redacted_value()

      assert [%{outputs: %{"headers" => %{"authorization" => redacted}}}] = entry.calls
      assert redacted == DataRedactor.redacted_value()
    end

    test "a status or body output named like a header is not a header", ctx do
      summary = %{steps: [%{outputs: %{"body" => "Bearer x", "status" => 200}}]}
      %{steps: [entry]} = StepVars.redact_summary(summary, ctx.tenant.id)
      assert entry.outputs == %{"body" => "Bearer x", "status" => 200}
    end
  end

  test "a body output is redacted by the tenant's body patterns, cut or whole", ctx do
    cut = StepVars.cut(%{"body" => "secret=abc " <> String.duplicate("x", @limit)})["body"]

    summary = %{
      steps: [
        %{outputs: %{"body" => "token secret=abc here", "status" => 200}},
        %{outputs: %{"body" => cut}}
      ]
    }

    %{steps: [whole, long]} = StepVars.redact_summary(summary, ctx.tenant.id)

    refute whole.outputs["body"] =~ "secret=abc"
    assert whole.outputs["status"] == 200
    assert %{"$cut" => true, "head" => head} = long.outputs["body"]
    refute head =~ "secret=abc"
  end

  describe "the cut" do
    test "the summary records outputs, a large one cut as a variable is" do
      body = String.duplicate("z", @limit * 2)

      outcome = %{
        plugin: "request",
        outcome: :applied,
        summary: %{},
        outputs: outputs(%{"body" => body})
      }

      assert %{outputs: %{"body" => %{"$cut" => true, "bytes" => bytes}, "status" => 200}} =
               StepOutcomes.summary(outcome)

      assert bytes == @limit * 2
    end

    test "outputs within the limit are recorded whole" do
      outcome = %{plugin: "request", outcome: :applied, summary: %{}, outputs: outputs()}
      assert %{outputs: recorded} = StepOutcomes.summary(outcome)
      assert recorded == outputs()
    end

    test "the limit is 64 KiB" do
      assert @limit == 65_536
    end
  end
end
