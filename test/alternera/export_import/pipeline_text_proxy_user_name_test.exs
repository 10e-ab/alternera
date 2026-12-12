defmodule Alternera.ExportImport.PipelineTextProxyUserNameTest do
  @moduledoc """
  The pipeline's text (the Text layout, the assistant's pipeline text) and
  the History comparison's text diff name a step's proxy user and the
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
      TestHelpers.create_proxy_user(tenant, %{
        display_name: "erp-sapi pipelines",
        pipelines_may_act_as: true
      })

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "Master part",
        host_pattern: "parts.callee.invalid",
        access_proxy_users: [user.id],
        before: [],
        implementation: [
          %{
            "id" => "item",
            "plugin" => "request",
            "settings" => %{"url" => "https://parts.example/Set", "proxy_user_id" => user.id}
          }
        ],
        after: []
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)
      |> Map.from_struct()

    %{tenant: tenant, user: user, pipeline: pipeline}
  end

  test "the text names the step's and the access block's proxy user", %{
    user: user,
    pipeline: pipeline
  } do
    text = PipelineText.render(pipeline)

    assert text =~ "proxy_user_id: #{user.id}"
    assert text =~ "proxy_user_name: erp-sapi pipelines"
    assert text =~ ~r/access_proxy_user_names:\n\s+#{user.id}: erp-sapi pipelines/
  end

  test "the names read back as nothing: the ids are what a save keeps", %{
    user: user,
    pipeline: pipeline
  } do
    assert {:ok, fields} = pipeline |> PipelineText.render() |> PipelineText.parse()

    assert [%{"settings" => settings}] = fields["implementation"]
    assert settings["proxy_user_id"] == user.id
    refute Map.has_key?(settings, "proxy_user_name")
    refute Map.has_key?(fields, "access_proxy_user_names")
    assert fields["access_proxy_users"] == [user.id]
  end

  test "a pipeline without a tenant renders the ids alone", %{pipeline: pipeline} do
    text = pipeline |> Map.delete(:tenant_id) |> PipelineText.render()
    refute text =~ "proxy_user_name"
  end

  test "the History text diff names the proxy user a changed step acts as", %{
    tenant: tenant,
    user: user,
    pipeline: old
  } do
    other =
      TestHelpers.create_proxy_user(tenant, %{
        display_name: "billing pipelines",
        pipelines_may_act_as: true
      })

    new =
      update_in(
        old,
        [:implementation, Access.at(0), "settings"],
        &Map.put(&1, "proxy_user_id", other.id)
      )

    lines =
      Enum.map(
        FlowHistory.text_diff(old, new),
        &{&1.type, String.trim(Enum.map_join(&1.segments, fn {_kind, text} -> text end))}
      )

    assert {:removed, "proxy_user_name: erp-sapi pipelines"} in lines
    assert {:added, "proxy_user_name: billing pipelines"} in lines
    assert user.id != other.id
  end
end
