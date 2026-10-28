defmodule AlterneraProxyWeb.ProxyMonitor.FilterLabelAssociationTest do
  @moduledoc """
  Every filter control must be reachable from its own label.

  `alternera_filter_text_input` rendered a `<label>` beside an `<input>` with
  no `for` and no `id` linking them. The label sits above the field rather
  than wrapping it, so nothing tied the two together: a screen reader
  announced the field as "edit text" with no name, and a test could not
  address the field by the label the user sees — which is why the filter
  tests on these pages assert on `value=` attributes instead of on rows.

  `alternera_filter_select` already wired `for`/`id`; this pins the same
  contract for the text inputs and for the checkbox group, whose heading
  names a *set* of controls and so carries `aria-labelledby` rather than a
  `for`.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  # Inputs that a label is expected to name. Hidden fields carry no label, and
  # each checkbox is already wrapped by its own <label>.
  @unlabelled_types ~w(hidden checkbox radio submit button)

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "Filter Label Association User",
        current_tenant_id: tenant.id,
        timezone: "UTC"
      })

    {:ok, conn: log_in_user(conn, user)}
  end

  describe "HTTP tab filter panel" do
    test "every input and select is named by a label", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor")
      render_async(view, 5_000)

      assert_labelled(render(view), "#filter-form")
    end

    test "the methods checkbox group is named by its heading", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor")
      render_async(view, 5_000)

      assert has_element?(view, ~s(#filter-form [role="group"][aria-labelledby]))

      assert has_element?(
               view,
               ~s(#filter-form #filter-filters-methods[aria-labelledby="filter-filters-methods-label"])
             )

      assert has_element?(view, ~s(#filter-form #filter-filters-methods-label), "Methods")
    end
  end

  describe "WebSocket sessions tab filter panel" do
    test "every input and select is named by a label", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=websocket")
      render_async(view, 5_000)

      assert_labelled(render(view), "#ws-session-filter-form")
    end
  end

  # Asserts that every labellable control inside `form` has an id, and that
  # some label points at it.
  defp assert_labelled(html, form) do
    doc = LazyHTML.from_fragment(html)

    label_targets =
      doc
      |> LazyHTML.query("#{form} label[for]")
      |> LazyHTML.attribute("for")
      |> MapSet.new()

    controls =
      doc
      |> LazyHTML.query("#{form} input, #{form} select, #{form} textarea")
      |> Enum.reject(fn control -> attr(control, "type") in @unlabelled_types end)

    assert controls != [], "no labellable controls found in #{form}"

    unnamed =
      for control <- controls,
          id = attr(control, "id"),
          is_nil(id) or not MapSet.member?(label_targets, id) do
        "  #{attr(control, "name") || "(no name)"} id=#{inspect(id)}"
      end

    assert unnamed == [],
           """
           #{form} has controls no label points at:

           #{Enum.join(unnamed, "\n")}
           label[for] targets present: #{inspect(Enum.sort(label_targets))}
           """
  end

  defp attr(node, name), do: node |> LazyHTML.attribute(name) |> List.first()
end
