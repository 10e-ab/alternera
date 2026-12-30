defmodule AlterneraWeb.Filters.AlterneraFilterPanelTest do
  @moduledoc """
  The list pages' shared filter card: what is always on show, what folds
  under More filters, and the chips for what is set there while it is folded.
  """
  use ExUnit.Case, async: true

  import Phoenix.Component
  import Phoenix.LiveViewTest
  import AlterneraWeb.Filters.AlterneraFilterPanel

  defp panel(assigns) do
    assigns =
      Map.merge(
        %{collapsed: true, errors: %{}, paused: false, method: "", host: "", active: 0},
        assigns
      )

    ~H"""
    <.alternera_filter_panel
      id="things"
      collapsed={@collapsed}
      active_filter_count={@active}
      displayed_count={3}
      total_count={9}
      item_type="things"
      paused={@paused}
      pause_event="pause"
      pending_updates={4}
      refresh_event="refresh"
      filter_errors={@errors}
    >
      <input name="q" />
      <:more
        type="select"
        label="Method"
        name="f[method]"
        value={@method}
        options={[{"All", ""}, {"Read", "get"}]}
      />
      <:more label="Host" name="f[host]" value={@host} error={@errors[:host]} />
    </.alternera_filter_panel>
    """
  end

  defp doc(assigns), do: assigns |> panel() |> rendered_to_string() |> LazyHTML.from_fragment()
  defp count(doc, selector), do: doc |> LazyHTML.query(selector) |> Enum.count()
  defp text(doc, selector), do: doc |> LazyHTML.query(selector) |> LazyHTML.text()

  test "folded fields are hidden but stay in the form, so what they hold is still sent" do
    doc = doc(%{host: "shop"})

    assert count(doc, "#things-more.hidden") == 1
    assert count(doc, ~s(form#things #things-more input[name="f[host]"][value="shop"])) == 1
    assert count(doc, ~s(#things-more-toggle[aria-expanded="false"])) == 1
    assert count(doc(%{collapsed: false}), "#things-more.hidden") == 0
  end

  test "a folded field that is set has a chip, with the option's name for a select" do
    doc = doc(%{method: "get"})

    assert text(doc, "#things-chip-method") =~ "Read"
    assert count(doc, "#things-chip-host") == 0

    assert count(doc, ~s(#things-chip-method button[aria-label="Remove the filter Method: Read"])) ==
             1

    # Open, the field itself says it.
    assert count(doc(%{method: "get", collapsed: false}), ".alternera-filter-chip") == 0
  end

  test "an error in a folded field shows on its chip and disables Refresh" do
    doc = doc(%{host: "??", errors: %{host: "Not a host"}})

    assert text(doc, "#things-chip-host") =~ "Not a host"
    assert count(doc, ~s(button[phx-click="refresh"][disabled])) == 1
  end

  test "Clear, Pause and Refresh come in that order; Clear waits for a filter" do
    doc = doc(%{})

    assert doc
           |> LazyHTML.query(".alternera-filter-actions button")
           |> LazyHTML.attribute("phx-click") == ["clear_filters", "pause", "refresh"]

    assert count(doc, ~s(button[phx-click="clear_filters"][disabled])) == 1
    assert count(doc(%{active: 1}), ~s(button[phx-click="clear_filters"][disabled])) == 0
  end

  test "the list line counts the rows, and what waits while paused" do
    assert text(doc(%{}), "#things-line") =~ ~r/Showing 3\s+of 9\s+things/
    refute text(doc(%{}), "#things-line") =~ "4"
    assert text(doc(%{paused: true}), "#things-line") =~ "4"
  end
end
