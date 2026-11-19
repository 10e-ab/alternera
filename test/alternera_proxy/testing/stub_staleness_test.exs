defmodule AlterneraProxy.Testing.StubStalenessTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Testing.StubStaleness

  test "keys that land on one answer keep the header names of both" do
    owner_id = Ecto.UUID.generate()

    setting = %{
      "compare" => "structure",
      "headers" => %{
        "owner/fetch" => ["etag"],
        "#{owner_id}/fetch" => ["ETag", "x-version"],
        "upstream" => ["date"]
      }
    }

    assert %{"headers" => headers} = StubStaleness.stored(setting, owner_id)

    assert Enum.sort(headers["#{owner_id}/fetch"]) == ["etag", "x-version"]
    assert headers["upstream"] == ["date"]
    refute Map.has_key?(headers, "owner/fetch")
  end
end
