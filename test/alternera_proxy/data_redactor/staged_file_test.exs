defmodule AlterneraProxy.DataRedactor.StagedFileTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.DataRedactor
  alias AlterneraProxy.DataRedactor.StagedFile

  @mib 1_048_576

  @moduletag :tmp_dir

  defp staged(tmp_dir, content) do
    path = Path.join(tmp_dir, "body.dat")
    File.write!(path, content)
    path
  end

  defp filler(bytes), do: :binary.copy("x", bytes)

  test "gives the same bytes as redacting the whole body when no match is near a seam",
       %{tmp_dir: tmp_dir} do
    body = :binary.copy("lorem secret=abc123 ipsum\n", 200_000)
    path = staged(tmp_dir, body)
    patterns = ["secret=\\w+"]

    assert {:ok, size} = StagedFile.redact(path, patterns)

    expected = DataRedactor.redact_body_with_patterns(body, patterns)
    assert File.read!(path) == expected
    assert size == byte_size(expected)
    assert File.ls!(tmp_dir) == ["body.dat"]
  end

  for offset <- -9..9//3 do
    test "redacts a value #{offset} bytes off a chunk's end whole", %{tmp_dir: tmp_dir} do
      body = filler(@mib + unquote(offset)) <> " token=abcdefgh " <> filler(3 * @mib)
      path = staged(tmp_dir, body)
      patterns = ["token=\\w+"]

      assert {:ok, _size} = StagedFile.redact(path, patterns)

      assert File.read!(path) == DataRedactor.redact_body_with_patterns(body, patterns)
    end
  end

  test "a lookbehind reads over a cut", %{tmp_dir: tmp_dir} do
    # The cut of the third pass is 2 MiB in, inside `token=`.
    body = filler(2 * @mib - 2) <> " token=abcdefgh " <> filler(3 * @mib)
    path = staged(tmp_dir, body)

    assert {:ok, _size} = StagedFile.redact(path, ["(?<=token=)\\w+"])

    redacted = File.read!(path)
    refute redacted =~ "abcdefgh"
    assert redacted =~ " token=[REDACTED] "
  end

  test "patterns that overlap are one replacement", %{tmp_dir: tmp_dir} do
    path = staged(tmp_dir, "a secret-token-value b")

    assert {:ok, _size} = StagedFile.redact(path, ["secret-token", "token-value"])

    assert File.read!(path) == "a [REDACTED] b"
  end

  test "finds a match that needs a closing character read in a later chunk",
       %{tmp_dir: tmp_dir} do
    value = filler(@mib - 100)
    body = filler(@mib - 1000) <> ~s("token":"#{value}",) <> filler(2 * @mib)
    path = staged(tmp_dir, body <> "tail")

    assert {:ok, _size} = StagedFile.redact(path, [~S|"token":"[^"]*"|])

    redacted = File.read!(path)
    assert byte_size(redacted) < byte_size(body)
    assert String.ends_with?(redacted, "tail")
    assert redacted =~ ~s("token": "[REDACTED]")
  end

  test "an open-ended match is replaced whole across chunks", %{tmp_dir: tmp_dir} do
    body = "start secret=" <> :binary.copy("v", 5 * @mib) <> " end"
    path = staged(tmp_dir, body)

    assert {:ok, _size} = StagedFile.redact(path, ["secret=\\S+"])

    assert File.read!(path) == "start secret=[REDACTED] end"
  end

  test "keeps the file's mode", %{tmp_dir: tmp_dir} do
    path = staged(tmp_dir, "secret=abc")
    File.chmod!(path, 0o640)

    assert {:ok, _size} = StagedFile.redact(path, ["secret=\\w+"])

    assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o640
  end

  test "an empty file stays empty", %{tmp_dir: tmp_dir} do
    path = staged(tmp_dir, "")

    assert {:ok, 0} = StagedFile.redact(path, ["secret=\\w+"])
    assert File.read!(path) == ""
  end

  test "a value past the most that can be carried gives up the body", %{tmp_dir: tmp_dir} do
    path = staged(tmp_dir, "secret=" <> :binary.copy("v", 10 * @mib))

    assert {:error, :match_too_long} = StagedFile.redact(path, ["secret=\\S+"])

    assert File.ls!(tmp_dir) == []
  end

  test "a pattern that does not compile leaves the others to apply", %{tmp_dir: tmp_dir} do
    path = staged(tmp_dir, "secret=abc " <> filler(3 * @mib))

    assert {:ok, _size} = StagedFile.redact(path, ["(unclosed", "secret=\\w+"])

    assert File.read!(path) =~ "secret=[REDACTED]"
  end

  test "a pattern that cannot finish gives up the body", %{tmp_dir: tmp_dir} do
    path = staged(tmp_dir, "secret-value " <> :binary.copy("a", 512) <> "!")

    assert {:error, :match_limit} = StagedFile.redact(path, ["(a+)+$"])

    assert File.ls!(tmp_dir) == []
  end

  test "a file that cannot be read is an error", %{tmp_dir: tmp_dir} do
    assert {:error, :enoent} =
             StagedFile.redact(Path.join(tmp_dir, "missing.dat"), ["secret=\\w+"])

    assert File.ls!(tmp_dir) == []
  end

  test "a failure keeps neither file", %{tmp_dir: tmp_dir} do
    path = staged(tmp_dir, "secret=abc")
    File.mkdir!(path <> ".redacting")

    assert {:error, _reason} = StagedFile.redact(path, ["secret=\\w+"])

    refute File.exists?(path)
  end
end
