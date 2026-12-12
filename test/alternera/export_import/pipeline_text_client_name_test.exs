defmodule Alternera.ExportImport.PipelineTextClientNameTest do
  @moduledoc """
  The pipeline's text (the Text layout, the assistant's pipeline text) and
  the History comparison's text diff name a step's client and the
  access block's beside their ids, read from the tenant. The text reads
  the names back as nothing: a save keeps the ids alone.
  """
  use Alternera.DataCase, async: true

  alias Alternera.ExportImport.PipelineText
  alias Alternera.Pipelines.Pipeline
  alias Alternera.TestHelpers
  alias AlterneraWeb.PipelinesLive.FlowHistory

  setup do
    tenant = TestHelpers.create_tenant()

    user =
      TestHelpers.create_client(tenant, %{
        display_name: "erp-sapi pipelines",
        pipelines_may_act_as: true
      })

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "Master part",
        host_pattern: "parts.callee.invalid",
        access_clients: [user.id],
        before: [],
        implementation: [
          %{
            "id" => "item",
            "plugin" => "request",
            "settings" => %{"url" => "https://parts.example/Set", "as_client_id" => user.id}
          }
        ],
        after: []
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)
      |> Map.from_struct()

    %{tenant: tenant, user: user, pipeline: pipeline}
  end

  test "the text names the step's and the access block's client", %{
    user: user,
    pipeline: pipeline
  } do
    text = PipelineText.render(pipeline)

    assert text =~ "as_client_id: #{user.id}"
    assert text =~ "as_client_name: erp-sapi pipelines"
    assert text =~ ~r/access_client_names:\n\s+#{user.id}: erp-sapi pipelines/
  end

  test "the names read back as nothing: the ids are what a save keeps", %{
    user: user,
    pipeline: pipeline
  } do
    assert {:ok, fields} = pipeline |> PipelineText.render() |> PipelineText.parse()

    assert [%{"settings" => settings}] = fields["implementation"]
    assert settings["as_client_id"] == user.id
    refute Map.has_key?(settings, "as_client_name")
    refute Map.has_key?(fields, "access_client_names")
    assert fields["access_clients"] == [user.id]
  end

  test "a pipeline without a tenant renders the ids alone", %{pipeline: pipeline} do
    text = pipeline |> Map.delete(:tenant_id) |> PipelineText.render()
    refute text =~ "as_client_name"
  end

  test "the History text diff names the client a changed step acts as", %{
    tenant: tenant,
    user: user,
    pipeline: old
  } do
    other =
      TestHelpers.create_client(tenant, %{
        display_name: "billing pipelines",
        pipelines_may_act_as: true
      })

    new =
      update_in(
        old,
        [:implementation, Access.at(0), "settings"],
        &Map.put(&1, "as_client_id", other.id)
      )

    lines =
      Enum.map(
        FlowHistory.text_diff(old, new),
        &{&1.type, String.trim(Enum.map_join(&1.segments, fn {_kind, text} -> text end))}
      )

    assert {:removed, "as_client_name: erp-sapi pipelines"} in lines
    assert {:added, "as_client_name: billing pipelines"} in lines
    assert user.id != other.id
  end
end
