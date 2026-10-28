defmodule AlterneraProxy.Search.SavedSearchResponseTimeMigrationTest do
  @moduledoc """
  The advanced response-time field is labelled milliseconds and now converts
  them, but saved searches were stored against the old behaviour, which
  compared the number as microseconds. The migration divides each stored value
  by 1000 so a saved search keeps exactly the threshold it had.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Repo.Migrations.ConvertSavedSearchResponseTimeToMs, as: Migration

  # `mix test` migrates in this VM first, so a pending migration is already in
  # memory; requiring it again would redefine the module and warn.
  unless Code.ensure_loaded?(Migration) do
    Code.require_file(
      "priv/repo/migrations/20260916090000_convert_saved_search_response_time_to_ms.exs"
    )
  end

  defp condition(field, value), do: %{"field" => field, "operator" => "gt", "value" => value}

  test "a stored microsecond threshold becomes the same threshold in milliseconds" do
    structure = %{
      "combinator" => "and",
      "conditions" => [condition("response_time_us", "500000")]
    }

    assert %{"conditions" => [%{"value" => "500"}]} = Migration.convert_structure(structure, :up)
  end

  test "keeps a fraction exact, and keeps a number a number" do
    structure = %{
      "conditions" => [
        condition("response_time_us", "1500"),
        condition("response_time_us", 1234)
      ]
    }

    assert %{"conditions" => [%{"value" => "1.5"}, %{"value" => 1.234}]} =
             Migration.convert_structure(structure, :up)
  end

  test "reaches conditions inside nested groups and leaves other fields alone" do
    structure = %{
      "conditions" => [condition("status_code", "500")],
      "groups" => [
        %{
          "combinator" => "or",
          "conditions" => [condition("response_time_us", "2000")],
          "groups" => [%{"conditions" => [condition("response_time_us", "3000")]}]
        }
      ]
    }

    converted = Migration.convert_structure(structure, :up)

    assert %{"conditions" => [%{"field" => "status_code", "value" => "500"}]} = converted
    assert [%{"conditions" => [%{"value" => "2"}], "groups" => [inner]}] = converted["groups"]
    assert %{"conditions" => [%{"value" => "3"}]} = inner
  end

  test "an unparseable value is left for the builder to refuse" do
    structure = %{"conditions" => [condition("response_time_us", "fast")]}
    assert Migration.convert_structure(structure, :up) == structure
  end

  test "adds no keys a structure did not have" do
    structure = %{"combinator" => "and"}
    assert Migration.convert_structure(structure, :up) == structure
  end

  test "down undoes up" do
    structure = %{"conditions" => [condition("response_time_us", "1500")]}

    assert structure
           |> Migration.convert_structure(:up)
           |> Migration.convert_structure(:down) == structure
  end
end
