defmodule AlterneraProxy.Pipelines.ExchangeSnapshotCutBodyTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.ExchangeSnapshot

  setup do
    dir = Path.join(System.tmp_dir!(), "cut_body_test_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, dir: dir}
  end

  defp file_body(dir, bytes) do
    path = Path.join(dir, "held-#{System.unique_integer([:positive])}")
    File.write!(path, bytes)
    {:file, path, byte_size(bytes)}
  end

  describe "cut_body/1 with a body handle" do
    test "an inline handle is cut as its binary is" do
      large = :binary.copy("a", ExchangeSnapshot.max_body_size() + 10)
      assert ExchangeSnapshot.cut_body({:inline, "small"}) == "small"
      assert ExchangeSnapshot.cut_body({:inline, large}) == ExchangeSnapshot.cut_body(large)
    end

    test "a file handle reads only as much as the cut keeps", %{dir: dir} do
      max = ExchangeSnapshot.max_body_size()
      assert ExchangeSnapshot.cut_body(file_body(dir, "small")) == "small"

      large = :binary.copy("a", max * 4)
      assert ExchangeSnapshot.cut_body(file_body(dir, large)) == binary_part(large, 0, max)
    end

    test "a file handle is cut on a whole UTF-8 character", %{dir: dir} do
      max = ExchangeSnapshot.max_body_size()
      # "é" is two bytes: the one at the cut starts a character at max - 1.
      body = :binary.copy("a", max - 1) <> "é" <> "tail"
      cut = ExchangeSnapshot.cut_body(file_body(dir, body))
      assert cut == ExchangeSnapshot.cut_body(body)
      assert String.valid?(cut)
    end
  end

  describe "build_for_pipeline/1 and the rewritten bodies" do
    test "a rewritten body the recording kept in part stays marked truncated" do
      snapshot =
        ExchangeSnapshot.build_for_pipeline(%{
          rewritten_bodies: %{
            "response" => %{
              "storage_type" => "inline_text",
              "text" => "start",
              "size" => 200_000,
              "content_type" => "text/plain",
              "truncated" => true
            },
            "request" => %{
              "storage_type" => "not_kept",
              "reason" => "too_large_to_redact",
              "size" => 50_000_000,
              "content_type" => nil
            }
          }
        })

      assert %{"text" => "start", "truncated" => true} = snapshot["rewritten_bodies"]["response"]

      assert snapshot["rewritten_bodies"]["request"] == %{
               "storage_type" => "not_kept",
               "reason" => "too_large_to_redact",
               "size" => 50_000_000,
               "content_type" => nil
             }
    end
  end
end
