defmodule AlterneraWeb.Components.ItemLinkTest do
  use ExUnit.Case, async: true

  import AlterneraWeb.Components.ItemLink
  import Phoenix.Component
  import Phoenix.LiveViewTest

  alias AlterneraWeb.Workbench

  @a "0195f1f0-0000-7000-8000-00000000000a"
  @b "0195f1f0-0000-7000-8000-00000000000b"

  # Every key that has an address, with the address.
  @addresses %{
    "exchange:#{@a}" => "/exchanges/#{@a}",
    "trace:#{@a}" => "/exchanges/#{@a}/trace",
    "pipeline-executions:#{@a}" => "/exchanges/#{@a}/pipelines",
    "flow-compare:#{@a}" => "/exchanges/#{@a}/compare",
    "flow-compare:#{@a}:#{@b}" => "/exchanges/#{@a}/compare?pipeline=#{@b}",
    "flow-compare-many:#{@b}:#{@a}" => "/exchanges/#{@a}/compare-many?pipeline=#{@b}",
    "test-execution:#{@a}" => "/tests/executions/#{@a}",
    "release-compare:live..#{@a}" => "/pipelines/releases/compare?from=live&to=#{@a}",
    "schema-history:#{@a}:#{@b}" => "/pipelines/schemas/#{@b}/history?tenant_id=#{@a}",
    "api-definition-history:#{@a}:#{@b}" => "/pipelines/apis/#{@b}/history?tenant_id=#{@a}",
    "api-docs:#{@a}:#{@b}" => "/pipelines/apis/#{@b}/docs?tenant_id=#{@a}",
    "pipeline-flow:#{@a}" => "/pipelines/#{@a}/flow",
    "pipeline-flow:#{@a}?exchange=#{@b}&pipeline_tab=executions" =>
      "/pipelines/#{@a}/flow?exchange=#{@b}&pipeline_tab=executions",
    "pipeline-flow:#{@a}?compare=2,3" => "/pipelines/#{@a}/flow?pipeline_tab=history",
    "pipeline-flow:new" => "/pipelines/new/flow",
    "pipeline-flow:new?from_exchange=#{@a}" => "/pipelines/new/flow?from_exchange=#{@a}",
    "test:#{@a}" => "/tests/#{@a}/edit",
    "test:#{@a}?run=#{@b}" => "/tests/#{@a}/edit?test_run=#{@b}",
    "test:new?type=mock" => "/tests/new?type=mock",
    "client:#{@a}:#{@b}" => "/clients/#{@b}?tenant_id=#{@a}",
    "client:#{@a}:new" => "/clients/new?tenant_id=#{@a}",
    "reverse-site:#{@a}:new" => "/reverse-sites/new?tenant_id=#{@a}",
    "pipeline-trigger:#{@a}:#{@b}" => "/pipelines/triggers/#{@b}?tenant_id=#{@a}",
    "pipeline-trigger:#{@a}:new-schedule" =>
      "/pipelines/triggers/new?kind=schedule&tenant_id=#{@a}",
    "pipeline-trigger:#{@a}:new-schedule:#{@b}" =>
      "/pipelines/triggers/new?kind=schedule&pipeline=#{@b}&tenant_id=#{@a}",
    "schema:#{@a}:#{@b}" => "/pipelines/schemas/#{@b}?tenant_id=#{@a}",
    "schema:#{@a}:new" => "/pipelines/schemas/new?tenant_id=#{@a}",
    "schema:#{@a}:new:orders%2Fv1" =>
      "/pipelines/schemas/new?namespace=orders%2Fv1&tenant_id=#{@a}",
    "example:#{@a}:#{@b}" => "/pipelines/examples/#{@b}?tenant_id=#{@a}",
    "example:#{@a}:new:#{@b}:GET+%2Forders" =>
      "/pipelines/examples/new?definition=#{@b}&operation=GET+%2Forders&tenant_id=#{@a}",
    "api-definition:#{@a}:#{@b}" => "/pipelines/apis/#{@b}?tenant_id=#{@a}",
    "pipeline-test:#{@a}" => "/pipelines/tests/#{@a}",
    "pipeline-test:new?pipeline=#{@a}" => "/pipelines/tests/new?pipeline=#{@a}",
    "replay:#{@a}" => "/replay/#{@a}",
    "replay:#{@a}?pipeline=#{@b}" => "/replay/#{@a}?pipeline=#{@b}",
    "replay:new?pipeline=#{@b}" => "/replay/new?pipeline=#{@b}",
    "replay:saved:#{@a}" => "/replay/saved/#{@a}",
    "search:new?url=orders&from=#{@b}" => "/search?url=orders",
    "resource-ui:#{@a}:finance:rates" => "/resources/items/finance/rates?tenant_id=#{@a}",
    "resource-ui:#{@a}:finance:converter?arg=KG&p_from=G" =>
      "/resources/items/finance/converter?arg=KG&p_from=G&tenant_id=#{@a}"
  }

  # A new one's own tab, which nobody else can open.
  @no_page [
    "pipeline-test:new:#{@a}",
    "test:new:#{@a}",
    "pipeline-flow:new:#{@a}"
  ]

  describe "Workbench.item_path/2" do
    test "gives each kind's address, and a route of the app takes it" do
      for {key, address} <- @addresses do
        assert Workbench.item_path(key) == address

        path = address |> URI.parse() |> Map.fetch!(:path)

        assert %{phoenix_live_view: _view} =
                 Phoenix.Router.route_info(AlterneraWeb.Router, "GET", path, "localhost")
      end
    end

    test "gives none for an item without a page or a key of no item" do
      for key <- @no_page do
        assert {:ok, _item} = Workbench.parse_key(key)
        assert Workbench.item_path(key) == nil
      end

      assert Workbench.item_path("trace:nope") == nil
      assert Workbench.item_path("nope:#{@a}") == nil
    end

    test "every kind is one or the other here" do
      covered = Enum.map(Map.keys(@addresses) ++ @no_page, &(&1 |> String.split(":") |> hd()))
      assert Enum.sort(Workbench.types()) == covered |> Enum.uniq() |> Enum.sort()
    end

    test "names the tenant, unless the key does" do
      assert Workbench.item_path("trace:#{@a}", @b) == "/exchanges/#{@a}/trace?tenant_id=#{@b}"

      assert Workbench.item_path("schema-history:#{@a}:#{@b}", @b) ==
               "/pipelines/schemas/#{@b}/history?tenant_id=#{@a}"
    end
  end

  test "an item with a page is a link to it that the Workbench takes" do
    assigns = %{key: "trace:#{@a}"}

    html =
      rendered_to_string(~H"""
      <.item_link item={@key} id="open" class="alternera-btn" data-no-expand>Trace</.item_link>
      """)

    assert [link] = html |> LazyHTML.from_fragment() |> LazyHTML.query("a#open") |> Enum.to_list()
    assert LazyHTML.attribute(link, "href") == ["/exchanges/#{@a}/trace"]
    assert LazyHTML.attribute(link, "data-phx-link") == ["redirect"]
    assert LazyHTML.attribute(link, "data-workbench-open") == ["trace:#{@a}"]
    assert LazyHTML.attribute(link, "class") == ["alternera-btn"]
    assert LazyHTML.attribute(link, "data-no-expand") != []
  end

  test "with tab? false it is the link alone" do
    assigns = %{key: "trace:#{@a}"}
    html = rendered_to_string(~H|<.item_link item={@key} tab?={false}>Trace</.item_link>|)
    assert html =~ ~s(href="/exchanges/#{@a}/trace")
    refute html =~ "data-workbench-open"
  end

  test "a page's own address takes the place of the item's" do
    assigns = %{path: "/pipelines/new/flow?pipeline_layout=parallel"}

    html =
      rendered_to_string(~H|<.item_link item="pipeline-flow:new" path={@path}>New</.item_link>|)

    link = html |> LazyHTML.from_fragment() |> LazyHTML.query("a")
    assert LazyHTML.attribute(link, "href") == [assigns.path]
    assert LazyHTML.attribute(link, "data-workbench-open") == ["pipeline-flow:new"]
  end

  test "an item without a page is a button, and so is a disabled one" do
    assigns = %{new: "test:new:#{@a}", key: "replay:#{@a}"}

    html = rendered_to_string(~H|<.item_link item={@new}>Test</.item_link>|)
    button = html |> LazyHTML.from_fragment() |> LazyHTML.query("button[type=button]")
    assert LazyHTML.attribute(button, "data-workbench-open") == ["test:new:#{@a}"]

    html = rendered_to_string(~H|<.item_link item={@key} disabled>Replay</.item_link>|)
    button = html |> LazyHTML.from_fragment() |> LazyHTML.query("button[type=button][disabled]")
    assert LazyHTML.attribute(button, "data-workbench-open") == ["replay:#{@a}"]
  end
end
