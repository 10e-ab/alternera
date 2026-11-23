defmodule AlterneraProxy.Plugin.Provisional.ReductionsOutsideTest do
  @moduledoc """
  The work outside the BEAM a step notes beside its reductions: added up,
  its names merged, taken once, and given back to an enclosing step.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Plugin.Provisional.Reductions

  test "nothing noted takes nil" do
    assert Reductions.take_outside() == nil
  end

  test "notes add up, names merge sorted and once, and a take starts again" do
    Reductions.add_outside("WebAssembly", 100)
    Reductions.add_outside("Camel host", 20)
    Reductions.add_outside("WebAssembly", 5)

    assert Reductions.take_outside() == %{us: 125, kinds: ["Camel host", "WebAssembly"]}
    assert Reductions.take_outside() == nil
  end

  test "a negative time counts as none, and another process's note is added" do
    Reductions.add_outside("WebAssembly", -3)
    Reductions.note_outside(%{us: 40, kinds: ["Command host"]})
    Reductions.note_outside(nil)

    assert Reductions.take_outside() == %{us: 40, kinds: ["Command host", "WebAssembly"]}
  end

  test "an enclosing step's notes go back after an inner step took its own" do
    Reductions.add_outside("WebAssembly", 10)
    outer = Reductions.take_outside()

    Reductions.add_outside("Camel host", 7)
    assert Reductions.take_outside() == %{us: 7, kinds: ["Camel host"]}

    Reductions.put_outside(outer)
    assert Reductions.take_outside() == %{us: 10, kinds: ["WebAssembly"]}
  end
end
