defmodule AlterneraProxy.Plugin.ProvisionalSavedOutputTest do
  @moduledoc """
  `Plugin.Provisional.SavedOutput` (the fingerprint and body copy a step that
  reaches outside the proxy saves) and the `Plugin.Provisional.Analysis`
  helpers a plugin answers `writes/2` and `produces_response?/1` with.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.ExchangeSnapshot
  alias AlterneraProxy.Pipelines.SavedStepOutputs
  alias AlterneraProxy.Plugin.Provisional.Analysis
  alias AlterneraProxy.Plugin.Provisional.SavedOutput

  @moduletag :tmp_dir

  describe "fingerprint/1" do
    test "is the proxy's, keyed, and a body in a file hashes as its bytes" do
      parts = ["GET", "http://x/", [{"a", "b"}], nil, "body"]
      fingerprint = SavedOutput.fingerprint(parts)

      assert "hmac-sha256:" <> hex = fingerprint
      assert byte_size(hex) == 64
      assert SavedStepOutputs.fingerprint(parts) == fingerprint

      refute SavedOutput.fingerprint(["GET", "http://x/", [{"a", "c"}], nil, "body"]) ==
               fingerprint

      refute SavedOutput.fingerprint(["GET", "http://x/", [], nil, "body"]) == fingerprint
    end

    test "a held body hashes as the same bytes in memory", %{tmp_dir: dir} do
      path = Path.join(dir, "body")
      File.write!(path, "held bytes")

      assert SavedOutput.fingerprint(["a", {:file, path, 10}]) ==
               SavedOutput.fingerprint(["a", {:inline, "held bytes"}])
    end
  end

  describe "copy_body/1" do
    test "text is kept as text, with its size" do
      assert SavedOutput.copy_body("héllo") ==
               %{"text" => "héllo", "size" => 6, "truncated" => false}

      assert SavedOutput.copy_body(nil) == %{"text" => "", "size" => 0, "truncated" => false}
    end

    test "bytes that are not text are base64" do
      assert %{"base64" => b64, "size" => 3, "truncated" => false} =
               SavedOutput.copy_body(<<0xFF, 0xFE, 0>>)

      assert Base.decode64!(b64) == <<0xFF, 0xFE, 0>>
    end

    test "a long body is cut at the limit on a whole character, file or memory", %{tmp_dir: dir} do
      max = ExchangeSnapshot.max_body_size()
      body = String.duplicate("a", max - 1) <> "é" <> "tail"

      assert %{"text" => text, "truncated" => true, "size" => size} = SavedOutput.copy_body(body)
      assert text == String.duplicate("a", max - 1)
      assert size == byte_size(body)

      path = Path.join(dir, "long")
      File.write!(path, body)
      assert SavedOutput.copy_body({:file, path, byte_size(body)}) == SavedOutput.copy_body(body)
    end
  end

  test "cut/2 never splits a character" do
    assert SavedOutput.cut("abc", 5) == "abc"
    assert SavedOutput.cut("aé", 2) == "a"
    assert SavedOutput.cut("a€", 3) == "a"
    assert SavedOutput.cut("a€b", 4) == "a€"
  end

  describe "Analysis helpers" do
    test "a location's part, and none for a status" do
      assert Analysis.location_part("vars") == :variables
      assert Analysis.location_part("request_body") == :request_body
      assert Analysis.location_part("response_status") == nil
    end

    test "the parts a step's To rows write, each once" do
      settings = %{
        "targets" => [
          %{"to" => %{"in" => "vars", "name" => "a"}},
          %{"to" => %{"in" => "vars", "name" => "b"}},
          %{"to" => %{"in" => "response_status"}},
          %{"to" => %{"in" => "request_headers", "name" => "x"}}
        ]
      }

      assert Analysis.target_parts(settings) == [:variables, :request_headers]
      assert Analysis.target_parts(%{}) == []
    end

    test "rows write the response when any targets the response, a single target too" do
      assert Analysis.rows_write_response?(%{
               "targets" => [%{"to" => %{"in" => "response_status"}}]
             })

      assert Analysis.rows_write_response?(%{"target" => %{"in" => "response_body"}})
      refute Analysis.rows_write_response?(%{"targets" => [%{"to" => %{"in" => "vars"}}]})
      refute Analysis.rows_write_response?(%{})
    end
  end
end
