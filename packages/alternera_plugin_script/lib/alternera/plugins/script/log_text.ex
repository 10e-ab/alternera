defmodule Alternera.Plugins.Script.LogText do
  @moduledoc """
  Text a script chose, made fit for one node log line: cut to
  1024 bytes on a character boundary and with every control character
  escaped (`\\n`, `\\r`, `\\t`, `\\xNN`), so a script cannot forge a line or
  write a megabyte into one. Bytes that are not UTF-8 are escaped too.
  The WASM framework's `log` host call keeps its lines the same way.
  """

  @max_bytes 1024

  @doc "The text cut and escaped for the log."
  @spec safe(term()) :: String.t()
  def safe(text) when is_binary(text), do: text |> cut() |> escape()
  def safe(other), do: safe(inspect(other))

  defp cut(text) when byte_size(text) <= @max_bytes, do: text

  # Cut on a character boundary: only a character the cut split (an
  # invalid run of at most 3 bytes at the very end) is dropped. Invalid
  # bytes before it stay, for `escape/1` to show.
  defp cut(text) do
    head = binary_part(text, 0, @max_bytes)

    kept =
      case head |> String.chunk(:valid) |> List.last() do
        last when byte_size(last) <= 3 ->
          if String.valid?(last),
            do: head,
            else: binary_part(head, 0, @max_bytes - byte_size(last))

        _whole ->
          head
      end

    kept <> "…"
  end

  defp escape(text) do
    text
    |> String.chunk(:valid)
    |> Enum.map_join(fn chunk ->
      if String.valid?(chunk),
        do: String.replace(chunk, ~r/[\x00-\x1f\x7f]/, &control/1),
        else: for(<<byte <- chunk>>, into: "", do: hex(byte))
    end)
  end

  defp control("\n"), do: "\\n"
  defp control("\r"), do: "\\r"
  defp control("\t"), do: "\\t"
  defp control(<<byte>>), do: hex(byte)

  defp hex(byte), do: "\\x" <> Base.encode16(<<byte>>)
end
