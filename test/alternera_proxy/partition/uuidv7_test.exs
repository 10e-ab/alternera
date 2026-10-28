defmodule AlterneraProxy.Partition.UUIDv7Test do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Partition.UUIDv7

  describe "to_datetime/1" do
    test "reads the time of a UUIDv7" do
      assert UUIDv7.to_datetime("019cf917-9c00-7000-8000-000000000000") ==
               {:ok, ~U[2026-03-17 00:00:00.000Z]}
    end

    test "refuses a UUID whose first bits are past what a DateTime takes" do
      assert UUIDv7.to_datetime("f34c9a5e-2b1d-4c3a-9e8f-1a2b3c4d5e6f") ==
               {:error, :invalid_uuid}
    end

    test "refuses a string that is not a UUID" do
      assert UUIDv7.to_datetime("not-a-uuid") == {:error, :invalid_uuid}
    end
  end
end
