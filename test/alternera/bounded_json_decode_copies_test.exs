defmodule Alternera.BoundedJsonDecodeCopiesTest do
  @moduledoc """
  `decode_json/1`, which refuses a JSON number literal past 400 bytes, is
  copied into `Matching.Body` and two plugin packages that reach no module
  in common but the SDK's. The copies must stay one: a limit or an error
  changed in one of them would let the same body decode in one place and
  be refused in another.
  """
  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)
  @copies ~w(
    lib/alternera/matching/body.ex
    packages/alternera_plugin_validate/lib/alternera/plugins/validate.ex
    packages/alternera_plugin_validate_api/lib/alternera/plugins/validate_api/check.ex
  )

  defp helper(path) do
    source = File.read!(Path.join(@root, path))

    case Regex.run(
           ~r/^  # JSON\.decode\/1, refusing a number literal.*?^  defp bounded_float\(literal\), do: throw\(.*?\)\n/ms,
           source
         ) do
      [helper] -> helper
      nil -> flunk("#{path} has no bounded decode_json/1")
    end
  end

  test "every copy of decode_json/1 is the same" do
    [first | rest] = Enum.map(@copies, &helper/1)

    for {copy, path} <- Enum.zip(rest, tl(@copies)) do
      assert copy == first, "#{path}'s decode_json/1 differs from #{hd(@copies)}'s"
    end
  end
end
