defmodule AlterneraProxy.Pipelines.BodyStepsTest do
  @moduledoc """
  `BodySteps`: which stored pipelines the tenant's body transformations
  being off affects, and whether their body steps fail (Refuse) or are
  skipped (Bypass).
  """

  # async: false — `affected/2` reads the body transformations setting
  # from the application-wide settings cache.
  use AlterneraProxy.DataCase, async: false
  import AlterneraProxy.TestHelpers
  import ExUnit.CaptureLog

  alias AlterneraProxy.Pipelines.BodySteps

  @body_step %{
    "id" => "append",
    "plugin" => "transform",
    "settings" => %{"actions" => [%{"action" => "append", "value" => "!"}]}
  }
  @head_step %{
    "id" => "tag",
    "plugin" => "rewrite",
    "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"x-tag" => "1"}}]}
  }
  @upstream %{"id" => "upstream", "plugin" => "upstream", "settings" => %{}}

  setup do
    {:ok,
     tenant:
       create_tenant(%{
         name: "Body Steps #{System.unique_integer([:positive])}",
         body_transformations_enabled: false
       })}
  end

  defp pipeline(attrs) do
    Map.merge(
      %{
        id: Ecto.UUID.generate(),
        name: "P",
        before: [],
        implementation: [@upstream],
        after: [],
        on_error: [],
        over_limit: "refuse"
      },
      attrs
    )
  end

  describe "effect/2" do
    test "a request body step refuses by default and bypasses with Bypass", %{tenant: tenant} do
      assert BodySteps.effect(tenant.id, pipeline(%{before: [@body_step]})) == :refuse

      assert BodySteps.effect(tenant.id, pipeline(%{before: [@body_step], over_limit: "bypass"})) ==
               :bypass
    end

    test "a response body step counts too", %{tenant: tenant} do
      assert BodySteps.effect(tenant.id, pipeline(%{after: [@body_step]})) == :refuse
    end

    test "a pipeline with head steps only is not affected", %{tenant: tenant} do
      assert BodySteps.effect(tenant.id, pipeline(%{before: [@head_step]})) == nil
      assert BodySteps.effect(tenant.id, pipeline(%{})) == nil
    end

    test "string keys, as an export holds them, work as well", %{tenant: tenant} do
      stored = %{
        "before" => [@body_step],
        "implementation" => [@upstream],
        "over_limit" => "bypass"
      }

      assert BodySteps.effect(tenant.id, stored) == :bypass
    end
  end

  describe "affected/2" do
    test "maps the affected pipelines by id while transformations are off", %{tenant: tenant} do
      refuse = pipeline(%{before: [@body_step]})
      bypass = pipeline(%{after: [@body_step], over_limit: "bypass"})
      head = pipeline(%{before: [@head_step]})

      assert BodySteps.affected(tenant.id, [refuse, bypass, head]) == %{
               refuse.id => :refuse,
               bypass.id => :bypass
             }
    end

    test "is empty while transformations are on", %{tenant: tenant} do
      update_tenant_and_sync(tenant, %{body_transformations_enabled: true})

      assert BodySteps.affected(tenant.id, [pipeline(%{before: [@body_step]})]) == %{}
    end

    test "a step that cannot be read does not mark the pipeline", %{tenant: tenant} do
      broken = pipeline(%{before: [%{"plugin" => "no-such-plugin"}]})
      ok = pipeline(%{before: [@body_step]})

      capture_log(fn ->
        assert BodySteps.affected(tenant.id, [broken, ok]) == %{ok.id => :refuse}
      end)
    end
  end

  describe "would_affect/2" do
    test "maps the affected pipelines whatever the setting is now", %{tenant: tenant} do
      refuse = pipeline(%{before: [@body_step]})
      bypass = pipeline(%{after: [@body_step], over_limit: "bypass"})
      head = pipeline(%{before: [@head_step]})
      expected = %{refuse.id => :refuse, bypass.id => :bypass}

      assert BodySteps.would_affect(tenant.id, [refuse, bypass, head]) == expected

      update_tenant_and_sync(tenant, %{body_transformations_enabled: true})

      assert BodySteps.would_affect(tenant.id, [refuse, bypass, head]) == expected
      assert BodySteps.would_affect(tenant.id, []) == %{}
    end
  end
end
