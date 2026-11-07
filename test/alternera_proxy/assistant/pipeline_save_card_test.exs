defmodule AlterneraProxy.Assistant.PipelineSaveCardTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Assistant.PipelineSaveCard

  describe "hunks/2" do
    test "the same text has none" do
      assert PipelineSaveCard.hunks("a\nb\n", "a\nb") == []
    end

    test "a changed line comes with the unchanged line before it" do
      assert PipelineSaveCard.hunks("a\nb\nc", "a\nB\nc") == [
               %{"old_string" => "a\nb", "new_string" => "a\nB"}
             ]
    end

    test "an added line says where; separate changes are separate hunks" do
      assert PipelineSaveCard.hunks("a\nb\nc\nd", "x\na\nb\nadded\nc\nd") == [
               %{"old_string" => "", "new_string" => "x"},
               %{"old_string" => "b", "new_string" => "b\nadded"}
             ]
    end

    test "many changes are cut, the last saying how many more" do
      old = Enum.map_join(1..40, "\n", &"line #{&1}")

      new =
        Enum.map_join(1..40, "\n", &if(rem(&1, 2) == 0, do: "changed #{&1}", else: "line #{&1}"))

      hunks = PipelineSaveCard.hunks(old, new)
      assert length(hunks) == 13
      assert List.last(hunks)["old_string"] =~ "8 more changes"
    end
  end

  test "a new pipeline shows its whole text" do
    assert {"Create a pipeline", nil, %{content: "name: X\n"}} =
             PipelineSaveCard.details("tenant", %{"text" => "name: X\n"})
  end

  test "a save with tests names them, and not a request header's name" do
    tests = """
    - name: sends X-Env
      request:
        url: http://a.example/
        headers:
          - name: accept
            value: "*/*"
      expectations:
        assertions:
          - {type: status_code, operator: equals, value: 200}
    - expectations: {assertions: []}
      name: keeps the body
    """

    assert {"Create a pipeline", line, _content} =
             PipelineSaveCard.details("tenant", %{"text" => "name: X\n", "tests" => tests})

    assert line ==
             "Saved only if these tests pass, with the stored ones: sends X-Env, keeps the body"
  end
end
