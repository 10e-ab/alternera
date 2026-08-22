defmodule ReactiveProxy.Testing.ResponseDifferTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Testing.ResponseDiffer

  # Helper to build a test-like struct with response fields
  defp build_test(attrs) do
    Map.merge(
      %{
        status_code: 200,
        response_text_body: nil,
        response_binary_body: nil,
        response_body_file_path: nil,
        response_content_type: "application/json",
        response_headers: %{}
      },
      attrs
    )
  end

  # Helper to build an exchange-like struct
  defp build_exchange(attrs), do: build_test(attrs)

  describe "line alignment (Myers)" do
    test "a removed line does not shift the remainder into false changes" do
      # The classic regression: index-based comparison reported every line after
      # a deletion as changed, turning one removed key into hundreds of edits.
      old = ~s({"data":{"count":99,"languages":[{"language":"ab"},{"language":"ace"}]}})
      new = ~s({"data":{"languages":[{"language":"ab"},{"language":"ace"}]}})

      diff =
        ResponseDiffer.diff_responses(
          build_test(%{response_text_body: old}),
          build_exchange(%{response_text_body: new})
        )

      changed = changed_lines(diff)

      assert changed == [~s(-     "count": 99,)],
             "expected exactly one removed line, got:\n#{Enum.join(changed, "\n")}"
    end

    test "an inserted line does not shift the remainder into false changes" do
      old = "alpha\nbeta\ngamma\ndelta"
      new = "alpha\nbeta\nINSERTED\ngamma\ndelta"

      diff =
        ResponseDiffer.diff_responses(
          build_test(%{response_text_body: old, response_content_type: "text/plain"}),
          build_exchange(%{response_text_body: new, response_content_type: "text/plain"})
        )

      assert changed_lines(diff) == ["+ INSERTED"]
    end

    test "emits removals before insertions for a changed line" do
      diff =
        ResponseDiffer.diff_responses(
          build_test(%{response_text_body: "a\nb\nc", response_content_type: "text/plain"}),
          build_exchange(%{response_text_body: "a\nB\nc", response_content_type: "text/plain"})
        )

      assert changed_lines(diff) == ["- b", "+ B"]
    end

    test "identical bodies produce no changed lines" do
      body = "alpha\nbeta\ngamma"

      diff =
        ResponseDiffer.diff_responses(
          build_test(%{response_text_body: body, response_content_type: "text/plain"}),
          build_exchange(%{response_text_body: body, response_content_type: "text/plain"})
        )

      assert changed_lines(diff) == []
    end

    test "text summary counts only the real insertion" do
      old = "alpha\nbeta\ngamma\ndelta"
      new = "alpha\nbeta\nINSERTED\ngamma\ndelta"

      summary =
        ResponseDiffer.generate_summary(
          build_test(%{response_text_body: old, response_content_type: "text/plain"}),
          build_exchange(%{response_text_body: new, response_content_type: "text/plain"})
        )

      assert summary.fields_added == 1
      assert summary.fields_removed == 0
    end

    test "text summary counts repeated lines instead of collapsing them" do
      # Set difference used to report a single change no matter how many
      # identical lines were added.
      old = "header"
      new = "header\ndup\ndup\ndup"

      summary =
        ResponseDiffer.generate_summary(
          build_test(%{response_text_body: old, response_content_type: "text/plain"}),
          build_exchange(%{response_text_body: new, response_content_type: "text/plain"})
        )

      assert summary.fields_added == 3
    end
  end

  describe "oversized bodies" do
    test "bodies past the line ceiling are summarised instead of diffed" do
      old = Enum.map_join(1..6000, "\n", &"old line #{&1}")
      new = Enum.map_join(1..6000, "\n", &"new line #{&1}")

      diff =
        ResponseDiffer.diff_responses(
          build_test(%{response_text_body: old, response_content_type: "text/plain"}),
          build_exchange(%{response_text_body: new, response_content_type: "text/plain"})
        )

      assert diff =~ "shown as a summary instead of a line diff"

      # Still parses as a change, so the staleness checker cannot mistake an
      # oversized body for "no changes".
      assert changed_lines(diff) == [
               "- <previous body: 6000 lines>",
               "+ <new body: 6000 lines>"
             ]
    end

    test "identical oversized bodies report no changes" do
      body = Enum.map_join(1..6000, "\n", &"line #{&1}")
      test = build_test(%{response_text_body: body, response_content_type: "text/plain"})

      diff =
        ResponseDiffer.diff_responses(
          test,
          build_exchange(%{response_text_body: body, response_content_type: "text/plain"})
        )

      assert changed_lines(diff) == []

      summary =
        ResponseDiffer.generate_summary(
          test,
          build_exchange(%{
            response_text_body: body,
            response_content_type: "text/plain"
          })
        )

      assert summary.total_changes == 0
    end

    test "an oversized summary counts every line, not a small edit" do
      old = Enum.map_join(1..6000, "\n", &"old #{&1}")
      new = Enum.map_join(1..6001, "\n", &"new #{&1}")

      summary =
        ResponseDiffer.generate_summary(
          build_test(%{response_text_body: old, response_content_type: "text/plain"}),
          build_exchange(%{response_text_body: new, response_content_type: "text/plain"})
        )

      assert summary.fields_removed == 6000
      assert summary.fields_added == 6001
    end
  end

  defp changed_lines(diff) do
    diff
    |> String.split("\n")
    |> Enum.filter(&(String.starts_with?(&1, "+ ") or String.starts_with?(&1, "- ")))
  end

  describe "generate_diff/2" do
    test "detects status code changes" do
      test = build_test(%{status_code: 200})
      exchange = build_exchange(%{status_code: 201})

      result = ResponseDiffer.generate_diff(test, exchange)

      assert result.status_code_changed == true
      assert result.status_code_old == 200
      assert result.status_code_new == 201
    end

    test "detects no status code change" do
      test = build_test(%{status_code: 200})
      exchange = build_exchange(%{status_code: 200})

      result = ResponseDiffer.generate_diff(test, exchange)

      assert result.status_code_changed == false
    end

    test "includes response_diff, headers_diff, and diff_summary" do
      test = build_test(%{response_text_body: "hello", response_content_type: "text/plain"})

      exchange =
        build_exchange(%{response_text_body: "world", response_content_type: "text/plain"})

      result = ResponseDiffer.generate_diff(test, exchange)

      assert is_binary(result.response_diff)
      assert is_map(result.headers_diff)
      assert is_map(result.diff_summary)
    end
  end

  describe "diff_responses/2 - JSON" do
    test "diffs two JSON bodies showing changes" do
      test =
        build_test(%{
          response_text_body: ~s({"name":"Alice","age":30}),
          response_content_type: "application/json"
        })

      exchange =
        build_exchange(%{
          response_text_body: ~s({"name":"Bob","age":30}),
          response_content_type: "application/json"
        })

      diff = ResponseDiffer.diff_responses(test, exchange)

      assert is_binary(diff)
      # Should show the name change
      assert String.contains?(diff, "Alice") or String.contains?(diff, "Bob")
    end

    test "handles identical JSON bodies" do
      body = ~s({"key":"value"})
      test = build_test(%{response_text_body: body, response_content_type: "application/json"})

      exchange =
        build_exchange(%{response_text_body: body, response_content_type: "application/json"})

      diff = ResponseDiffer.diff_responses(test, exchange)

      # No added/removed lines
      refute String.contains?(diff, "\n+ ")
      refute String.contains?(diff, "\n- ")
    end

    test "falls back to text diff on invalid JSON" do
      test =
        build_test(%{
          response_text_body: "not json {",
          response_content_type: "application/json"
        })

      exchange =
        build_exchange(%{
          response_text_body: "also not json }",
          response_content_type: "application/json"
        })

      diff = ResponseDiffer.diff_responses(test, exchange)
      assert is_binary(diff)
    end

    test "diffs JSON with added fields" do
      test =
        build_test(%{
          response_text_body: ~s({"a":1}),
          response_content_type: "application/json"
        })

      exchange =
        build_exchange(%{
          response_text_body: ~s({"a":1,"b":2}),
          response_content_type: "application/json"
        })

      diff = ResponseDiffer.diff_responses(test, exchange)
      assert String.contains?(diff, "b")
    end

    test "diffs JSON with removed fields" do
      test =
        build_test(%{
          response_text_body: ~s({"a":1,"b":2}),
          response_content_type: "application/json"
        })

      exchange =
        build_exchange(%{
          response_text_body: ~s({"a":1}),
          response_content_type: "application/json"
        })

      diff = ResponseDiffer.diff_responses(test, exchange)
      assert String.contains?(diff, "b")
    end
  end

  describe "diff_responses/2 - text" do
    test "diffs two text bodies" do
      test =
        build_test(%{
          response_text_body: "line one\nline two",
          response_content_type: "text/plain"
        })

      exchange =
        build_exchange(%{
          response_text_body: "line one\nline three",
          response_content_type: "text/plain"
        })

      diff = ResponseDiffer.diff_responses(test, exchange)
      assert String.contains?(diff, "line two") or String.contains?(diff, "line three")
    end

    test "handles nil bodies gracefully" do
      test = build_test(%{response_text_body: nil, response_content_type: "text/plain"})

      exchange =
        build_exchange(%{response_text_body: "new content", response_content_type: "text/plain"})

      diff = ResponseDiffer.diff_responses(test, exchange)
      assert is_binary(diff)
    end
  end

  describe "diff_responses/2 - binary" do
    test "detects unchanged binary content" do
      body = <<0, 1, 2, 3, 4, 5>>

      test =
        build_test(%{
          response_binary_body: body,
          response_content_type: "application/octet-stream"
        })

      exchange =
        build_exchange(%{
          response_binary_body: body,
          response_content_type: "application/octet-stream"
        })

      diff = ResponseDiffer.diff_responses(test, exchange)
      assert String.contains?(diff, "unchanged")
    end

    test "detects changed binary content with size info" do
      test =
        build_test(%{
          response_binary_body: <<0, 1, 2>>,
          response_content_type: "application/octet-stream"
        })

      exchange =
        build_exchange(%{
          response_binary_body: <<3, 4, 5, 6, 7>>,
          response_content_type: "application/octet-stream"
        })

      diff = ResponseDiffer.diff_responses(test, exchange)
      assert String.contains?(diff, "changed")
      assert String.contains?(diff, "SHA256")
    end
  end

  describe "generate_summary/2 - JSON" do
    test "counts added, changed, and removed fields" do
      test =
        build_test(%{
          response_text_body: ~s({"a":1,"b":2,"c":3}),
          response_content_type: "application/json"
        })

      exchange =
        build_exchange(%{
          response_text_body: ~s({"a":1,"b":99,"d":4}),
          response_content_type: "application/json"
        })

      summary = ResponseDiffer.generate_summary(test, exchange)

      assert summary.content_type == "json"
      assert summary.fields_added == 1
      assert summary.fields_changed == 1
      assert summary.fields_removed == 1
      assert summary.total_changes == 3
    end

    test "counts array item changes" do
      test =
        build_test(%{
          response_text_body: ~s({"items":[1,2]}),
          response_content_type: "application/json"
        })

      exchange =
        build_exchange(%{
          response_text_body: ~s({"items":[1,2,3]}),
          response_content_type: "application/json"
        })

      summary = ResponseDiffer.generate_summary(test, exchange)

      assert summary.content_type == "json"
      assert summary.array_items_added > 0
    end

    test "calculates size change in bytes" do
      test =
        build_test(%{
          response_text_body: "short",
          response_content_type: "application/json"
        })

      exchange =
        build_exchange(%{
          response_text_body: "a much longer string than before",
          response_content_type: "application/json"
        })

      summary = ResponseDiffer.generate_summary(test, exchange)

      assert summary.size_change_bytes > 0
    end

    test "handles invalid JSON gracefully" do
      test =
        build_test(%{
          response_text_body: "not json",
          response_content_type: "application/json"
        })

      exchange =
        build_exchange(%{
          response_text_body: "also not json",
          response_content_type: "application/json"
        })

      summary = ResponseDiffer.generate_summary(test, exchange)

      # Falls back to zero counts when JSON parsing fails
      assert summary.content_type == "json"
      assert summary.fields_added == 0
    end
  end

  describe "generate_summary/2 - text" do
    test "returns text content type" do
      test = build_test(%{response_text_body: "a\nb", response_content_type: "text/plain"})

      exchange =
        build_exchange(%{response_text_body: "a\nc", response_content_type: "text/plain"})

      summary = ResponseDiffer.generate_summary(test, exchange)

      assert summary.content_type == "text"
      assert summary.total_changes > 0
    end
  end

  describe "generate_summary/2 - binary" do
    test "returns binary content type with size change" do
      test =
        build_test(%{
          response_binary_body: <<0, 1>>,
          response_content_type: "application/octet-stream"
        })

      exchange =
        build_exchange(%{
          response_binary_body: <<0, 1, 2, 3>>,
          response_content_type: "application/octet-stream"
        })

      summary = ResponseDiffer.generate_summary(test, exchange)

      assert summary.content_type == "binary"
      assert summary.size_change_bytes == 2
      assert summary.total_changes == 0
    end
  end

  describe "header diffing" do
    test "detects added headers" do
      result =
        ResponseDiffer.generate_diff(
          build_test(%{response_headers: %{"content-type" => "text/html"}}),
          build_exchange(%{
            response_headers: %{
              "content-type" => "text/html",
              "x-custom" => "new"
            }
          })
        )

      assert result.headers_diff["x-custom"] == %{change: "added", value: "new"}
    end

    test "detects removed headers" do
      result =
        ResponseDiffer.generate_diff(
          build_test(%{
            response_headers: %{
              "content-type" => "text/html",
              "x-custom" => "old"
            }
          }),
          build_exchange(%{response_headers: %{"content-type" => "text/html"}})
        )

      assert result.headers_diff["x-custom"] == %{change: "removed", value: "old"}
    end

    test "detects changed headers" do
      result =
        ResponseDiffer.generate_diff(
          build_test(%{response_headers: %{"x-custom" => "old"}}),
          build_exchange(%{response_headers: %{"x-custom" => "new"}})
        )

      assert result.headers_diff["x-custom"] == %{change: "changed", old: "old", new: "new"}
    end

    test "excludes volatile headers from diff" do
      result =
        ResponseDiffer.generate_diff(
          build_test(%{
            response_headers: %{
              "date" => "Mon, 01 Jan 2024",
              "set-cookie" => "session=abc",
              "etag" => "\"123\"",
              "x-request-id" => "req-1",
              "x-custom" => "same"
            }
          }),
          build_exchange(%{
            response_headers: %{
              "date" => "Tue, 02 Jan 2024",
              "set-cookie" => "session=xyz",
              "etag" => "\"456\"",
              "x-request-id" => "req-2",
              "x-custom" => "same"
            }
          })
        )

      # Volatile headers should not appear in diff
      assert result.headers_diff == %{}
    end

    test "excludes reactive-proxy- prefixed headers" do
      result =
        ResponseDiffer.generate_diff(
          build_test(%{
            response_headers: %{"reactive-proxy-test-id" => "abc"}
          }),
          build_exchange(%{
            response_headers: %{"reactive-proxy-test-id" => "xyz"}
          })
        )

      assert result.headers_diff == %{}
    end

    test "handles nil headers" do
      result =
        ResponseDiffer.generate_diff(
          build_test(%{response_headers: nil}),
          build_exchange(%{response_headers: nil})
        )

      assert result.headers_diff == %{}
    end
  end

  describe "edge cases" do
    test "handles empty bodies" do
      test = build_test(%{response_text_body: "", response_content_type: "text/plain"})
      exchange = build_exchange(%{response_text_body: "", response_content_type: "text/plain"})

      result = ResponseDiffer.generate_diff(test, exchange)
      assert is_binary(result.response_diff)
    end

    test "does not diff mixed content types (text vs JSON)" do
      test = build_test(%{response_text_body: "plain text", response_content_type: "text/plain"})

      exchange =
        build_exchange(%{
          response_text_body: ~s({"key":"value"}),
          response_content_type: "application/json"
        })

      # Diffing plain text against JSON says nothing: this is a WAF page or a
      # login redirect, not a newer version of the recorded body. The change is
      # reported through the headers instead - see `ResponseComparability`.
      result = ResponseDiffer.generate_diff(test, exchange)
      assert result.response_diff == nil
      assert result.skipped_comparison == :content_type_mismatch
    end

    test "handles HTML content type as text" do
      test =
        build_test(%{
          response_text_body: "<h1>Old</h1>",
          response_content_type: "text/html"
        })

      exchange =
        build_exchange(%{
          response_text_body: "<h1>New</h1>",
          response_content_type: "text/html"
        })

      summary = ResponseDiffer.generate_summary(test, exchange)
      assert summary.content_type == "text"
    end

    test "reports XML content type as xml in summary" do
      test =
        build_test(%{
          response_text_body: "<root>old</root>",
          response_content_type: "application/xml"
        })

      exchange =
        build_exchange(%{
          response_text_body: "<root>new</root>",
          response_content_type: "application/xml"
        })

      summary = ResponseDiffer.generate_summary(test, exchange)
      assert summary.content_type == "xml"
    end

    test "handles nil content types (falls to binary)" do
      test = build_test(%{response_text_body: "data", response_content_type: nil})
      exchange = build_exchange(%{response_text_body: "data2", response_content_type: nil})

      summary = ResponseDiffer.generate_summary(test, exchange)
      assert summary.content_type == "binary"
    end

    test "reads from response_body_file_path when text/binary bodies are nil" do
      # Create a temp file
      path = Path.join(System.tmp_dir!(), "response_differ_test_#{System.unique_integer()}.txt")
      File.write!(path, "file content")

      test =
        build_test(%{
          response_text_body: nil,
          response_body_file_path: path,
          response_content_type: "text/plain"
        })

      exchange =
        build_exchange(%{
          response_text_body: "different content",
          response_content_type: "text/plain"
        })

      diff = ResponseDiffer.diff_responses(test, exchange)
      assert String.contains?(diff, "file content") or String.contains?(diff, "different")

      File.rm(path)
    end

    test "returns empty string when file path doesn't exist" do
      test =
        build_test(%{
          response_text_body: nil,
          response_body_file_path: "/nonexistent/path.txt",
          response_content_type: "text/plain"
        })

      exchange =
        build_exchange(%{response_text_body: "content", response_content_type: "text/plain"})

      # Should not crash
      diff = ResponseDiffer.diff_responses(test, exchange)
      assert is_binary(diff)
    end
  end

  describe "response_body/1 and request_body/1" do
    # File-backed bodies must live inside the storage root or BodyStorage
    # refuses the read.
    defp stored_body_file!(content) do
      root = ReactiveProxy.BodyStorage.storage_root()
      File.mkdir_p!(root)
      path = Path.join(root, "differ_accessor_test_#{System.unique_integer([:positive])}.txt")
      File.write!(path, content)
      on_exit(fn -> File.rm(path) end)
      path
    end

    test "response_body/1 returns the inline text body" do
      record = build_test(%{response_text_body: "hello"})
      assert ResponseDiffer.response_body(record) == "hello"
    end

    test "response_body/1 returns the inline binary body" do
      record = build_test(%{response_binary_body: <<1, 2, 3>>})
      assert ResponseDiffer.response_body(record) == <<1, 2, 3>>
    end

    test "response_body/1 reads a file-backed body" do
      path = stored_body_file!("file body content")
      record = build_test(%{response_body_file_path: path})

      assert ResponseDiffer.response_body(record) == "file body content"
    end

    test "response_body/1 returns nil for a missing file without raising" do
      root = ReactiveProxy.BodyStorage.storage_root()

      record =
        build_test(%{
          response_body_file_path:
            Path.join(root, "gone-#{System.unique_integer([:positive])}.txt")
        })

      assert ResponseDiffer.response_body(record) == nil
    end

    test "response_body/1 returns nil when no body is stored" do
      assert ResponseDiffer.response_body(build_test(%{})) == nil
    end

    test "request_body/1 returns the inline text body" do
      assert ResponseDiffer.request_body(%{request_text_body: ~s({"a":1})}) == ~s({"a":1})
    end

    test "request_body/1 returns the inline binary body" do
      assert ResponseDiffer.request_body(%{request_text_body: nil, request_binary_body: <<9>>}) ==
               <<9>>
    end

    test "request_body/1 reads a file-backed body" do
      path = stored_body_file!("posted payload")

      record = %{
        request_text_body: nil,
        request_binary_body: nil,
        request_body_file_path: path
      }

      assert ResponseDiffer.request_body(record) == "posted payload"
    end

    test "request_body/1 returns nil for a missing file without raising" do
      root = ReactiveProxy.BodyStorage.storage_root()

      record = %{
        request_text_body: nil,
        request_binary_body: nil,
        request_body_file_path: Path.join(root, "gone-#{System.unique_integer([:positive])}.txt")
      }

      assert ResponseDiffer.request_body(record) == nil
    end

    test "request_body/1 returns nil when no body is stored" do
      assert ResponseDiffer.request_body(%{request_text_body: nil}) == nil
    end
  end
end
