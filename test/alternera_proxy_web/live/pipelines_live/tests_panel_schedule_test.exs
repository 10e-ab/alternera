defmodule AlterneraProxyWeb.PipelinesLive.TestsPanelScheduleTest do
  @moduledoc """
  The pipeline editor's Tests panel schedule (`TestsPanel.panel/1`): with
  no tests there is nothing to schedule, so Set schedule is off; a schedule
  already set stays editable.
  """
  use ExUnit.Case, async: true

  import Phoenix.Component, only: [sigil_H: 2]
  import Phoenix.LiveViewTest, only: [rendered_to_string: 1]

  alias AlterneraProxyWeb.PipelinesLive.TestsPanel

  defp panel(tests, schedule \\ nil) do
    assigns = %{tests: tests, schedule: schedule}

    ~H"""
    <TestsPanel.panel
      tests={@tests}
      results={%{}}
      schedule={@schedule}
      schedule_licensed={true}
      can_write={true}
      target={nil}
    />
    """
    |> rendered_to_string()
    |> LazyHTML.from_fragment()
  end

  defp edit_button(html), do: LazyHTML.query(html, "#pipeline-tests-schedule-edit")

  defp disabled?(button), do: LazyHTML.attribute(button, "disabled") != []

  test "with no tests Set schedule is off, and says why" do
    button = edit_button(panel([]))

    assert disabled?(button)

    assert LazyHTML.attribute(button, "title") == [
             "Add a test first: a schedule runs the pipeline's tests"
           ]
  end

  test "a schedule already set stays editable with no tests" do
    schedule = %{cron_schedule: "0 6 * * *", enabled: true, next_run_at: nil, last_run_at: nil}
    button = edit_button(panel([], schedule))

    refute disabled?(button)
    assert LazyHTML.text(button) =~ "Edit schedule"
  end

  test "while the tests are loading Set schedule is not off" do
    refute disabled?(edit_button(panel(nil)))
  end
end
