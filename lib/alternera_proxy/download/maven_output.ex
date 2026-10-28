defmodule AlterneraProxy.Download.MavenOutput do
  @moduledoc """
  Streams Maven's output to stdout as it arrives — so a download run's live
  output moves while the download does — while keeping only the last lines in
  memory for an error message. A full JRuby resolution's log is large and
  nobody reads all of it.
  """
  defstruct lines: [], kept: 40

  defimpl Collectable do
    def into(struct) do
      collector = fn
        acc, {:cont, chunk} ->
          IO.write(chunk)
          lines = String.split(chunk, "\n", trim: true) ++ acc.lines
          %{acc | lines: Enum.take(lines, acc.kept)}

        acc, :done ->
          acc

        _acc, :halt ->
          :ok
      end

      {struct, collector}
    end
  end
end
