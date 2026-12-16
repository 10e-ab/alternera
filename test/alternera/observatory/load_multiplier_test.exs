defmodule Alternera.Observatory.LoadMultiplierTest do
  use ExUnit.Case, async: true

  alias Alternera.Observatory.LoadMultiplier

  test "a plain number in range passes, as given" do
    assert {:ok, "1"} = LoadMultiplier.parse("1")
    assert {:ok, "0.5"} = LoadMultiplier.parse(" 0.5 ")
    assert {:ok, "100"} = LoadMultiplier.parse("100")
    assert {:ok, "2"} = LoadMultiplier.parse(2)
  end

  test "anything the script would split or read as more is refused" do
    for bad <- [
          "1 --label ../x",
          "1\t--replicates 50",
          "100.5",
          "1000",
          "0",
          "0.05",
          "-1",
          "1e2",
          "*",
          "",
          nil,
          %{}
        ] do
      assert LoadMultiplier.parse(bad) == :error, "accepted #{inspect(bad)}"
    end
  end
end
