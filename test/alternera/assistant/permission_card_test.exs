defmodule Alternera.Assistant.PermissionCardTest do
  @moduledoc "What a card shows of a proxy tool's call, and what allowing it covers."
  use ExUnit.Case, async: true

  alias Alternera.Assistant.PermissionCard

  @save "mcp__alternera__save_pipeline_text"
  @tell "mcp__alternera__raise_alert"

  defp grant(tool, input) do
    {:ok, input} = PermissionCard.call_input(tool, input)
    PermissionCard.grant(tool, nil, {input, nil})
  end

  test "a save of a request's draft allows no save of a pipeline, in either form" do
    draft = %{"request" => "r-1", "text" => "steps: []"}
    assert grant(@save, %{"input" => draft}) == {@save, :request_draft}
    assert grant(@save, %{"input" => Jason.encode!(draft)}) == {@save, :request_draft}
    assert grant(@save, %{"input" => %{"id" => "p-1"}}) == @save
    # The tool reads no `request` beside its input: this saves the pipeline.
    assert grant(@save, %{"request" => "r-1", "input" => %{"id" => "p-1"}}) == @save
  end

  test "a tool allowed call by call is allowed for that record alone" do
    call = &%{"id" => &1, "input" => %{"title" => "Late"}}
    assert grant(@tell, call.("a")) == grant(@tell, call.("a"))
    refute grant(@tell, call.("a")) == grant(@tell, call.("b"))
  end

  test "an argument given twice hides neither" do
    input = %{"id" => "a", "input" => %{"id" => "b"}}
    assert PermissionCard.shown_arguments(input) == input

    assert PermissionCard.shown_arguments(%{"id" => "a", "input" => %{"name" => "n"}}) ==
             %{"id" => "a", "name" => "n"}
  end

  test "another tool's input is left as it is" do
    assert PermissionCard.call_input("Bash", %{"input" => "ls"}) == {:ok, %{"input" => "ls"}}
  end
end
