defmodule AlterneraWeb.Components.DropdownHookContractTest do
  @moduledoc """
  Locks the markup contract that the ActionsDropdown and CollapseLabel hooks
  depend on.

  These controls moved from rendered JS commands to plain attributes driven by
  hooks, which cut the monitor's expanded-row payload by about 6 KB. None of
  that behaviour is reachable from `Phoenix.LiveViewTest`: it runs no
  JavaScript, so the hooks themselves cannot be exercised here. What CAN be
  pinned is the contract between the markup and the hook — and that is where
  both bugs this work produced actually lived:

    * `phx-click-away` was written with `JS.hide`, which hides by setting an
      inline `display: none`. Visibility here is the `hidden` class, and a class
      toggle cannot undo an inline style, so one outside click left the menu
      permanently stuck shut. Asserting the command is `add_class` would have
      caught it.

    * every menu item used to carry a serialised `JS.push |> JS.hide`. Those
      serialise into the attribute, where each `"` becomes `&quot;`. Asserting
      no `phx-click` holds a serialised command keeps the payload win from
      silently regressing.

  A hook that stops finding `[data-actions-trigger]` or `[data-actions-menu]`
  fails silently in the browser, so the selectors are asserted too.

  True behavioural coverage (open/close, Escape, aria-expanded syncing) needs a
  JavaScript test runner, which this project does not have.
  """

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias AlterneraWeb.Components.AlterneraDetailsView
  alias AlterneraWeb.Components.HttpExchangeComponents

  # Read once for the whole module: the cross-file tests below slurp every
  # source file in the project, and three of them want the same map. Not a
  # module attribute — that would freeze lib/ at the moment this test file was
  # last compiled, and stay frozen while lib/ moved on.
  setup_all do
    {:ok, sources: Map.new(Path.wildcard("lib/**/*.{ex,heex}"), &{&1, File.read!(&1)})}
  end

  # A serialised JS command renders as an escaped JSON array. Scoped to
  # phx-click: the wrapper's phx-click-away is deliberately still a command,
  # it is just paid once per menu instead of once per item.
  @serialised_click ~s(phx-click="[[&quot;)

  # The query string carries a value a masked-params list would hide; the
  # markup must not carry it.
  defp exchange do
    %{
      id: "01a096b7-3bc8-7752-b583-ba88cf0963cd",
      url: "https://example.com/v1/thing?token=sekrit-9f8e7d",
      method: "GET",
      status_code: 200
    }
  end

  defp actions_dropdown(attrs \\ %{}) do
    render_component(
      &HttpExchangeComponents.actions_dropdown/1,
      Map.merge(
        %{
          exchange: exchange(),
          id_prefix: "detail",
          target: nil,
          show_ignore_buttons: true,
          show_extract_cert_button: true,
          show_file_storage_buttons: true,
          probes_enabled: true,
          recording_mode: :record_all,
          can_create_test: true
        },
        attrs
      )
    )
  end

  describe "actions dropdown markup contract" do
    test "carries the hook and the selectors it queries for" do
      html = actions_dropdown()

      assert html =~ ~s(phx-hook="ActionsDropdown")
      assert html =~ "data-actions-trigger"
      assert html =~ "data-actions-menu"

      # The hook needs an id to mount at all, and it must be unique per row.
      assert html =~ "actions_dropdown_detail_#{exchange().id}"
    end

    test "dismissal adds the hidden class and never uses JS.hide" do
      html = actions_dropdown()

      assert html =~ "add_class"
      assert html =~ "hidden"

      # JS.hide sets an inline display:none that the class toggle cannot undo,
      # which leaves the menu stuck shut after one outside click.
      refute html =~ ~s(&quot;hide&quot;)
    end

    test "menu items push plain events rather than serialised commands" do
      html = actions_dropdown()

      refute html =~ @serialised_click

      assert html =~ ~s(phx-click="create_mock")
      assert html =~ ~s(phx-value-request_id="#{exchange().id}")
    end

    test "Replay is offered only to whoever may create tests" do
      replay = ~s(data-workbench-open="replay:#{exchange().id}")
      assert actions_dropdown() =~ replay
      refute actions_dropdown(%{can_create_test: false}) =~ replay
    end

    test "the menu is offered to the command palette as an Actions section" do
      html = actions_dropdown()

      # The palette collects buttons and skips invisible ones, and this menu is
      # hidden until clicked — so its commands were never reachable from ⌘K. The
      # palette now makes an exception for [data-actions-menu]; this attribute is
      # what files the commands under Actions rather than under the table's own
      # section, which is what the nearest ancestor would otherwise give.
      assert html =~ ~s(data-palette-section="Actions")
      assert html =~ "data-actions-menu"
    end

    test "the URL goes into the markup without its query string" do
      html = actions_dropdown()

      # The host/domain events read only the host out of the URL and the
      # palette scope is a label, so neither needs the query string — and
      # every row's markup would otherwise carry a masked param's value.
      refute html =~ "sekrit-9f8e7d"
      assert html =~ ~s(phx-value-url="https://example.com/v1/thing")
      assert html =~ ~s(data-palette-scope="https://example.com/v1/thing")
    end

    test "the trigger is announced as a disclosure" do
      html = actions_dropdown()

      assert html =~ ~s(aria-haspopup="true")
      assert html =~ ~s(aria-expanded="false")

      # Not an ARIA menu: there is no roving focus, so claiming the role would
      # promise keyboard behaviour that does not exist.
      refute html =~ ~s(role="menu")
      refute html =~ ~s(role="menuitem")
    end
  end

  describe "detail-group toggle markup contract" do
    defp subsection(opts) do
      render_component(
        &AlterneraDetailsView.details_subsection/1,
        Enum.into(opts, %{
          title: "Request Summary",
          id: "req-summary",
          inner_block: [%{inner_block: fn _, _ -> "body" end, __slot__: :inner_block}]
        })
      )
    end

    test "a grouped server-mode toggle renders a plain event name" do
      html = subsection(toggle_event: "toggle_details_group", group: "request")

      assert html =~ ~s(phx-click="toggle_details_group")
      assert html =~ ~s(phx-value-group="request")
      refute html =~ @serialised_click

      # The hook finds the button and its labels through these.
      assert html =~ ~s(data-details-group-toggle="request")
      assert html =~ ~s(data-collapse-label="Collapse Request Summary")
      assert html =~ ~s(data-expand-label="Expand Request Summary")
      assert html =~ ~s(phx-hook="CollapseLabel")
    end

    test "a grouped toggle renders no aria-expanded, which the hook supplies" do
      html = subsection(toggle_event: "toggle_details_group", group: "request")

      # Inside a stream row this cannot be server-rendered: the row does not
      # re-render when the collapsed set changes, so any value would be wrong
      # from the first toggle onwards.
      refute html =~ "aria-expanded"
    end

    test "an ungrouped server-mode toggle keeps its naming command" do
      html = subsection(toggle_event: "toggle_filters")

      # Its collapsed state is an assign the hook cannot see, so the
      # client-side attribute flip is the only thing that names it.
      assert html =~ @serialised_click
      assert html =~ "toggle_attr"
    end

    test "client mode still toggles content and chevron on the client" do
      html = subsection([])

      assert html =~ @serialised_click
      assert html =~ "toggle_class"
    end
  end

  # The actions menus share one shell (`<.actions_menu>`), but a hand-written
  # copy is easy to reintroduce by copying a neighbouring dropdown.
  # These read the sources because the invariant is cross-file: a component test
  # can only see the one component it renders.
  describe "every actions menu across the codebase" do
    test "declares the hook wherever it marks a menu", %{sources: sources} do
      for {file, body} <- sources, String.contains?(body, "data-actions-menu") do
        assert body =~ ~s(phx-hook="ActionsDropdown"),
               "#{file} marks [data-actions-menu] but never mounts ActionsDropdown, " <>
                 "so nothing will open it"

        assert body =~ "data-actions-trigger",
               "#{file} mounts ActionsDropdown but has no [data-actions-trigger]"

        assert body =~ ~s(data-palette-section="Actions"),
               "#{file} has an actions menu that the command palette would file " <>
                 "under the surrounding section instead of Actions"

        assert body =~ "data-palette-scope",
               "#{file} has an actions menu with no [data-palette-scope]. Every row " <>
                 "renders the same items, so without a scope naming the row the " <>
                 "palette cannot tell two menus apart and would run the wrong one."
      end
    end

    test "never pipes a hide command onto an item", %{sources: sources} do
      offenders =
        for {file, body} <- sources, body =~ ~r/\|>\s*JS\.hide\(to: "#/, do: file

      assert offenders == [],
             "#{inspect(offenders)} pipe JS.hide onto each menu item. That is the " <>
               "shape this work removed: a serialised command per item, re-sent on " <>
               "every expand. Use the ActionsDropdown hook instead."
    end

    test "dismisses with add_class rather than JS.hide", %{sources: sources} do
      offenders =
        for {file, body} <- sources,
            body =~ ~r/phx-click-away=\{JS\.hide\(/,
            do: file

      assert offenders == [],
             "#{inspect(offenders)} dismiss with JS.hide, which sets an inline " <>
               "display:none. Where visibility is the `hidden` class, that cannot be " <>
               "undone by toggling the class and the menu stays stuck shut."
    end
  end
end
