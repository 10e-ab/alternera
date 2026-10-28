defmodule AlterneraProxy.Pipelines.PipelineDeleteGuardTest do
  @moduledoc """
  A pipeline another pipeline of the tenant calls (a `call` step anywhere in
  its sections or On error, at any depth) cannot be deleted while it is called: the refusal
  names the callers. Disabling it is allowed. Saving a call to a pipeline
  the tenant does not have is refused.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.PipelineFactory
  alias AlterneraProxy.Pipelines.Pipeline

  setup do
    {:ok, tenant_id: AlterneraProxy.TestHelpers.create_tenant().id}
  end

  defp create_named(tenant_id, name, sections \\ %{}) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{tenant_id: tenant_id, name: name, host_pattern: "api.example.com"}
      |> Map.merge(sections)
      |> PipelineFactory.to_flow()
    )
    |> Ash.create(authorize?: false, tenant: tenant_id)
  end

  defp call(id), do: %{"plugin" => "call", "settings" => %{"pipeline_id" => id}}

  defp destroy(pipeline),
    do: pipeline |> Ash.Changeset.for_destroy(:destroy) |> Ash.destroy(authorize?: false)

  test "a called pipeline is not deleted; the refusal names the callers", %{tenant_id: t} do
    {:ok, tax} = create_named(t, "tax")
    {:ok, _} = create_named(t, "checkout", %{on_receive: [call(tax.id)]})

    # At any depth, on either side.
    {:ok, _} =
      create_named(t, "refunds", %{
        on_send: [
          %{
            "type" => "choice",
            "branches" => [
              %{
                "when" => [%{"type" => "method", "value" => "POST"}],
                "steps" => [call(tax.id)]
              }
            ]
          }
        ]
      })

    assert {:error, error} = destroy(tax)
    message = Exception.message(error)
    assert message =~ "tax is called by checkout, refunds"
  end

  defp script(source),
    do: %{
      "plugin" => "script",
      "settings" => %{"source" => source, "target" => %{"in" => "vars", "name" => "out"}}
    }

  test "a script calling it by name or by id is a caller too", %{tenant_id: t} do
    {:ok, tax} = create_named(t, "tax")
    {:ok, _} = create_named(t, "by name", %{on_receive: [script(~s|pipeline.call("tax")|)]})
    {:ok, _} = create_named(t, "by id", %{on_send: [script("pipeline.call('#{tax.id}')")]})

    # Only a call: the name in any other string is not one.
    {:ok, _} = create_named(t, "mentions", %{on_receive: [script(~s|return "tax"|)]})

    assert {:error, error} = destroy(tax)
    assert Exception.message(error) =~ "tax is called by by id, by name"
  end

  test "a call whose stored id has surrounding space is a caller too", %{tenant_id: t} do
    {:ok, tax} = create_named(t, "tax")
    {:ok, _} = create_named(t, "padded", %{on_receive: [call(" #{tax.id} ")]})

    assert {:error, error} = destroy(tax)
    assert Exception.message(error) =~ "tax is called by padded"
  end

  test "a call step naming its callee by name is a caller too", %{tenant_id: t} do
    {:ok, tax} = create_named(t, "tax")
    {:ok, by_name} = create_named(t, "by name")

    # A save only takes an id; an import can store a name, which the call
    # resolves (`CallTargets.fetch/2`).
    AlterneraProxy.Repo.query!(~s(UPDATE pipelines SET "before" = $1 WHERE id = $2), [
      [call("tax")],
      Ecto.UUID.dump!(by_name.id)
    ])

    assert {:error, error} = destroy(tax)
    assert Exception.message(error) =~ "tax is called by by name"
  end

  test "a called pipeline can be disabled", %{tenant_id: t} do
    {:ok, tax} = create_named(t, "tax")
    {:ok, _} = create_named(t, "checkout", %{on_receive: [call(tax.id)]})

    assert {:ok, %{enabled: false}} =
             tax
             |> Ash.Changeset.for_update(:update, %{enabled: false})
             |> Ash.update(authorize?: false)
  end

  test "once nothing calls it, it is deleted", %{tenant_id: t} do
    {:ok, tax} = create_named(t, "tax")
    {:ok, checkout} = create_named(t, "checkout", %{on_receive: [call(tax.id)]})

    {:ok, _} =
      checkout
      |> Ash.Changeset.for_update(:update, %{before: []})
      |> Ash.update(authorize?: false)

    assert :ok = destroy(tax)
  end

  test "a call to a pipeline the tenant does not have is refused", %{tenant_id: t} do
    assert {:error, error} =
             create_named(t, "checkout", %{on_receive: [call(Ecto.UUID.generate())]})

    assert Exception.message(error) =~ "before step"
  end
end
