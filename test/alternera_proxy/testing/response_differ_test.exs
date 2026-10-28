defmodule AlterneraProxy.Testing.ResponseDifferTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AlterneraProxy.Testing.ResponseDiffer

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

  # The body diff and summary are only reachable through `generate_diff/3`.
  # Both fixtures default to status 200 and one content type, so the
  # comparison always reaches the body.
  defp body_diff(test, exchange), do: ResponseDiffer.generate_diff(test, exchange).response_diff

  defp diff_summary(test, exchange),
    do: ResponseDiffer.generate_diff(test, exchange).diff_summary

  describe "line alignment (Myers)" do
    test "a removed line does not shift the remainder into false changes" do
      # The classic regression: index-based comparison reported every line after
      # a deletion as changed, turning one removed key into hundreds of edits.
      old = ~s({"data":{"count":99,"languages":[{"language":"ab"},{"language":"ace"}]}})
      new = ~s({"data":{"languages":[{"language":"ab"},{"language":"ace"}]}})

      diff =
        body_diff(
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
        body_diff(
          build_test(%{response_text_body: old, response_content_type: "text/plain"}),
          build_exchange(%{response_text_body: new, response_content_type: "text/plain"})
        )

      assert changed_lines(diff) == ["+ INSERTED"]
    end

    test "emits removals before insertions for a changed line" do
      diff =
        body_diff(
          build_test(%{response_text_body: "a\nb\nc", response_content_type: "text/plain"}),
          build_exchange(%{response_text_body: "a\nB\nc", response_content_type: "text/plain"})
        )

      assert changed_lines(diff) == ["- b", "+ B"]
    end

    test "identical bodies produce no changed lines" do
      body = "alpha\nbeta\ngamma"

      diff =
        body_diff(
          build_test(%{response_text_body: body, response_content_type: "text/plain"}),
          build_exchange(%{response_text_body: body, response_content_type: "text/plain"})
        )

      assert changed_lines(diff) == []
    end

    test "text summary counts only the real insertion" do
      old = "alpha\nbeta\ngamma\ndelta"
      new = "alpha\nbeta\nINSERTED\ngamma\ndelta"

      summary =
        diff_summary(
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
        diff_summary(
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
        body_diff(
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
        body_diff(
          test,
          build_exchange(%{response_text_body: body, response_content_type: "text/plain"})
        )

      assert changed_lines(diff) == []

      summary =
        diff_summary(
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
        diff_summary(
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

  describe "body diff - JSON" do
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

      diff = body_diff(test, exchange)

      assert is_binary(diff)
      # Should show the name change
      assert String.contains?(diff, "Alice") or String.contains?(diff, "Bob")
    end

    test "handles identical JSON bodies" do
      body = ~s({"key":"value"})
      test = build_test(%{response_text_body: body, response_content_type: "application/json"})

      exchange =
        build_exchange(%{response_text_body: body, response_content_type: "application/json"})

      diff = body_diff(test, exchange)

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

      diff = body_diff(test, exchange)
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

      diff = body_diff(test, exchange)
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

      diff = body_diff(test, exchange)
      assert String.contains?(diff, "b")
    end
  end

  describe "JSON key order" do
    test "diff_bodies/3 keeps each object's keys in the body's order" do
      before = ~s({"zeta":1,"alpha":{"y":1,"b":2}})
      after_body = ~s({"zeta":1,"alpha":{"y":1,"b":3},"mid":true})

      lines =
        before
        |> ResponseDiffer.diff_bodies(after_body, "application/json")
        |> String.split("\n")
        |> Enum.map(&String.trim_leading(&1, " "))

      index = fn text -> Enum.find_index(lines, &String.contains?(&1, text)) end

      assert index.(~s("zeta")) < index.(~s("alpha"))
      assert index.(~s("y")) < index.(~s("b": 3))
      assert index.(~s("alpha")) < index.(~s("mid"))
    end

    test "the staleness review still sorts keys, so a reordering is no change" do
      test =
        build_test(%{
          response_text_body: ~s({"b":1,"a":2}),
          response_content_type: "application/json"
        })

      exchange =
        build_exchange(%{
          response_text_body: ~s({"a":2,"b":1}),
          response_content_type: "application/json"
        })

      refute body_diff(test, exchange) =~ ~r/^[+-] /m
    end
  end

  describe "body diff - text" do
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

      diff = body_diff(test, exchange)
      assert String.contains?(diff, "line two") or String.contains?(diff, "line three")
    end

    test "handles nil bodies gracefully" do
      test = build_test(%{response_text_body: nil, response_content_type: "text/plain"})

      exchange =
        build_exchange(%{response_text_body: "new content", response_content_type: "text/plain"})

      diff = body_diff(test, exchange)
      assert is_binary(diff)
    end
  end

  describe "body diff - binary" do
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

      diff = body_diff(test, exchange)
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

      diff = body_diff(test, exchange)
      assert String.contains?(diff, "changed")
      assert String.contains?(diff, "SHA256")
    end
  end

  describe "diff summary - JSON" do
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

      summary = diff_summary(test, exchange)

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

      summary = diff_summary(test, exchange)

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

      summary = diff_summary(test, exchange)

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

      summary = diff_summary(test, exchange)

      # Falls back to zero counts when JSON parsing fails
      assert summary.content_type == "json"
      assert summary.fields_added == 0
    end
  end

  describe "diff summary - text" do
    test "returns text content type" do
      test = build_test(%{response_text_body: "a\nb", response_content_type: "text/plain"})

      exchange =
        build_exchange(%{response_text_body: "a\nc", response_content_type: "text/plain"})

      summary = diff_summary(test, exchange)

      assert summary.content_type == "text"
      assert summary.total_changes > 0
    end
  end

  describe "diff summary - binary" do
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

      summary = diff_summary(test, exchange)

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

    test "excludes alternera-proxy- prefixed headers" do
      result =
        ResponseDiffer.generate_diff(
          build_test(%{
            response_headers: %{"alternera-proxy-test-id" => "abc"}
          }),
          build_exchange(%{
            response_headers: %{"alternera-proxy-test-id" => "xyz"}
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

      summary = diff_summary(test, exchange)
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

      summary = diff_summary(test, exchange)
      assert summary.content_type == "xml"
    end

    test "handles nil content types (falls to binary)" do
      test = build_test(%{response_text_body: "data", response_content_type: nil})
      exchange = build_exchange(%{response_text_body: "data2", response_content_type: nil})

      summary = diff_summary(test, exchange)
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

      diff = body_diff(test, exchange)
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
      diff = body_diff(test, exchange)
      assert is_binary(diff)
    end
  end

  describe "response_body/1 and request_body/1" do
    # File-backed bodies must live inside the storage root or BodyStorage
    # refuses the read.
    defp stored_body_file!(content) do
      root = AlterneraProxy.BodyStorage.storage_root()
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
      root = AlterneraProxy.BodyStorage.storage_root()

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
      root = AlterneraProxy.BodyStorage.storage_root()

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

  describe "diff_bodies/3" do
    test "JSON is pretty-printed before the line diff" do
      diff = ResponseDiffer.diff_bodies(~s({"a":1,"b":2}), ~s({"a":1,"b":3}), "application/json")
      lines = String.split(diff, "\n")
      assert ~s(-   "b": 2) in lines
      assert ~s(+   "b": 3) in lines
      assert ~s(    "a": 1,) in lines
    end

    test "text is diffed by line, and an unknown type that is UTF-8 counts as text" do
      assert ResponseDiffer.diff_bodies("one\ntwo", "one\nthree", "text/plain") ==
               "  one\n- two\n+ three"

      assert ResponseDiffer.diff_bodies("x", "y", nil) == "- x\n+ y"
    end

    test "unchanged bodies have no change lines; binary content is summarised" do
      refute ResponseDiffer.diff_bodies("same", "same", "text/plain") =~ ~r/^[+-] /m
      assert ResponseDiffer.diff_bodies(<<0, 255>>, <<1, 255>>, nil) =~ "Binary content changed"
    end

    test "JSON wrapped one level deeper keeps the old lines and shows only what was added" do
      items = ~s([{"id":1,"name":"Item 1"},{"id":2,"name":"Item 2"}])
      diff = ResponseDiffer.diff_bodies(items, ~s([{"lt":"res"},#{items}]), "application/json")

      assert diff ==
               Enum.join(
                 [
                   "  [",
                   "+   {",
                   ~s(+     "lt": "res"),
                   "+   },",
                   "+   [",
                   "      {",
                   ~s(        "id": 1,),
                   ~s(        "name": "Item 1"),
                   "      },",
                   "      {",
                   ~s(        "id": 2,),
                   ~s(        "name": "Item 2"),
                   "      }",
                   "    ]",
                   "+ ]"
                 ],
                 "\n"
               )
    end

    test "an element added to a JSON array is one block, not split across elements" do
      diff =
        ResponseDiffer.diff_bodies(
          ~s([{"id":1},{"id":2}]),
          ~s([{"id":0},{"id":1},{"id":2}]),
          "application/json"
        )

      assert diff ==
               Enum.join(
                 [
                   "  [",
                   "+   {",
                   ~s(+     "id": 0),
                   "+   },",
                   "    {",
                   ~s(      "id": 1),
                   "    },",
                   "    {",
                   ~s(      "id": 2),
                   "    }",
                   "  ]"
                 ],
                 "\n"
               )
    end

    test "a JSON element removed from the front is one block too" do
      diff =
        ResponseDiffer.diff_bodies(
          ~s([{"id":0},{"id":1}]),
          ~s([{"id":1}]),
          "application/json"
        )

      assert diff ==
               Enum.join(
                 [
                   "  [",
                   "-   {",
                   ~s(-     "id": 0),
                   "-   },",
                   "    {",
                   ~s(      "id": 1),
                   "    }",
                   "  ]"
                 ],
                 "\n"
               )
    end

    # The JSON diff pairs lines without their indentation and slides runs
    # of added or removed lines, so check what it must keep: the unchanged
    # and removed lines are the old body (up to indentation, since a paired
    # line is shown as the new side has it), the unchanged and added lines
    # the new body exactly.
    property "a JSON diff's lines reproduce both bodies" do
      check all({old, new} <- json_pair(), max_runs: 300) do
        old_body = Jason.encode!(old)
        new_body = Jason.encode!(new)
        diff = ResponseDiffer.diff_bodies(old_body, new_body, "application/json")
        lines = String.split(diff, "\n")

        {old_shown, new_shown} =
          Enum.reduce(lines, {[], []}, fn
            "  " <> line, {o, n} -> {[line | o], [line | n]}
            "- " <> line, {o, n} -> {[line | o], n}
            "+ " <> line, {o, n} -> {o, [line | n]}
          end)

        assert Enum.reverse(new_shown) == pretty_lines(new_body)

        assert Enum.map(Enum.reverse(old_shown), &String.trim_leading/1) ==
                 Enum.map(pretty_lines(old_body), &String.trim_leading/1)
      end
    end

    test "text keeps exact matching: a re-indented line is a change" do
      assert ResponseDiffer.diff_bodies("a\n b", "a\n  b", "text/plain") == "  a\n-  b\n+   b"
    end
  end

  defp pretty_lines(body) do
    body
    |> Jason.decode!(objects: :ordered_objects)
    |> Jason.encode!(pretty: true)
    |> String.split("\n")
  end

  # Two JSON values: unrelated, or the second built from the first (wrapped
  # in an array beside another value, an element added or dropped), which
  # is where the slide has most to do.
  defp json_pair do
    gen all(
          a <- json_value(),
          b <- json_value(),
          shape <- member_of([:unrelated, :wrapped, :prepended, :dropped])
        ) do
      case {shape, a} do
        {:unrelated, _} -> {a, b}
        {:wrapped, _} -> {a, [b, a]}
        {:prepended, list} when is_list(list) -> {list, [b | list]}
        {:dropped, [_ | rest] = list} -> {list, rest}
        _ -> {a, [a]}
      end
    end
  end

  defp json_value do
    leaf = one_of([integer(0..3), member_of(["a", "b"]), boolean(), constant(nil)])

    tree(leaf, fn child ->
      one_of([
        list_of(child, max_length: 3),
        map(list_of(tuple({member_of(~w(id name lt)), child}), max_length: 3), &Map.new/1)
      ])
    end)
  end
end
