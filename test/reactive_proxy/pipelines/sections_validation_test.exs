defmodule ReactiveProxy.Pipelines.StepsValidationTest do
  @moduledoc """
  Every write of a pipeline's steps is checked by the step's plugin: an
  unknown plugin or settings the plugin refuses fail the write with the
  step's position and the plugin's message. A licence-gated plugin cannot be
  added or changed without its feature, but a stored step that is left as it
  was does not block other edits.
  """
  use ReactiveProxy.DataCase, async: true

  alias ReactiveProxy.Licensing
  alias ReactiveProxy.Pipelines.Pipeline

  setup do
    tenant = ReactiveProxy.TestHelpers.create_tenant()
    Licensing.put_test_override(:features, %{configuration_plugin: true})
    on_exit(fn -> Licensing.delete_test_override(:features) end)
    {:ok, tenant_id: tenant.id}
  end

  defp create_pipeline(tenant_id, steps, name \\ "p") do
    Pipeline
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant_id,
      name: name,
      host_pattern: "api.example.com",
      steps: steps
    })
    |> Ash.create(authorize?: false, tenant: tenant_id)
  end

  defp update_pipeline(pipeline, attrs) do
    pipeline
    |> Ash.Changeset.for_update(:update, attrs)
    |> Ash.update(authorize?: false, tenant: pipeline.tenant_id)
  end

  defp messages({:error, %Ash.Error.Invalid{errors: errors}}),
    do: Enum.map(errors, &Exception.message/1)

  @header %{
    "plugin" => "rewrite",
    "settings" => %{
      "direction" => "request",
      "rewrites" => [%{"type" => "headers", "add" => %{"X-A" => "1"}}]
    }
  }
  @timeout %{"plugin" => "configuration", "settings" => %{"timeout_ms" => 30_000}}

  test "accepts no steps, one step, and the same plugin twice", %{tenant_id: tenant_id} do
    assert {:ok, %{steps: []}} = create_pipeline(tenant_id, [], "none")
    assert {:ok, %{steps: [_]}} = create_pipeline(tenant_id, [@header], "one")
    assert {:ok, %{steps: [_, _]}} = create_pipeline(tenant_id, [@header, @header], "twice")
  end

  test "keeps the steps in the order given", %{tenant_id: tenant_id} do
    {:ok, pipeline} = create_pipeline(tenant_id, [@timeout, @header])
    assert Enum.map(pipeline.steps, & &1["plugin"]) == ["configuration", "rewrite"]
  end

  test "refuses an unknown plugin, naming the step", %{tenant_id: tenant_id} do
    result = create_pipeline(tenant_id, [@header, %{"plugin" => "nope", "settings" => %{}}])
    assert {:error, _} = result
    assert Enum.any?(messages(result), &(&1 =~ "step 2" and &1 =~ "nope"))
  end

  test "refuses settings the plugin refuses, with its message", %{tenant_id: tenant_id} do
    bad = %{"plugin" => "configuration", "settings" => %{"timeout_ms" => 50}}
    result = create_pipeline(tenant_id, [bad])
    assert {:error, _} = result
    assert Enum.any?(messages(result), &(&1 =~ "step 1" and &1 =~ "timeout_ms=50"))
  end

  test "refuses a Rewrite or Transform step without a direction or with a type it does not take",
       %{tenant_id: tenant_id} do
    no_direction = %{"plugin" => "transform", "settings" => %{"actions" => []}}
    result = create_pipeline(tenant_id, [@header, no_direction], "no direction")

    assert [message] = messages(result)
    assert message =~ "step 2: Transform needs a direction: request or response"

    response_path = %{
      "plugin" => "rewrite",
      "settings" => %{
        "direction" => "response",
        "rewrites" => [%{"type" => "rewrite", "new_path" => "/v2"}]
      }
    }

    result = create_pipeline(tenant_id, [response_path], "response path")

    assert Enum.any?(
             messages(result),
             &(&1 =~
                 ~s{step 1: response rewrite 1: a Rewrite step on the response changes headers only, not "rewrite"})
           )

    body_in_rewrite = %{
      "plugin" => "rewrite",
      "settings" => %{
        "direction" => "request",
        "rewrites" => [%{"type" => "body", "action" => "append", "value" => "!"}]
      }
    }

    result = create_pipeline(tenant_id, [@header, body_in_rewrite], "body in rewrite")

    assert Enum.any?(
             messages(result),
             &(&1 =~ ~s{step 2: request rewrite 1: "body" belongs in a Transform step})
           )
  end

  test "refuses a step that is not an object or has no plugin", %{tenant_id: tenant_id} do
    assert {:error, _} = create_pipeline(tenant_id, ["transform"], "a")
    assert {:error, _} = create_pipeline(tenant_id, [%{"settings" => %{}}], "b")
  end

  test "without the feature a new Configuration step is refused", %{tenant_id: tenant_id} do
    Licensing.put_test_override(:features, %{configuration_plugin: false})
    result = create_pipeline(tenant_id, [@timeout])
    assert {:error, _} = result
    assert Enum.any?(messages(result), &(&1 =~ "Configuration" and &1 =~ "licen"))
    assert {:ok, _} = create_pipeline(tenant_id, [@header], "transform only")
  end

  test "without the feature a stored Configuration step that is left alone does not block an edit",
       %{tenant_id: tenant_id} do
    {:ok, pipeline} = create_pipeline(tenant_id, [@timeout, @header])
    Licensing.put_test_override(:features, %{configuration_plugin: false})

    assert {:ok, %{description: "edited"}} = update_pipeline(pipeline, %{description: "edited"})
    assert {:ok, _} = update_pipeline(pipeline, %{steps: [@timeout]})

    changed = %{"plugin" => "configuration", "settings" => %{"timeout_ms" => 60_000}}
    assert {:error, _} = update_pipeline(pipeline, %{steps: [changed, @header]})
  end
end
