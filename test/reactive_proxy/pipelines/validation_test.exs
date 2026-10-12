defmodule ReactiveProxy.Pipelines.ValidationTest do
  @moduledoc """
  `Pipelines.Validation.validate/2` checks a pipeline as a save would,
  with the same changes the create and update actions run, and writes
  nothing. Errors are keyed by field, section and node, so a program (and
  the editor) can put each one where it belongs.
  """
  use ReactiveProxy.DataCase, async: true

  require Ash.Query

  alias ReactiveProxy.Licensing
  alias ReactiveProxy.Pipelines.Pipeline
  alias ReactiveProxy.Pipelines.Validation

  @header %{
    "plugin" => "rewrite",
    "settings" => %{"rewrites" => [%{"type" => "headers", "add" => %{"X-A" => "1"}}]}
  }

  setup do
    tenant = ReactiveProxy.TestHelpers.create_tenant()
    {:ok, tenant_id: tenant.id}
  end

  defp attrs(extra),
    do: Map.merge(%{name: "checked", host_pattern: "api.example.com"}, extra)

  defp count(tenant_id) do
    Pipeline
    |> Ash.Query.filter(tenant_id == ^tenant_id)
    |> Ash.count!(authorize?: false, tenant: tenant_id)
  end

  test "a valid pipeline: valid, no errors, the sections as save stores them", %{tenant_id: t} do
    assert %{valid: true, errors: [], sections: sections} =
             Validation.validate(attrs(%{on_receive: [@header], on_send: [@header]}),
               tenant_id: t
             )

    assert [%{"id" => "rewrite-1"}] = sections["on_receive"]
    assert [%{"id" => "rewrite-2"}] = sections["on_send"]
    assert sections["on_error"] == []
    assert count(t) == 0
  end

  describe "streaming" do
    @append %{
      "plugin" => "transform",
      "settings" => %{"actions" => [%{"action" => "append", "value" => "!"}]}
    }

    @regex %{
      "plugin" => "transform",
      "settings" => %{
        "actions" => [%{"action" => "regex_replace", "pattern" => "a", "replacement" => "b"}]
      }
    }

    test "says per side whether its body steps stream, and why not", %{tenant_id: t} do
      assert %{valid: true, streaming: streaming} =
               Validation.validate(attrs(%{on_receive: [@append], on_send: [@regex]}),
                 tenant_id: t
               )

      assert streaming.request == true
      assert %{holds: reason} = streaming.response
      assert reason =~ "regex_replace needs the whole body"
    end

    test "a side without body steps says nothing", %{tenant_id: t} do
      assert %{streaming: %{request: nil, response: nil}} =
               Validation.validate(attrs(%{on_receive: [@header]}), tenant_id: t)
    end

    test "an invalid pipeline has no streaming answer", %{tenant_id: t} do
      assert %{valid: false, streaming: nil} =
               Validation.validate(%{name: "", host_pattern: "a.example.com"}, tenant_id: t)
    end
  end

  test "string keys are taken as well", %{tenant_id: t} do
    assert %{valid: true} =
             Validation.validate(
               %{"name" => "s", "host_pattern" => "a.example.com", "on_receive" => [@header]},
               tenant_id: t
             )
  end

  test "a step the plugin refuses: keyed by section and node", %{tenant_id: t} do
    bad = %{"plugin" => "rewrite", "settings" => %{"rewrites" => "nope"}}

    assert %{valid: false, errors: [error]} =
             Validation.validate(attrs(%{on_receive: [@header, bad]}), tenant_id: t)

    assert error.field == "on_receive"
    assert error.section == "on_receive"
    assert error.node == "on_receive/1"
    assert is_binary(error.message) and error.message != ""
    refute error.message =~ "on_receive step"
    assert count(t) == 0
  end

  test "a node with an id is named by its id", %{tenant_id: t} do
    bad = %{"id" => "broken", "plugin" => "nope", "settings" => %{}}

    assert %{valid: false, errors: [%{node: "broken", section: "on_send", message: message}]} =
             Validation.validate(attrs(%{on_send: [bad]}), tenant_id: t)

    assert message =~ "not installed"
  end

  test "a step in a section its plugin does not allow", %{tenant_id: t} do
    Licensing.put_test_override(:features, %{configuration_plugin: true})
    on_exit(fn -> Licensing.delete_test_override(:features) end)
    config = %{"plugin" => "configuration", "settings" => %{"timeout_ms" => 3000}}

    assert %{valid: false, errors: [%{section: "on_send", message: message}]} =
             Validation.validate(attrs(%{on_send: [config]}), tenant_id: t)

    assert message =~ "On receive only"
  end

  test "a Call to a pipeline that does not exist is refused, as save refuses it", %{tenant_id: t} do
    call = %{"plugin" => "call", "settings" => %{"pipeline_id" => Ecto.UUID.generate()}}

    assert %{valid: false, errors: [%{section: "on_receive", node: "call-1", message: message}]} =
             Validation.validate(attrs(%{on_receive: [call]}), tenant_id: t)

    assert message =~ "does not exist"
  end

  test "a field outside the sections: no section, no node", %{tenant_id: t} do
    assert %{valid: false, errors: errors} =
             Validation.validate(%{host_pattern: "a.example.com"}, tenant_id: t)

    assert %{field: "name", section: nil, node: nil} = Enum.find(errors, &(&1.field == "name"))
  end

  describe "against a stored pipeline (update semantics)" do
    setup %{tenant_id: t} do
      Licensing.put_test_override(:features, %{configuration_plugin: true})
      on_exit(fn -> Licensing.delete_test_override(:features) end)
      config = %{"plugin" => "configuration", "settings" => %{"timeout_ms" => 3000}}

      {:ok, pipeline} =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          Map.put(attrs(%{on_receive: [config]}), :tenant_id, t)
        )
        |> Ash.create(authorize?: false, tenant: t)

      {:ok, pipeline: pipeline, config: config}
    end

    test "only the given fields are checked; a stored step left as it was is exempt",
         %{tenant_id: t, pipeline: pipeline, config: config} do
      Licensing.put_test_override(:features, %{configuration_plugin: false})

      assert %{valid: true} =
               Validation.validate(%{on_receive: pipeline.on_receive ++ [@header]},
                 tenant_id: t,
                 pipeline: pipeline
               )

      changed = put_in(config, ["settings", "timeout_ms"], 4000)

      assert %{valid: false, errors: [%{message: message}]} =
               Validation.validate(%{on_receive: [changed]}, tenant_id: t, pipeline: pipeline)

      assert message =~ "licence"
      assert count(t) == 1
    end
  end

  describe "locate/1" do
    test "splits a section message into section, node and text" do
      assert Validation.locate("on_receive step rewrite-1: bad settings") ==
               {"on_receive", "rewrite-1", "bad settings"}

      assert Validation.locate("on_send step on_send/2/try/0: bad") ==
               {"on_send", "on_send/2/try/0", "bad"}

      assert Validation.locate("on_receive step choice-1 branch 0: needs a when") ==
               {"on_receive", "choice-1", "branch 0: needs a when"}

      assert Validation.locate("on_receive must be a list of steps") == nil
    end
  end
end
