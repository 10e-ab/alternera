defmodule Alternera.Partition.UUIDv7 do
  @moduledoc """
  Helpers for converting timestamps to UUIDv7 bounds.

  UUIDv7 encodes a millisecond timestamp in the first 48 bits.
  These functions produce deterministic UUID strings (random bits zeroed
  for lower bounds, maxed for upper bounds) suitable for partition bounds
  and query filters.

  This module does NOT use `Uniq.UUID` because it serves a different purpose:
  `Uniq.UUID.uuid7()` generates unique IDs with random bits for production use,
  while this module produces deterministic bounds for range comparisons where
  the random bits must be controlled (zeroed or maxed) to define exact boundaries.
  """

  @doc """
  Converts a DateTime to a UUIDv7 lower bound string.

  The result is a UUID with the timestamp encoded in the first 48 bits,
  version 7 marker, variant 2, and all random bits zeroed.

  ## Examples

      iex> UUIDv7.from_datetime(~U[2026-03-17 00:00:00Z])
      "019cf917-9c00-7000-8000-000000000000"
  """
  @spec from_datetime(DateTime.t()) :: String.t()
  def from_datetime(%DateTime{} = dt) do
    ms = DateTime.to_unix(dt, :millisecond)
    encode_ms(ms)
  end

  @doc """
  Converts a NaiveDateTime to a UUIDv7 lower bound string (assumes UTC).
  """
  @spec from_naive(NaiveDateTime.t()) :: String.t()
  def from_naive(%NaiveDateTime{} = ndt) do
    {:ok, dt} = DateTime.from_naive(ndt, "Etc/UTC")
    from_datetime(dt)
  end

  @doc """
  Converts a Date to a UUIDv7 lower bound string (midnight UTC).
  """
  @spec from_date(Date.t()) :: String.t()
  def from_date(%Date{} = date) do
    {:ok, ndt} = NaiveDateTime.new(date, ~T[00:00:00])
    from_naive(ndt)
  end

  @doc """
  The current instant on the clock row ids are minted from.

  Ash's `uuid_v7_primary_key` takes its timestamp from Ecto's monotonic
  generator, which reads `System.system_time/1` — Erlang system time.
  `DateTime.utc_now/0` reads `System.os_time/1`, and the two part while the
  OS slews its clock: Erlang system time follows a correction gradually, so
  for a while it runs tens of milliseconds ahead. An `upper_bound/1` of
  `DateTime.utc_now()` then falls below the id of a row recorded a moment
  earlier, and a live list drops the row that a reload shows. A bound that
  has to admit the newest rows starts from this instead.
  """
  @spec now() :: DateTime.t()
  def now, do: DateTime.from_unix!(System.system_time(:microsecond), :microsecond)

  @doc """
  Converts a UUIDv7 upper bound string for a DateTime.

  Uses all-ones in the random bits, creating the maximum possible UUID
  for the given millisecond. Useful for `id <= upper_bound` filters.
  """
  @spec upper_bound(DateTime.t()) :: String.t()
  def upper_bound(%DateTime{} = dt) do
    ms = DateTime.to_unix(dt, :millisecond)
    encode_ms_upper(ms)
  end

  @doc """
  The id, as raw bytes, that `seed` has at a millisecond: the same each time it
  is asked. For a record that may be built more than once from what it is made
  of, and is to be stored once. The bits after the time are the seed's hash.
  """
  @spec derived(integer(), iodata()) :: binary()
  def derived(ms, seed) do
    <<a::12, b::62, _::bitstring>> = :crypto.hash(:sha256, seed)
    <<ms::big-48, 7::4, a::12, 2::2, b::62>>
  end

  @doc """
  Extracts the DateTime from a UUIDv7 string.

  ## Examples

      iex> UUIDv7.to_datetime("019cf917-9c00-7000-8000-000000000000")
      {:ok, ~U[2026-03-17 00:00:00.000Z]}

      iex> UUIDv7.to_datetime("not-a-uuid")
      {:error, :invalid_uuid}
  """
  @spec to_datetime(String.t()) :: {:ok, DateTime.t()} | {:error, :invalid_uuid}
  def to_datetime(uuid_string) when is_binary(uuid_string) do
    case Ecto.UUID.dump(uuid_string) do
      {:ok, raw} ->
        <<ms::big-48, _::bitstring>> = raw

        # A UUID of another version (a v4's random first bits) can hold a
        # millisecond count past what a DateTime takes.
        case DateTime.from_unix(ms, :millisecond) do
          {:ok, datetime} -> {:ok, datetime}
          {:error, _} -> {:error, :invalid_uuid}
        end

      :error ->
        {:error, :invalid_uuid}
    end
  end

  # Encode milliseconds as UUIDv7 lower bound (random bits = 0)
  defp encode_ms(ms) do
    <<ms::big-48, 0x70::8, 0x00::8, 0x80::8, 0::big-56>>
    |> format_uuid()
  end

  # Encode milliseconds as UUIDv7 upper bound (random bits = max)
  # Byte 6: 0x7F = version nibble 0111 + rand_a high nibble maxed
  # Byte 7: 0xFF = rand_a low byte maxed
  # Byte 8: 0xBF = variant 10 + rand_b first 6 bits maxed
  defp encode_ms_upper(ms) do
    <<ms::big-48, 0x7F::8, 0xFF::8, 0xBF::8, 0xFFFFFFFFFFFFFF::big-56>>
    |> format_uuid()
  end

  defp format_uuid(<<a::binary-4, b::binary-2, c::binary-2, d::binary-2, e::binary-6>>) do
    Base.encode16(a, case: :lower) <>
      "-" <>
      Base.encode16(b, case: :lower) <>
      "-" <>
      Base.encode16(c, case: :lower) <>
      "-" <>
      Base.encode16(d, case: :lower) <> "-" <> Base.encode16(e, case: :lower)
  end
end
