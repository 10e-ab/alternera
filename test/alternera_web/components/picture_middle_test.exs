defmodule AlterneraWeb.Components.PictureMiddleTest do
  @moduledoc """
  Systems in the middle (a message queue between the senders and
  Alternera, or between Alternera and the receivers): a column of their
  own on each side, only the flows that pass a system drawn through it,
  the other lines kept clear of it, selection through it, and the Mermaid
  text. Without one, the picture keeps its old geometry.
  """

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias AlterneraWeb.Components.Picture

  defp node(id, name), do: %{id: id, name: name, badge: "X", sub: ""}

  defp draw(assigns), do: render_component(&Picture.landscape/1, assigns)

  defp doc(html), do: LazyHTML.from_fragment(html)

  defp attr(fragment, name), do: fragment |> LazyHTML.attribute(name) |> hd()

  # Every node box: name => {x, y, width, height}.
  defp boxes(html) do
    html
    |> doc()
    |> LazyHTML.query("g.alternera-pic-node")
    |> Map.new(fn g ->
      rect = LazyHTML.query(g, "rect.box")
      # A long name is broken over two lines: join them.
      name =
        g
        |> LazyHTML.query("text.alternera-pic-name")
        |> Enum.map_join(" ", &(&1 |> LazyHTML.text() |> String.trim()))

      {name, Enum.map(~w(x y width height), &String.to_integer(attr(rect, &1)))}
    end)
  end

  # Every chip: name => its y.
  defp chips(html) do
    html
    |> doc()
    |> LazyHTML.query("g.alternera-pic-chip")
    |> Map.new(fn g ->
      name = g |> LazyHTML.query("text") |> LazyHTML.text() |> String.trim()
      {name, g |> LazyHTML.query("rect") |> attr("y") |> String.to_integer()}
    end)
  end

  defp paths(html, class) do
    html |> doc() |> LazyHTML.query("path.#{class}") |> Enum.map(&attr(&1, "d"))
  end

  # The brief's example: two senders, a queue in between, one receiver.
  defp queue_picture(extra \\ []) do
    [
      left: [node("crm", "CRM"), node("mdm", "Master data")],
      middle_in: [node("mq", "Message queue")],
      right: [node("erp", "ERP")],
      flows: [
        %{id: "contact", name: "Save contact", from: ["crm"], to: ["erp"]},
        %{id: "customer", name: "Save customer", from: ["mdm"], to: ["erp"]},
        %{id: "cbatch", name: "Customer batch", from: ["mdm"], to: ["erp"], comes_through: "mq"},
        %{id: "lbatch", name: "Location batch", from: ["mdm"], to: ["erp"], comes_through: "mq"}
      ],
      label: "Queue"
    ] ++ extra
  end

  test "without a middle system the columns keep their old place and size" do
    html =
      draw(
        left: [node("a", "Alpha")],
        right: [node("b", "Beta")],
        flows: [%{id: "f", name: "Flow", from: ["a"], to: ["b"]}],
        label: "Plain"
      )

    assert %{"Alpha" => [30, _, 190, 60], "Beta" => [780, _, 190, 60]} = boxes(html)
    hub = html |> doc() |> LazyHTML.query("rect.alternera-pic-hub")
    assert {attr(hub, "x"), attr(hub, "width")} == {"405", "190"}
    chip = html |> doc() |> LazyHTML.query("g.alternera-pic-chip rect")
    assert {attr(chip, "x"), attr(chip, "width")} == {"425", "150"}
    assert [in_line, _out] = paths(html, "alternera-pic-edge")
    assert in_line =~ ~r/^M220 \d+ C310/
  end

  test "a middle system gets its own column, spanning its flows" do
    html = draw(queue_picture())
    boxes = boxes(html)
    chips = chips(html)

    assert %{"CRM" => [20, _, 160, 60], "ERP" => [800, _, 170, 60]} = boxes
    assert ["Message queue" | _] = Enum.filter(Map.keys(boxes), &(&1 == "Message queue"))
    [mq_x, mq_y, mq_w, mq_h] = boxes["Message queue"]
    assert {mq_x, mq_w} == {270, 150}

    # The two batches sit next to each other and the box covers both.
    batch_ys = [chips["Customer batch"], chips["Location batch"]]
    assert abs(Enum.at(batch_ys, 0) - Enum.at(batch_ys, 1)) < 120
    assert Enum.all?(batch_ys, &(&1 >= mq_y and &1 + 32 <= mq_y + mq_h))

    # The straight lines run at their chip's height across the middle
    # column, and that height is outside the box.
    for name <- ["Save contact", "Save customer"] do
      cy = chips[name] + 16
      assert cy < mq_y or cy > mq_y + mq_h
    end
  end

  test "only the flows that come through the box pass it, the sender's line once" do
    html = draw(queue_picture())
    edges = paths(html, "alternera-pic-edge")
    [_mq_x, mq_y, _w, mq_h] = boxes(html)["Message queue"]
    box_cy = mq_y + div(mq_h, 2)

    # Master data into the box: one line for both batches.
    into_box = Enum.filter(edges, &String.ends_with?(&1, "260 #{box_cy}"))
    assert [_one] = into_box
    assert hd(into_box) =~ ~r/^M180 /

    # From the box to each batch: a straight line from its right edge.
    out_of_box = Enum.filter(edges, &String.starts_with?(&1, "M420 "))
    assert length(out_of_box) == 2

    # The two direct flows: from a sender, past the middle column, into the
    # chip, never ending in the box (the line stops short of the chip, for
    # its arrow).
    direct = Enum.filter(edges, &(&1 =~ ~r/^M180 .* L460 /))
    assert length(direct) == 2

    # An arrow points into the box, as into a receiver.
    assert Enum.any?(paths(html, "alternera-pic-arrow"), &String.starts_with?(&1, "M260 "))
  end

  test "a middle column no flow passes is not drawn, and the layout stays the old one" do
    html =
      draw(
        left: [node("crm", "CRM")],
        middle_in: [node("mq", "Message queue")],
        middle_out: [node("mq", "Message queue")],
        right: [node("erp", "ERP")],
        flows: [%{id: "f", name: "Save contact", from: ["crm"], to: ["erp"]}],
        label: "Idle"
      )

    refute Map.has_key?(boxes(html), "Message queue")
    assert %{"CRM" => [30, _, 190, 60], "ERP" => [780, _, 190, 60]} = boxes(html)
  end

  # Reports that start in Alternera and go out through the queue to two
  # systems, beside a flow that goes straight.
  defp out_picture(extra \\ []) do
    [
      left: [node("mdm", "Master data")],
      middle_out: [node("mq", "Message queue")],
      right: [node("erp", "ERP"), node("crm", "CRM")],
      flows: [
        %{id: "save", name: "Save customer", from: ["mdm"], to: ["erp"]},
        %{
          id: "creport",
          name: "Customer report",
          from: [],
          to: ["crm", "erp"],
          goes_through: "mq"
        },
        %{id: "lreport", name: "Location report", from: [], to: ["crm"], goes_through: "mq"}
      ],
      label: "Out"
    ] ++ extra
  end

  test "a middle system on the way out gets a column right of Alternera" do
    html = draw(out_picture())
    boxes = boxes(html)
    chips = chips(html)

    assert %{"Master data" => [30, _, 170, 60], "ERP" => [820, _, 160, 60]} = boxes
    [mq_x, mq_y, mq_w, mq_h] = boxes["Message queue"]
    assert {mq_x, mq_w} == {580, 150}
    hub = html |> doc() |> LazyHTML.query("rect.alternera-pic-hub")
    assert attr(hub, "x") == "360"

    for name <- ["Customer report", "Location report"],
        do: assert(chips[name] >= mq_y and chips[name] + 32 <= mq_y + mq_h)

    cy = chips["Save customer"] + 16
    assert cy < mq_y or cy > mq_y + mq_h

    edges = paths(html, "alternera-pic-edge")
    # Each report into the box, straight; the box on to each receiver once.
    assert length(Enum.filter(edges, &(&1 =~ ~r/^M530 \d+ L570 \d+$/))) == 2
    assert length(Enum.filter(edges, &String.starts_with?(&1, "M730 "))) == 2
    # The straight flow runs past the column and turns after it.
    assert [straight] = Enum.filter(edges, &(&1 =~ ~r/^M530 \d+ L740 /))
    assert straight =~ "L740 #{cy} "
    # Nothing comes into the reports: they start in Alternera.
    assert length(Enum.filter(edges, &String.starts_with?(&1, "M200 "))) == 1
  end

  test "a system on both sides is drawn in each middle column, and no line runs back" do
    html =
      draw(
        left: [node("mdm", "Master data")],
        middle_in: [node("mq", "Message queue")],
        middle_out: [node("mq", "Message queue")],
        right: [node("crm", "CRM"), node("erp", "ERP")],
        flows: [
          %{id: "batch", name: "Customer batch", from: ["mdm"], to: ["erp"], comes_through: "mq"},
          %{id: "contact", name: "Save contact", from: ["mdm"], to: ["erp"]},
          %{id: "report", name: "Customer report", from: [], to: ["crm"], goes_through: "mq"}
        ],
        label: "Both"
      )

    mq_boxes =
      html
      |> doc()
      |> LazyHTML.query("g.alternera-pic-node")
      |> Enum.filter(&(LazyHTML.text(&1) =~ "Message q"))
      |> Enum.map(&(&1 |> LazyHTML.query("rect.box") |> attr("x")))

    assert Enum.sort(mq_boxes) == ["230", "610"]
    hub = html |> doc() |> LazyHTML.query("rect.alternera-pic-hub")
    assert attr(hub, "x") == "390"

    # Every line goes left to right: each path's x never decreases.
    for d <- paths(html, "alternera-pic-edge") do
      xs = Regex.scan(~r/[MLC ,](\d+) \d+/, d) |> Enum.map(fn [_, x] -> String.to_integer(x) end)
      assert xs == Enum.sort(xs), d
    end
  end

  test "selecting the box on the way out lights its flows and receivers" do
    html = draw(out_picture(select_event: "select", selected: "mq"))

    dim =
      html
      |> doc()
      |> LazyHTML.query("g.alternera-pic-chip")
      |> Map.new(fn g ->
        {g |> LazyHTML.query("text") |> LazyHTML.text() |> String.trim(),
         LazyHTML.attribute(g, "data-dim") != []}
      end)

    assert dim == %{
             "Customer report" => false,
             "Location report" => false,
             "Save customer" => true
           }
  end

  test "a name too long for its box breaks at a word, and is cut only past two lines" do
    html =
      draw(
        left: [node("crm", "CRM"), node("long", "Customer records and contracts archive")],
        middle_in: [node("mq", "Message queue")],
        right: [node("erp", "ERP")],
        flows: [%{id: "f", name: "Save contact", from: ["crm"], to: ["erp"], comes_through: "mq"}],
        label: "Long names"
      )

    lines =
      html
      |> doc()
      |> LazyHTML.query("g.alternera-pic-node")
      |> Map.new(fn g ->
        {g |> LazyHTML.query("title") |> LazyHTML.text(),
         g
         |> LazyHTML.query("text.alternera-pic-name")
         |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))}
      end)

    # The in column's boxes are 130 wide and the left ones 160: 8 and 12
    # characters a line.
    assert lines["Message queue"] == ["Message", "queue"]
    assert lines["Customer records and contracts archive"] == ["Customer", "records and…"]
    # A name that fits keeps one line and no title.
    assert lines[""] == ["ERP"] or lines[""] == ["CRM"]
  end

  test "a comes_through that names no middle system is drawn straight to Alternera" do
    html =
      draw(
        left: [node("crm", "CRM")],
        right: [node("erp", "ERP")],
        flows: [
          %{id: "f", name: "Save contact", from: ["crm"], to: ["erp"], comes_through: "gone"}
        ],
        label: "No middle"
      )

    assert %{"CRM" => [30, _, 190, 60]} = boxes(html)
    assert [in_line, _out] = paths(html, "alternera-pic-edge")
    assert in_line =~ ~r/^M220 /
  end

  test "selecting the middle system lights its flows and their ends, and dims the rest" do
    html = draw(queue_picture(select_event: "select", selected: "mq"))
    nodes = html |> doc() |> LazyHTML.query("g.alternera-pic-node")

    dim =
      Map.new(nodes, fn g ->
        name =
          g
          |> LazyHTML.query("text.alternera-pic-name")
          |> Enum.map_join(" ", &(&1 |> LazyHTML.text() |> String.trim()))

        {name, LazyHTML.attribute(g, "data-dim") != []}
      end)

    assert dim == %{
             "CRM" => true,
             "Master data" => false,
             "Message queue" => false,
             "ERP" => false
           }

    chip_dim =
      html
      |> doc()
      |> LazyHTML.query("g.alternera-pic-chip")
      |> Map.new(fn g ->
        {g |> LazyHTML.query("text") |> LazyHTML.text() |> String.trim(),
         LazyHTML.attribute(g, "data-dim") != []}
      end)

    assert chip_dim["Customer batch"] == false
    assert chip_dim["Save contact"] == true
    assert chip_dim["Save customer"] == true
  end

  test "selecting a sender lights the box its flows pass through" do
    html = draw(queue_picture(select_event: "select", selected: "mdm"))

    lit_edges =
      html
      |> doc()
      |> LazyHTML.query("path.alternera-pic-edge")
      |> Enum.reject(&(LazyHTML.attribute(&1, "data-dim") != []))
      |> Enum.map(&attr(&1, "d"))

    assert Enum.any?(lit_edges, &String.starts_with?(&1, "M420 "))
    assert Enum.any?(lit_edges, &(&1 =~ ~r/260 \d+$/))

    mq =
      html
      |> doc()
      |> LazyHTML.query("g.alternera-pic-node")
      |> Enum.find(&(LazyHTML.text(&1) =~ "Message queue"))

    assert LazyHTML.attribute(mq, "data-dim") == []
  end

  test "Mermaid draws flows through their middle systems, each system's line once" do
    text =
      Picture.mermaid(
        [{"crm", "CRM"}, {"mq", "Message queue"}, {"erp", "ERP"}],
        [
          %{
            id: "a",
            name: "Customer batch",
            planned: true,
            from: ["crm"],
            to: ["erp"],
            comes_through: "mq"
          },
          %{
            id: "b",
            name: "Location batch",
            planned: true,
            from: ["crm"],
            to: ["erp"],
            comes_through: "mq"
          },
          %{id: "c", name: "Save contact", from: ["crm"], to: ["erp"]},
          %{id: "d", name: "Report", planned: true, from: [], to: ["crm"], goes_through: "mq"}
        ]
      )

    lines = String.split(text, "\n")
    assert Enum.count(lines, &(&1 == "  s1 -.-> s2")) == 1
    assert "  s2 -.-> f1" in lines
    assert "  s2 -.-> f2" in lines
    assert "  s1 --> f3" in lines
    refute "  s1 -.-> f1" in lines
    assert "  f4 -.-> s2" in lines
    assert "  s2 -.-> s1" in lines
    refute "  f4 -.-> s1" in lines
  end
end
