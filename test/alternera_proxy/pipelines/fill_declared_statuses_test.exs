defmodule AlterneraProxy.Pipelines.FillDeclaredStatusesTest do
  @moduledoc """
  The statuses a step's plugin declares for its error types
  (`Runner.Fill.declared_statuses/2`) follow the settings it runs with: a
  field a Configuration step fills in counts, as the prepared ones do
  when nothing fills it.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Runner.Fill

  defmodule Missing do
    @moduledoc false
    def __plugin__, do: %{id: "missing_test"}
    def raises(%{"on_miss" => "fail"}), do: [{"miss", 504}]
    def raises(_settings), do: []
  end

  defmodule Broken do
    @moduledoc false
    def __plugin__, do: %{id: "broken_test"}
    def raises(%{"on_miss" => "fail"}), do: raise("boom")
    def raises(_settings), do: []
  end

  @step %{
    module: Missing,
    fill: %{settings: %{"key" => "k"}, keys: ["on_miss"], required: []},
    declared_statuses: %{}
  }

  test "a filled field the declaration depends on counts" do
    directives = %{plugin_settings: %{"missing_test" => %{"on_miss" => "fail"}}}
    assert Fill.declared_statuses(@step, directives) == %{"miss" => [504]}
  end

  test "with nothing filled, the prepared statuses" do
    step = %{@step | declared_statuses: %{"other" => [429]}}
    assert Fill.declared_statuses(step, %{}) == %{"other" => [429]}
    assert Fill.declared_statuses(%{declared_statuses: %{"x" => [503]}}, %{}) == %{"x" => [503]}
  end

  @tag :capture_log
  test "a raises/1 that fails on the filled settings declares none" do
    step = %{@step | module: Broken}
    directives = %{plugin_settings: %{"broken_test" => %{"on_miss" => "fail"}}}
    assert Fill.declared_statuses(step, directives) == %{}
  end
end
