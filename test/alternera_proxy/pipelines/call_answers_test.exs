defmodule AlterneraProxy.Pipelines.CallAnswersTest do
  @moduledoc """
  A Call step answers through a callee that answers (`Pipelines.CallAnswers`):
  the save warning about an Implementation that cannot make a response
  (`Pipelines.FlowCheck`, through `Pipelines.Validation`) and the editing
  session's refusal to create one (`Editing.Kinds.Pipeline`) count it.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]

  alias AlterneraProxy.Editing.Document
  alias AlterneraProxy.Editing.Kinds.Pipeline, as: PipelineKind
  alias AlterneraProxy.Pipelines.CallAnswers
  alias AlterneraProxy.Pipelines.Validation

  @answer %{
    "id" => "answer",
    "plugin" => "respond",
    "settings" => %{"status" => 200, "body" => "hi", "content_type" => "text/plain"}
  }

  setup do
    tenant = AlterneraProxy.TestHelpers.create_tenant()
    {:ok, tenant_id: tenant.id}
  end

  defp callee(t, name, implementation, extra \\ %{}) do
    insert_pipeline(
      Map.merge(
        %{
          tenant_id: t,
          name: name,
          host_pattern: "#{name}.internal.example",
          private: true,
          implementation: implementation
        },
        extra
      )
    )
  end

  defp call(id), do: %{"id" => "go", "plugin" => "call", "settings" => %{"pipeline_id" => id}}

  defp caller_warnings(t, target) do
    %{name: "caller", host_pattern: "caller.example", implementation: [call(target)]}
    |> Validation.validate(tenant_id: t)
    |> Map.fetch!(:warnings)
    |> Enum.filter(&(&1 =~ "no step that makes a response"))
  end

  test "a Call to a pipeline whose own steps answer makes the response", %{tenant_id: t} do
    answering = callee(t, "answering", [@answer])
    assert caller_warnings(t, answering.id) == []
  end

  test "a Call to a pipeline that answers nothing does not", %{tenant_id: t} do
    silent = callee(t, "silent", [%{"id" => "upstream", "type" => "upstream"}])
    assert [_warning] = caller_warnings(t, silent.id)
  end

  test "a disabled callee answers nothing: the call fails not_found", %{tenant_id: t} do
    off = callee(t, "off", [@answer], %{enabled: false})
    assert [_warning] = caller_warnings(t, off.id)
  end

  test "a callee answers through its own Call, and a loop ends", %{tenant_id: t} do
    leaf = callee(t, "leaf", [@answer])
    middle = callee(t, "middle", [call(leaf.id)])
    assert caller_warnings(t, middle.id) == []

    lookup =
      CallAnswers.from_summaries(%{
        "a" => %{enabled: true, answers?: false, calls: ["b"]},
        "b" => %{enabled: true, answers?: false, calls: ["a"]}
      })

    refute CallAnswers.answers?(lookup, "a")
  end

  test "the editor creates a pipeline whose only answer is a callee's", %{tenant_id: t} do
    answering = callee(t, "answering", [@answer])
    silent = callee(t, "silent", [%{"id" => "upstream", "type" => "upstream"}])

    document = fn target ->
      Document.new(%{"name" => "caller", "implementation" => [call(target)]})
    end

    assert :ok = PipelineKind.refuse_save(document.(answering.id), nil, t)
    assert {:error, error} = PipelineKind.refuse_save(document.(silent.id), nil, t)
    assert Exception.message(error) =~ "Implementation is empty"
  end
end
