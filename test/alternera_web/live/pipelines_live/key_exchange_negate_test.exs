defmodule AlterneraWeb.PipelinesLive.KeyExchangeNegateTest do
  @moduledoc """
  A key exchange row reads as a sentence, Client · is / is not ·
  Post-quantum: picking "is not" stores `negate: true`, so a match can
  take every client that is not post-quantum.
  """
  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Pipelines.Pipeline

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Quantum",
          host_pattern: "api.example.com",
          priority: 50,
          conditions: [
            %{"type" => "key_exchange", "field" => "client", "value" => "post_quantum"}
          ]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    {:ok, conn: log_in_user(conn, user), tenant: tenant, pipeline: pipeline}
  end

  test "is not stores negate and shows it selected", %{
    conn: conn,
    pipeline: pipeline,
    tenant: tenant
  } do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    select = element(view, "select[name$='[negate]']")
    [name] = select |> render() |> LazyHTML.from_fragment() |> LazyHTML.attribute("name")

    ["condition", key, "negate"] =
      Regex.run(~r/^(condition)\[(.+)\]\[(negate)\]$/, name, capture: :all_but_first)

    render_change(select, %{
      "_target" => ["condition", key, "negate"],
      "condition" => %{key => %{"negate" => "true"}}
    })

    assert view
           |> element("select[name$='[negate]'] option[selected]")
           |> render() =~ "is not"

    view |> form("form[phx-submit='save']") |> render_submit()

    saved = Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: tenant.id)
    assert [%{"type" => "key_exchange", "negate" => true}] = saved.conditions
  end
end
