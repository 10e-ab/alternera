defmodule ReactiveProxy.Pipelines.SectionsValidationTest do
  @moduledoc """
  Every write of a pipeline's sections is checked
  (`Pipelines.Changes.ValidateSections`): an unknown plugin, settings the
  plugin refuses, a `direction` in a step's settings or a step in a
  section it cannot run in fail the write with the section, the step and
  the plugin's message (`"<section> step <id or path>: …"`). Accepted
  steps are stored with ids. A licence-gated plugin cannot be added or
  changed without its feature, but a stored step that is left as it was
  does not block other edits.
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

  defp create_pipeline(tenant_id, sections, name \\ "p") do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(%{tenant_id: tenant_id, name: name, host_pattern: "api.example.com"}, sections)
    )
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
    "settings" => %{"rewrites" => [%{"type" => "headers", "add" => %{"X-A" => "1"}}]}
  }
  @timeout %{"plugin" => "configuration", "settings" => %{"timeout_ms" => 30_000}}

  test "accepts no steps, one step, and the same plugin twice", %{tenant_id: tenant_id} do
    assert {:ok, %{on_request: [], on_response: [], on_error: []}} =
             create_pipeline(tenant_id, %{}, "none")

    assert {:ok, %{on_request: [_]}} = create_pipeline(tenant_id, %{on_request: [@header]}, "one")

    assert {:ok, %{on_request: [_, _]}} =
             create_pipeline(tenant_id, %{on_request: [@header, @header]}, "twice")
  end

  test "keeps the steps in the order given, in their sections, with ids", %{tenant_id: tenant_id} do
    {:ok, pipeline} =
      create_pipeline(tenant_id, %{on_request: [@timeout, @header], on_response: [@header]})

    assert Enum.map(pipeline.on_request, & &1["plugin"]) == ["configuration", "rewrite"]
    assert Enum.map(pipeline.on_request, & &1["id"]) == ["configuration-1", "rewrite-1"]
    assert [%{"plugin" => "rewrite", "id" => "rewrite-2"}] = pipeline.on_response
  end

  test "refuses an unknown plugin, naming the section and the step", %{tenant_id: tenant_id} do
    result =
      create_pipeline(tenant_id, %{
        on_request: [@header, %{"plugin" => "nope", "settings" => %{}}]
      })

    assert {:error, _} = result

    assert Enum.any?(
             messages(result),
             &(&1 =~ ~s{on_request step on_request/1: plugin "nope" is not installed})
           )
  end

  test "refuses settings the plugin refuses, with its message", %{tenant_id: tenant_id} do
    bad = %{"plugin" => "configuration", "settings" => %{"timeout_ms" => 50}}
    result = create_pipeline(tenant_id, %{on_request: [bad]})
    assert {:error, _} = result

    assert Enum.any?(
             messages(result),
             &(&1 =~ "on_request step on_request/0" and &1 =~ "timeout_ms=50")
           )
  end

  test "a step given an id is named by it", %{tenant_id: tenant_id} do
    bad = %{"id" => "slow", "plugin" => "configuration", "settings" => %{"timeout_ms" => 50}}
    result = create_pipeline(tenant_id, %{on_request: [bad]})
    assert Enum.any?(messages(result), &(&1 =~ "on_request step slow:"))
  end

  test "refuses a direction in the settings, a step its section cannot run, and a type the plugin does not take",
       %{tenant_id: tenant_id} do
    with_direction = put_in(@header, ["settings", "direction"], "request")
    result = create_pipeline(tenant_id, %{on_request: [@header, with_direction]}, "direction")

    assert Enum.any?(
             messages(result),
             &(&1 =~
                 "on_request step on_request/1: settings take no direction: the section is the step's phase")
           )

    result = create_pipeline(tenant_id, %{on_response: [@timeout]}, "configuration")

    assert Enum.any?(
             messages(result),
             &(&1 =~
                 "on_response step on_response/0: a Configuration step runs in On request only")
           )

    response_path = %{
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "rewrite", "new_path" => "/v2"}]}
    }

    result = create_pipeline(tenant_id, %{on_response: [response_path]}, "response path")

    assert Enum.any?(
             messages(result),
             &(&1 =~
                 ~s{on_response step on_response/0: response rewrite 1: a Rewrite step on the response changes headers only, not "rewrite"})
           )

    body_in_rewrite = %{
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "body", "action" => "append", "value" => "!"}]}
    }

    result =
      create_pipeline(tenant_id, %{on_request: [@header, body_in_rewrite]}, "body in rewrite")

    assert Enum.any?(
             messages(result),
             &(&1 =~
                 ~s{on_request step on_request/1: request rewrite 1: "body" belongs in a Transform step})
           )
  end

  test "refuses a step that is not an object or has no plugin", %{tenant_id: tenant_id} do
    assert {:error, _} = create_pipeline(tenant_id, %{on_request: ["transform"]}, "a")
    assert {:error, _} = create_pipeline(tenant_id, %{on_request: [%{"settings" => %{}}]}, "b")
  end

  test "without the feature a new Configuration step is refused", %{tenant_id: tenant_id} do
    Licensing.put_test_override(:features, %{configuration_plugin: false})
    result = create_pipeline(tenant_id, %{on_request: [@timeout]})
    assert {:error, _} = result
    assert Enum.any?(messages(result), &(&1 =~ "Configuration" and &1 =~ "licen"))
    assert {:ok, _} = create_pipeline(tenant_id, %{on_request: [@header]}, "rewrite only")
  end

  test "without the feature a stored Configuration step that is left alone does not block an edit",
       %{tenant_id: tenant_id} do
    {:ok, pipeline} = create_pipeline(tenant_id, %{on_request: [@timeout, @header]})
    Licensing.put_test_override(:features, %{configuration_plugin: false})

    assert {:ok, %{description: "edited"}} = update_pipeline(pipeline, %{description: "edited"})
    assert {:ok, _} = update_pipeline(pipeline, %{on_request: [@timeout]})

    changed = %{"plugin" => "configuration", "settings" => %{"timeout_ms" => 60_000}}
    assert {:error, _} = update_pipeline(pipeline, %{on_request: [changed, @header]})
  end
end
