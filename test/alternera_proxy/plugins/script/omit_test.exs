defmodule AlterneraProxy.Plugins.Script.OmitTest do
  @moduledoc """
  `Script.Omit`: nulls left out of objects (`objects`), arrays (`arrays`)
  or both (`all`), and empty objects and arrays after them
  (`omit_empty`), innermost first; the value itself is never dropped, and
  `prune_frame/3` keeps the objects on the way to a stream's array.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Plugins.JsonPath
  alias AlterneraProxy.Plugins.Script.Omit

  defp pruned(json, nulls, empty \\ nil) do
    {:ok, omit} = Omit.parse(nulls, empty)
    {:ok, value} = JsonPath.decode(json)
    value |> Omit.prune(omit) |> Jason.encode!()
  end

  @status ~s({"status":"UP","error":{"type":null,"message":null},"list":[1,null,{}],"none":[]})

  test "none, or nothing given, leaves the value as it is" do
    assert pruned(@status, "none") ==
             Jason.encode!(Jason.decode!(@status, objects: :ordered_objects))

    assert pruned(@status, nil, false) == pruned(@status, "none")
  end

  test "objects, arrays and all" do
    assert pruned(@status, "objects") ==
             ~s({"status":"UP","error":{},"list":[1,null,{}],"none":[]})

    assert pruned(@status, "arrays") ==
             ~s({"status":"UP","error":{"type":null,"message":null},"list":[1,{}],"none":[]})

    assert pruned(@status, "all") == ~s({"status":"UP","error":{},"list":[1,{}],"none":[]})
  end

  test "omit_empty drops what is left empty, innermost first, and what was empty" do
    assert pruned(@status, "objects", true) == ~s({"status":"UP","list":[1,null]})
    assert pruned(@status, "all", true) == ~s({"status":"UP","list":[1]})
    assert pruned(~s({"a":{"b":{"c":null}}}), "objects", true) == "{}"
  end

  test "unknown values are refused" do
    assert {:error, message} = Omit.parse("everything", nil)
    assert message =~ ~s("none", "objects", "arrays" or "all")
    assert {:error, _message} = Omit.parse(nil, "yes")
  end

  test "prune_frame keeps the objects on the way to the array" do
    {:ok, omit} = Omit.parse("objects", true)
    {:ok, value} = JsonPath.decode(~s({"x":null,"data":{"n":null}}))

    assert value |> Omit.prune_frame(["data", "items"], omit) |> Jason.encode!() ==
             ~s({"data":{}})
  end

  test "prune_frame keeps the path's key whatever it holds" do
    {:ok, omit} = Omit.parse("objects", true)
    {:ok, value} = JsonPath.decode(~s({"x":null,"data":null}))

    assert value |> Omit.prune_frame(["data", "items"], omit) |> Jason.encode!() ==
             ~s({"data":null})
  end

  test "drop_element? looks at the value itself, not inside it" do
    {:ok, omit} = Omit.parse("arrays", true)
    assert Omit.drop_element?(nil, omit)
    assert Omit.drop_element?([], omit)
    refute Omit.drop_element?([nil], omit)
    refute Omit.drop_element?(nil, Omit.none())
  end
end
