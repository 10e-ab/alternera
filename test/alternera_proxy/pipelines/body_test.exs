defmodule AlterneraProxy.Pipelines.BodyTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias AlterneraProxy.Pipelines.Body

  setup do
    dir =
      Path.join(System.tmp_dir!(), "pipelines_body_test_#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, dir: dir}
  end

  defp file_body(dir, bytes) do
    path = Path.join(dir, "held-#{System.unique_integer([:positive])}")
    File.write!(path, bytes)
    {:file, path, byte_size(bytes)}
  end

  describe "wrap/1" do
    test "a binary becomes an inline body; a body stays as it is", %{dir: dir} do
      assert Body.wrap("abc") == {:inline, "abc"}
      assert Body.wrap({:inline, "abc"}) == {:inline, "abc"}
      file = file_body(dir, "xyz")
      assert Body.wrap(file) == file
    end
  end

  describe "size/1" do
    test "an inline body's size is its byte size" do
      assert Body.size({:inline, "héllo"}) == 6
    end

    test "a file body's size is the size it carries", %{dir: dir} do
      assert Body.size(file_body(dir, :binary.copy("a", 100_000))) == 100_000
    end
  end

  describe "read/1" do
    test "an inline body reads as its binary" do
      assert Body.read({:inline, "abc"}) == "abc"
    end

    test "a file body reads as the file's bytes", %{dir: dir} do
      bytes = :crypto.strong_rand_bytes(200_000)
      assert Body.read(file_body(dir, bytes)) == bytes
    end

    test "a file body whose file is gone raises", %{dir: dir} do
      {:file, path, _} = body = file_body(dir, "abc")
      File.rm!(path)
      assert_raise File.Error, fn -> Body.read(body) end
    end
  end

  describe "read_prefix/2" do
    test "reads at most the given number of bytes", %{dir: dir} do
      bytes = :binary.copy("0123456789", 10_000)
      assert Body.read_prefix({:inline, bytes}, 5) == "01234"
      assert Body.read_prefix(file_body(dir, bytes), 12) == "012345678901"
      assert Body.read_prefix({:inline, "ab"}, 10) == "ab"
      assert Body.read_prefix(file_body(dir, "ab"), 10) == "ab"
    end
  end

  describe "stream/2" do
    test "yields chunks of the given size, the last one short", %{dir: dir} do
      bytes = :crypto.strong_rand_bytes(10 * 1024 + 7)

      for body <- [{:inline, bytes}, file_body(dir, bytes)] do
        chunks = body |> Body.stream(1024) |> Enum.to_list()
        assert length(chunks) == 11
        assert Enum.all?(Enum.take(chunks, 10), &(byte_size(&1) == 1024))
        assert byte_size(List.last(chunks)) == 7
        assert IO.iodata_to_binary(chunks) == bytes
      end
    end

    test "chunks are 64 KiB by default", %{dir: dir} do
      bytes = :binary.copy("z", 65_536 * 2 + 1)
      chunks = dir |> file_body(bytes) |> Body.stream() |> Enum.to_list()
      assert Enum.map(chunks, &byte_size/1) == [65_536, 65_536, 1]
    end

    test "an empty body yields nothing", %{dir: dir} do
      assert {:inline, ""} |> Body.stream() |> Enum.to_list() == []
      assert dir |> file_body("") |> Body.stream() |> Enum.to_list() == []
    end

    test "reading a file refreshes its modification time", %{dir: dir} do
      {:file, path, _} = body = file_body(dir, "held")
      File.touch!(path, System.os_time(:second) - 7_200)

      assert body |> Body.stream() |> Enum.to_list() == ["held"]
      assert age_s(path) < 60
    end
  end

  describe "keep_fresh/2" do
    test "touches a file at once, then at most once a minute", %{dir: dir} do
      {:file, path, _} = file_body(dir, "held")
      File.touch!(path, System.os_time(:second) - 7_200)

      touched_at = Body.keep_fresh(path, nil)
      assert age_s(path) < 60

      File.touch!(path, System.os_time(:second) - 7_200)
      assert Body.keep_fresh(path, touched_at) == touched_at
      assert age_s(path) >= 7_200

      # A minute on, it touches again and answers the time of that touch,
      # which can fall in the same millisecond as the first one: the file's
      # age is the proof it was touched.
      later = Body.keep_fresh(path, touched_at - 60_000)
      assert later >= touched_at
      assert age_s(path) < 60
    end

    test "a file already released is left alone", %{dir: dir} do
      assert is_integer(Body.keep_fresh(Path.join(dir, "gone"), nil))
      refute File.exists?(Path.join(dir, "gone"))
    end
  end

  defp age_s(path),
    do: System.os_time(:second) - File.stat!(path, time: :posix).mtime

  describe "release/1" do
    test "removes a file body's file", %{dir: dir} do
      {:file, path, _} = body = file_body(dir, "abc")
      assert Body.release(body) == :ok
      refute File.exists?(path)
    end

    test "is a no-op for an inline body, nil and a file already gone", %{dir: dir} do
      assert Body.release({:inline, "abc"}) == :ok
      assert Body.release(nil) == :ok
      {:file, path, _} = body = file_body(dir, "abc")
      File.rm!(path)
      # capture_log takes every process's lines: another test's error may
      # land in it, so look for this one's rather than for silence.
      refute capture_log(fn -> assert Body.release(body) == :ok end) =~ "could not remove"
    end

    test "logs a removal that fails for another reason", %{dir: dir} do
      # A directory in the file's place: File.rm/1 refuses it with :eperm
      # (macOS) or :eisdir (Linux), never :enoent.
      path = Path.join(dir, "a-directory")
      File.mkdir_p!(path)

      # config/test.exs silences the logger; this line is the contract.
      Logger.put_module_level(Body, :error)
      on_exit(fn -> Logger.delete_module_level(Body) end)

      log = capture_log(fn -> assert Body.release({:file, path, 0}) == :ok end)
      assert log =~ "could not remove"
    end
  end

  describe "link/1" do
    test "a file body gets a second name on the same file", %{dir: dir} do
      {:file, path, size} = body = file_body(dir, "abc")
      assert {:ok, {:file, link, ^size}} = Body.link(body)
      refute link == path
      assert File.stat!(link).inode == File.stat!(path).inode

      # Releasing the original keeps the link's bytes.
      Body.release(body)
      assert File.read!(link) == "abc"
    end

    test "an inline body is its own copy" do
      assert Body.link({:inline, "abc"}) == {:ok, {:inline, "abc"}}
    end

    test "a file already gone cannot be linked", %{dir: dir} do
      assert {:error, :enoent} = Body.link({:file, Path.join(dir, "gone"), 3})
    end
  end

  describe "file?/1" do
    test "tells a file body from an inline one", %{dir: dir} do
      assert Body.file?(file_body(dir, "a"))
      refute Body.file?({:inline, "a"})
      refute Body.file?(nil)
    end
  end

  describe "from_tee/1" do
    test "maps BodyTee.finalize/1's results" do
      assert Body.from_tee({:inline, "abc", 3, false}) == {:ok, {:inline, "abc"}}
      assert Body.from_tee({:file, "/x/y", 9}) == {:ok, {:file, "/x/y", 9}}
      assert Body.from_tee({:capture_failed, 9}) == {:error, :spool_failed}
      assert Body.from_tee({:inline, "ab", 3, true}) == {:error, :incomplete}
      assert Body.from_tee({:discarded, 3}) == {:error, :incomplete}
    end
  end
end
