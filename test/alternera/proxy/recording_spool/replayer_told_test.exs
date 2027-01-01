defmodule Alternera.Proxy.RecordingSpool.ReplayerToldTest do
  use ExUnit.Case, async: true

  alias Alternera.Proxy.RecordingSpool.Replayer

  @counts %{stored: 503, expired: 0, refused: 0}

  test "after an outage the database is back" do
    assert Replayer.told(@counts, true) ==
             "The database is back. 503 records saved to disk during the outage are now in the database."
  end

  test "a database that was only slow or full was never away" do
    assert Replayer.told(%{@counts | stored: 1}, false) ==
             "1 record saved to disk while the database could not take more is now in the database."
  end

  test "what was not stored is said too" do
    assert Replayer.told(%{stored: 2, expired: 3, refused: 1}, true) =~
             "in the database. Not stored: 3 past their retention or of a deleted tenant. " <>
               "Not stored: 1 refused by the database."
  end
end
