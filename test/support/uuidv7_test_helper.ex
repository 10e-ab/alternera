defmodule AlterneraProxy.UUIDv7TestHelper do
  @moduledoc """
  Generates UUIDv7 IDs from timestamps for use in tests.

  In production, IDs are generated at insert time via `Uniq.UUID.uuid7()` or
  the PG18 `DEFAULT uuidv7()`. In tests, we sometimes need IDs that encode a
  specific timestamp (e.g. to test partition routing or timeline bucketing).
  """

  @doc """
  Generates a UUIDv7 string encoding the given DateTime.

  The timestamp occupies the first 48 bits (millisecond precision).
  Random bits are filled with `:crypto.strong_rand_bytes/1` to avoid collisions.
  """
  @spec uuid7_from_datetime(DateTime.t()) :: String.t()
  def uuid7_from_datetime(%DateTime{} = dt) do
    ms = DateTime.to_unix(dt, :millisecond)
    <<rand_a::12, _::6, rand_b::62>> = :crypto.strong_rand_bytes(10)
    raw = <<ms::big-48, 7::4, rand_a::12, 2::2, rand_b::62>>
    {:ok, uuid} = Ecto.UUID.load(raw)
    uuid
  end
end
