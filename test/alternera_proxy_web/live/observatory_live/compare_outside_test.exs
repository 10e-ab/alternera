defmodule AlterneraProxyWeb.ObservatoryLive.CompareOutsideTest do
  @moduledoc """
  The compare view warns when two load runs differ in work outside the
  BEAM, which their reductions leave out, and only notes it when both did
  some (`Compare.outside_warning/2`).
  """
  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.ObservatoryLive.Compare

  defp metrics(us) do
    %{
      {"node_reductions_per_request", 3} => %{value: 9_000},
      {"node_outside_us_per_request", 3} => %{value: us}
    }
  end

  @none %{{"node_reductions_per_request", 3} => %{value: 9_000}}

  test "neither run did any: nothing to say" do
    assert Compare.outside_warning(metrics(0), @none) == nil
    assert Compare.outside_warning(@none, @none) == nil
  end

  test "one run did some and the other none: a warning naming each" do
    assert {:differ, text} = Compare.outside_warning(metrics(0), metrics(420))
    assert text =~ "Run B did work outside the BEAM"
    assert text =~ "Run A did none"

    assert {:differ, text} = Compare.outside_warning(metrics(420), @none)
    assert text =~ "Run B was recorded before this was measured"
  end

  test "both did some: a note" do
    assert {:both, text} = Compare.outside_warning(metrics(300), metrics(420))
    assert text =~ "Both runs did work outside the BEAM"
  end
end
