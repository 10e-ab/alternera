defmodule AlterneraProxy.DataRedactor.StagedFile do
  @moduledoc """
  Body redaction of a file too large to read into memory.

  `redact/2` reads the file a chunk at a time and writes the redacted bytes
  to a new file beside it, which replaces the original by rename, so about
  two chunks are in memory, and never more than 9 MiB, whatever the file's
  size. A failure removes both files: a body that could not be redacted is
  not kept.

  Each pass finds the matches of every pattern in the bytes left from the
  last pass plus the next chunk, all raw. It writes those bytes up to a cut
  1 MiB before their end, with the matches before the cut replaced, and
  keeps the rest raw for the next pass, so a match is never replaced in
  part: a value a chunk's end cut short cannot leave its remainder behind a
  marker the pattern does not match. A match over the cut moves the cut back
  to its start. The last 4 KiB written come first in the next pass, as
  context only, for what a lookbehind, a `\\b` or a `^` reads.

  A pattern has no fixed length, which sets the limits:

    * a match that reaches the end of what was read keeps moving the cut
      back and needs ever more bytes; past 8 MiB left over, the body is
      given up (`:match_too_long`);
    * a match longer than a pass that needs a closing character
      (`"token":"[^"]*"`) is not seen at all, since no pass holds it whole.

  A pattern that runs past the match limit gives up the body
  (`:match_limit`), as `BodyPatterns` does.
  """

  require Logger

  alias AlterneraProxy.BodyPatterns
  alias AlterneraProxy.DataRedactor

  @chunk_bytes 1_048_576
  @carry_bytes 1_048_576
  @max_carry_bytes 8 * 1_048_576
  @context_bytes 4_096

  @invalid_pattern_warning "[DataRedactor] Redaction regex failed to compile; " <>
                             "body stored UNREDACTED."

  @doc """
  Redacts the file at `path` in place with `patterns`.

  Returns `{:ok, size}`, the file's new size, or `{:error, reason}`, with
  the file gone.
  """
  @spec redact(Path.t(), [String.t()]) :: {:ok, non_neg_integer()} | {:error, term()}
  def redact(path, patterns) when is_binary(path) and is_list(patterns) do
    regexes = BodyPatterns.compile_all(patterns, @invalid_pattern_warning)
    target = path <> ".redacting"

    result =
      with {:ok, %File.Stat{mode: mode}} <- File.stat(path),
           {:ok, size} <- rewrite(path, target, mode, regexes),
           :ok <- File.rename(target, path) do
        {:ok, size}
      end

    with {:error, _reason} <- result do
      remove(target)
      remove(path)
    end

    result
  end

  # The target takes the source's mode before a byte is written to it.
  defp rewrite(path, target, mode, regexes) do
    with {:ok, input} <- File.open(path, [:read, :raw, :binary]) do
      try do
        with {:ok, output} <- File.open(target, [:write, :raw, :binary]) do
          try do
            with :ok <- File.chmod(target, mode) do
              passes(input, output, regexes, <<>>, <<>>, 0)
            end
          after
            :file.close(output)
          end
        end
      after
        :file.close(input)
      end
    end
  end

  defp passes(input, output, regexes, context, carried, written) do
    case :file.read(input, @chunk_bytes) do
      {:ok, chunk} ->
        bytes = carried <> chunk

        with {:ok, spans} <- spans(context, bytes, regexes),
             {:ok, cut} <- cut(spans, byte_size(bytes)),
             {:ok, size} <- write(output, binary_part(bytes, 0, cut), spans, cut) do
          {context, carried} = next_pass(context, bytes, cut)
          passes(input, output, regexes, context, carried, written + size)
        end

      :eof ->
        with {:ok, spans} <- spans(context, carried, regexes),
             {:ok, size} <- write(output, carried, spans, byte_size(carried)) do
          {:ok, written + size}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The matches in `bytes`, found with `context` in front. A match that ends
  # in the context is done; one that runs out of it keeps its part in `bytes`.
  defp spans(context, bytes, regexes) do
    offset = byte_size(context)

    with {:ok, spans} <- BodyPatterns.spans(context <> bytes, regexes) do
      {:ok,
       Enum.flat_map(spans, fn {start, length} ->
         stop = start + length
         if stop > offset, do: [{max(start - offset, 0), stop - max(start, offset)}], else: []
       end)}
    end
  end

  # Latest match first, so one that moves the cut is then checked against
  # the matches before it.
  defp cut(spans, size) do
    cut =
      spans
      |> Enum.sort(:desc)
      |> Enum.reduce(max(size - @carry_bytes, 0), fn {start, length}, cut ->
        if start < cut and start + length > cut, do: start, else: cut
      end)

    if size - cut > @max_carry_bytes, do: {:error, :match_too_long}, else: {:ok, cut}
  end

  defp write(output, bytes, spans, cut) do
    spans = Enum.filter(spans, fn {start, length} -> start + length <= cut end)
    redacted = BodyPatterns.replace_spans(bytes, spans, DataRedactor.redacted_value())

    with :ok <- :file.write(output, redacted) do
      {:ok, byte_size(redacted)}
    end
  end

  defp next_pass(context, bytes, cut) do
    seen = context <> binary_part(bytes, 0, cut)
    keep = min(byte_size(seen), @context_bytes)

    {:binary.copy(binary_part(seen, byte_size(seen) - keep, keep)),
     :binary.copy(binary_part(bytes, cut, byte_size(bytes) - cut))}
  end

  defp remove(path) do
    case File.rm(path) do
      :ok ->
        :ok

      {:error, :enoent} ->
        :ok

      {:error, reason} ->
        Logger.error("[DataRedactor] failed to delete #{path}: #{inspect(reason)}")
    end
  end
end
