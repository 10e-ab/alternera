defmodule AlterneraWeb.RequestPictureTest do
  @moduledoc """
  A request's picture from its systems and flows
  (`RequestLive.Components.picture/4`, `Intakes.FlowPath`): a flow drawn
  only to the systems it names, a flow without them drawn as before, one
  that starts or ends in Alternera, built once it has a pipeline, systems
  in between on the way in and out, and what a flow names but cannot be
  drawn (a system taken out of the request, a system in between named as
  an end, a passage through a system that is not in between), a flow with
  no known caller, and what a click on the picture selects.
  """

  use ExUnit.Case, async: true

  alias Alternera.Intakes.FlowPath
  alias AlterneraWeb.RequestLive.Components

  @systems [
    %{id: "crm", name: "CRM", role: "sends"},
    %{id: "mdm", name: "Master data", role: "sends"},
    %{id: "mq", name: "Message queue", role: "between"},
    %{id: "erp", name: "ERP", role: "receives"},
    %{id: "tax", name: "Tax rates", role: "looked_up"}
  ]

  defp picture(flows), do: Components.picture(@systems, flows, &"/systems/#{&1}", "The picture")

  defp chip(picture, name), do: Enum.find(picture.flows, &(&1.name == name))

  defp ids(nodes), do: Enum.map(nodes, & &1.id)

  test "a flow written before ends joins every sender to every other system, planned" do
    picture = picture([%{"name" => "Orders"}])

    assert ids(picture.left) == ["crm", "mdm"]
    # No flow passes the queue: no middle column, the queue on the right.
    assert {picture.middle_in, picture.middle_out} == {[], []}
    assert ids(picture.right) == ["mq", "erp", "tax"]

    assert %{from: ["crm", "mdm"], to: ["erp", "tax"], planned: true} = chip(picture, "Orders")
    assert chip(picture, "Orders").comes_through == nil
    assert picture.label == "The picture: 1 flow planned"
  end

  test "no flows: one planned chip, To be built" do
    picture = picture([])
    assert [%{id: "new", name: "To be built", planned: true}] = picture.flows
    assert {picture.named, picture.planned} == {0, 0}
  end

  test "a flow is drawn only between the systems it names" do
    picture = picture([%{"name" => "Save contact", "from" => ["crm"], "to" => ["erp"]}])
    assert %{from: ["crm"], to: ["erp"]} = chip(picture, "Save contact")
  end

  test "an empty end is Alternera itself" do
    flow = %{"name" => "Report", "from" => [], "to" => ["erp"]}
    assert %{from: [], to: ["erp"]} = chip(picture([flow]), "Report")
    assert FlowPath.path_words(flow, @systems) == "Alternera → ERP"
  end

  test "a flow with a pipeline is drawn solid, and the label counts both" do
    picture =
      picture([
        %{"name" => "Save contact", "pipeline_id" => "p1"},
        %{"name" => "Customer batch", "comes_through" => "mq"}
      ])

    assert chip(picture, "Save contact").planned == false
    assert chip(picture, "Customer batch").planned == true
    assert {picture.named, picture.planned} == {1, 1}
    assert picture.label == "The picture: 1 with a pipeline, 1 planned"
  end

  test "a system in between on the way in, on the way out, and on both sides" do
    picture =
      picture([
        %{
          "name" => "Customer batch",
          "from" => ["mdm"],
          "comes_through" => "mq",
          "to" => ["erp"]
        },
        %{
          "name" => "Customer report",
          "from" => [],
          "goes_through" => "mq",
          "to" => ["mdm", "crm"]
        }
      ])

    assert ids(picture.middle_in) == ["mq"]
    assert ids(picture.middle_out) == ["mq"]
    # The senders the report goes to are drawn on the right as well.
    assert ids(picture.left) == ["crm", "mdm"]
    assert ids(picture.right) == ["crm", "mdm", "erp", "tax"]

    assert %{comes_through: "mq", goes_through: nil} = chip(picture, "Customer batch")
    assert %{goes_through: "mq", to: ["mdm", "crm"]} = chip(picture, "Customer report")

    assert FlowPath.path_words(
             %{"from" => ["mdm"], "comes_through" => "mq", "to" => ["erp"]},
             @systems
           ) == "Master data → Message queue → Alternera → ERP"

    assert FlowPath.path_words(
             %{"from" => [], "goes_through" => "mq", "to" => ["mdm", "crm"]},
             @systems
           ) == "Alternera → Message queue → Master data, CRM"
  end

  test "only the middle column a flow uses is drawn" do
    picture = picture([%{"name" => "Report", "from" => [], "goes_through" => "mq"}])
    assert {ids(picture.middle_in), ids(picture.middle_out)} == {[], ["mq"]}
    refute "mq" in ids(picture.right)
  end

  test "a system taken out of the request is not drawn, and the flow says so" do
    flow = %{"name" => "Save contact", "from" => ["gone", "crm"], "to" => ["gone-too"]}

    assert %{from: ["crm"], to: []} = chip(picture([flow]), "Save contact")
    ends = FlowPath.flow_ends(flow, @systems)
    assert "starts at 1 system no longer in this request" in ends.off
    assert "goes to 1 system no longer in this request" in ends.off
    assert FlowPath.path_words(flow, @systems) == "CRM → Alternera → no system in the request"
  end

  test "a system in between named as an end is not drawn there" do
    flow = %{"name" => "Odd", "from" => ["mq"], "to" => ["mq", "erp"]}

    assert %{from: [], to: ["erp"]} = chip(picture([flow]), "Odd")

    assert FlowPath.flow_ends(flow, @systems).off == [
             "starts at Message queue, which is In between: pick it as what it passes",
             "goes to Message queue, which is In between: pick it as what it passes"
           ]
  end

  test "a passage through a system that is not in between, or is gone, goes straight" do
    flow = %{"name" => "Odd", "comes_through" => "erp", "goes_through" => "gone"}
    picture = picture([flow])

    assert %{comes_through: nil, goes_through: nil} = chip(picture, "Odd")
    assert {picture.middle_in, picture.middle_out} == {[], []}

    assert FlowPath.flow_ends(flow, @systems).off == [
             "comes through ERP, which is not In between",
             "goes through a system no longer in this request"
           ]
  end

  test "a system that sends and receives is on both sides and is a default start and end" do
    systems =
      [%{id: "mdm", name: "Master data", role: "sends_receives"} | Enum.drop(@systems, 2)] ++
        [%{id: "crm", name: "CRM", role: "sends"}]

    picture = Components.picture(systems, [%{"name" => "Orders"}], &"/systems/#{&1}", "P")

    assert "mdm" in ids(picture.left) and "mdm" in ids(picture.right)
    assert %{from: from, to: to} = chip(picture, "Orders")
    assert "mdm" in from and "mdm" in to
    refute "crm" in to
    assert Components.role_label("sends_receives") == "Sends and receives"
    # Each side says the part it plays there.
    assert Enum.find(picture.left, &(&1.id == "mdm")).sub == "Sends"
    assert Enum.find(picture.right, &(&1.id == "mdm")).sub == "Receives"
  end

  test "a flow with no known caller has no start, whatever from holds" do
    flow = %{"name" => "Get orders", "from" => ["crm"], "no_caller" => "true", "to" => ["erp"]}

    assert %{from: [], to: ["erp"]} = chip(picture([flow]), "Get orders")
    assert FlowPath.path_words(flow, @systems) == "No known caller → Alternera → ERP"
  end

  test "a click selects a system with the flows it takes part in, or a flow" do
    flows = [
      %{"name" => "Orders", "from" => ["crm"], "to" => ["erp"]},
      %{"name" => "Prices", "from" => ["mdm"], "comes_through" => "mq", "to" => ["tax"]}
    ]

    assert %{kind: :system, system: %{id: "erp"}, flows: [{0, %{"name" => "Orders"}}]} =
             Components.picture_selected("erp", @systems, flows)

    assert %{kind: :system, flows: [{1, _}]} = Components.picture_selected("mq", @systems, flows)

    # Grouped by the system's part in each flow.
    assert %{groups: [{:receives, "Receives", [{0, _}]}]} =
             Components.picture_selected("erp", @systems, flows)

    assert %{groups: [{:sends, "Sends", [{1, _}]}]} =
             Components.picture_selected("mdm", @systems, flows)

    assert %{groups: [{:passes, _, [{1, _}]}]} =
             Components.picture_selected("mq", @systems, flows)

    assert %{kind: :flow, index: 1} = Components.picture_selected("flow-1", @systems, flows)
    assert Components.picture_selected("flow-9", @systems, flows) == nil
    assert Components.picture_selected("gone", @systems, flows) == nil
    assert Components.picture_selected(nil, @systems, flows) == nil
  end

  test "one id written by hand counts as a list of one" do
    assert %{from: ["crm"]} = chip(picture([%{"name" => "F", "from" => "crm"}]), "F")
  end
end
