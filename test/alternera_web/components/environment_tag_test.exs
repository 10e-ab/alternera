defmodule AlterneraWeb.Components.EnvironmentTagTest do
  @moduledoc """
  The options of a proxy user's or reverse site's Environment select: the
  environments that run here, and a remote one only while the record
  names it.
  """
  use ExUnit.Case, async: true

  alias AlterneraWeb.Components.EnvironmentTag

  @environments [
    %{id: "qa", name: "QA", location: :local},
    %{id: "prod", name: "Prod", location: :remote},
    %{id: "stage", name: "Stage", location: :local}
  ]

  test "a remote environment is not offered" do
    assert EnvironmentTag.select_options(@environments) == [{"qa", "QA"}, {"stage", "Stage"}]

    assert EnvironmentTag.select_options(@environments, "qa") == [
             {"qa", "QA"},
             {"stage", "Stage"}
           ]
  end

  test "one the record names still shows, marked" do
    assert EnvironmentTag.select_options(@environments, "prod") == [
             {"qa", "QA"},
             {"prod", "Prod (on another installation)"},
             {"stage", "Stage"}
           ]
  end

  test "a trigger's places leave out a remote environment it does not name" do
    assert @environments |> EnvironmentTag.placeable([]) |> Enum.map(& &1.id) == ["qa", "stage"]

    assert @environments |> EnvironmentTag.placeable(["prod"]) |> Enum.map(& &1.id) ==
             ["qa", "prod", "stage"]
  end
end
