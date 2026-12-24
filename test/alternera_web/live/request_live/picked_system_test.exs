defmodule AlterneraWeb.RequestLive.PickedSystemTest do
  @moduledoc """
  The system typed in Add a system's picker
  (`RequestLive.Components.picked_system/2`): one system spelled as typed,
  or else one in another case, is picked; nothing typed, no match and more
  than one match are each refused with a reason.
  """

  use ExUnit.Case, async: true

  import AlterneraWeb.RequestLive.Components, only: [picked_system: 2]

  @free [
    %{id: 1, name: "CRM"},
    %{id: 2, name: "Web shop"},
    %{id: 3, name: "web shop"},
    %{id: 4, name: "ERP"},
    %{id: 5, name: "ERP"},
    %{id: 6, name: "Billing"},
    %{id: 7, name: "billing"}
  ]

  test "nothing typed is refused" do
    message = "Pick a system: type part of its name and choose it."
    assert picked_system(@free, "") == {:error, message}
    assert picked_system(@free, "   ") == {:error, message}
    assert picked_system(@free, nil) == {:error, message}
  end

  test "the one system spelled as typed is picked, its id as text" do
    assert picked_system(@free, "CRM") == {:ok, "1"}
    assert picked_system(@free, "  CRM ") == {:ok, "1"}
  end

  test "the one system of that name in another case is picked" do
    assert picked_system(@free, "crm") == {:ok, "1"}
  end

  test "one spelled as typed wins over others that differ in case" do
    assert picked_system(@free, "Web shop") == {:ok, "2"}
    assert picked_system(@free, "web shop") == {:ok, "3"}
  end

  test "two spelled as typed are refused" do
    assert picked_system(@free, "ERP") == {:error, "More than one system is named ERP."}
  end

  test "several in other cases and none as typed are refused" do
    assert picked_system(@free, "BILLING") ==
             {:error, "More than one system is named BILLING."}

    assert picked_system(@free, "erp") == {:error, "More than one system is named erp."}
  end

  test "a name no free system has is refused" do
    assert picked_system(@free, "Nowhere") ==
             {:error, "No system that can be added is named Nowhere."}

    assert picked_system([], "CRM") == {:error, "No system that can be added is named CRM."}
  end
end
