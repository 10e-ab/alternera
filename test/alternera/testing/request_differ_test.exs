defmodule Alternera.Testing.RequestDifferTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Alternera.Testing.MessageDiffer
  alias Alternera.Testing.RequestDiffer

  @marker Alternera.DataRedactor.redacted_value()

  defp request(attrs \\ %{}) do
    Map.merge(
      %{
        method: "POST",
        url: "https://erp.internal/orders?dry=1&tag=a",
        request_headers: %{"Content-Type" => "application/json", "Accept" => "*/*"},
        request_text_body: ~s({"sku":"KB-204","quantity":2}),
        request_storage_type: :inline_text,
        request_content_type: "application/json"
      },
      attrs
    )
  end

  defp body(json), do: request(%{request_text_body: json})
  defp headers(headers), do: request(%{request_headers: headers})

  defp found(diff), do: Enum.map(diff.differences, &{&1.part, &1.name, &1.change})
  defp gaps(diff), do: Enum.map(diff.not_comparable, &{&1.part, &1.name, &1.reason})

  describe "what counts as the same" do
    test "query order, JSON key order, header name case and URL spelling" do
      old = request(%{url: "https://erp.internal/a%7Eb%2fc?dry=1&tag=a%20b"})

      new =
        request(%{
          url: "HTTPS://ERP.internal:443/a~b%2Fc?tag=a+b&dry=1",
          request_headers: %{"content-type" => "application/json", "accept" => ["*/*"]},
          request_text_body: ~s({ "quantity": 2.0, "sku": "KB-204" })
        })

      assert %{result: :same, differences: [], not_comparable: []} = RequestDiffer.diff(old, new)
    end

    test "an empty path is the root" do
      assert RequestDiffer.diff(
               request(%{url: "http://a.test"}),
               request(%{url: "http://a.test:80/"})
             ).result == :same
    end

    test "the headers of Alternera, the trace, the correlation and the connection" do
      old = headers(%{"X-Client-Request-Id" => "1", "Traceparent" => "a", "Date" => "x"})

      new =
        headers(%{
          "x-client-request-id" => "2",
          "ALTERNERA-MIGRATION-SEQ" => "3",
          "Alternera-Depth" => "1",
          "tracestate" => "b",
          "Connection" => "close, X-Hop",
          "X-Hop" => "1",
          "Transfer-Encoding" => "chunked",
          "Content-Length" => "9"
        })

      opts = [correlation_header: "X-Client-Request-Id"]
      assert RequestDiffer.diff(old, new, opts).result == :same
      assert found(RequestDiffer.diff(old, new)) == [{:header, "x-client-request-id", :changed}]
    end

    test "a Host header that repeats the URL, not one that contradicts it" do
      plain = headers(%{})
      assert RequestDiffer.diff(plain, headers(%{"Host" => "ERP.internal:443"})).result == :same

      assert found(RequestDiffer.diff(plain, headers(%{"Host" => "other"}))) ==
               [{:header, "host", :added}]
    end

    test "the head is the sender's, before a pipeline changed it" do
      changed =
        request(%{
          method: "PUT",
          original_request: %{
            "method" => "POST",
            "url" => request().url,
            "headers" => request().request_headers
          }
        })

      assert RequestDiffer.diff(request(), changed).result == :same
    end
  end

  describe "differences" do
    test "method, scheme, host, port and path" do
      new = request(%{method: "PUT", url: "http://crm.internal:8080/other?dry=1&tag=a"})

      assert found(RequestDiffer.diff(request(), new)) == [
               {:method, nil, :changed},
               {:url, "scheme", :changed},
               {:url, "host", :changed},
               {:url, "path", :changed}
             ]
    end

    test "query parameters by name, repeats counted" do
      old = request(%{url: "https://a.test/?keep=1&id=1&id=2&gone=x"})
      new = request(%{url: "https://a.test/?id=2&id=1&id=1&keep=2&more="})
      diff = RequestDiffer.diff(old, new)

      assert found(diff) == [
               {:query, "gone", :removed},
               {:query, "id", :changed},
               {:query, "keep", :changed},
               {:query, "more", :added}
             ]

      assert %{old: ["1", "2"], new: ["1", "1", "2"]} = Enum.at(diff.differences, 1)
    end

    test "a query that is not valid percent-encoding is compared as sent" do
      old = request(%{url: "https://a.test/?q=100%"})
      assert RequestDiffer.diff(old, old).result == :same

      assert found(RequestDiffer.diff(old, request(%{url: "https://a.test/?q=100"}))) ==
               [{:query, "q", :changed}]
    end

    test "a request header that only starts like a volatile one" do
      assert found(RequestDiffer.diff(headers(%{"Agent-Id" => "7"}), headers(%{}))) ==
               [{:header, "agent-id", :removed}]
    end

    test "JSON fields one by one, with their values" do
      diff =
        RequestDiffer.diff(
          body(~s({"a":{"b":1,"c":2},"d":null})),
          body(~s({"a":{"b":"1"},"e":[]}))
        )

      assert found(diff) == [
               {:body, "$.a.b", :changed},
               {:body, "$.a.c", :removed},
               {:body, "$.d", :removed},
               {:body, "$.e", :added}
             ]

      assert %{old: 1, new: "1"} = hd(diff.differences)
    end

    test "an inserted item does not shift the others, and keys hold no index" do
      old = body(~s([{"id":1,"p":1},{"id":2,"p":1},{"id":3,"p":1}]))
      new = body(~s([{"id":0,"p":1},{"id":1,"p":1},{"id":2,"p":1},{"id":3,"p":9}]))
      diff = RequestDiffer.diff(old, new)

      assert found(diff) == [{:body, "$[0]", :added}, {:body, "$[2].p", :changed}]
      assert Enum.map(diff.differences, & &1.key) == ["body|$[]|added", "body|$[].p|changed"]
    end

    test "a long array with changes throughout is lined up by position" do
      old = Enum.to_list(1..1_500)
      new = Enum.map(old, &(&1 + 5_000))
      diff = RequestDiffer.diff(body(Jason.encode!(old)), body(Jason.encode!(new)))
      assert length(diff.differences) == 1_500
      assert diff.differences |> Enum.map(& &1.key) |> Enum.uniq() == ["body|$[]|changed"]
    end

    test "a body on one side only" do
      none = request(%{request_text_body: nil, request_storage_type: nil, request_body_size: 0})
      assert found(RequestDiffer.diff(request(), none)) == [{:body, nil, :removed}]
      assert found(RequestDiffer.diff(none, request())) == [{:body, nil, :added}]
      assert RequestDiffer.diff(none, none).result == :same
    end

    test "XML and form bodies are one text difference" do
      xml = &request(%{request_text_body: &1, request_content_type: "text/xml"})
      diff = RequestDiffer.diff(xml.("<a>\n<b>1</b>\n</a>"), xml.("<a>\n<b>2</b>\n</a>"))
      assert [%{part: :body, name: nil, diff: text}] = diff.differences
      assert text =~ "- <b>1</b>\n+ <b>2</b>"

      form =
        &request(%{
          request_text_body: &1,
          request_content_type: "application/x-www-form-urlencoded"
        })

      assert [%{diff: "- a=1\n+ a=2"}] =
               RequestDiffer.diff(form.("a=1"), form.("a=2")).differences
    end

    test "a binary body that changed is a difference" do
      binary =
        &request(%{
          request_text_body: nil,
          request_binary_body: &1,
          request_storage_type: :inline_binary,
          request_content_type: "application/octet-stream"
        })

      assert RequestDiffer.diff(binary.(<<255, 1>>), binary.(<<255, 1>>)).result == :same
      assert RequestDiffer.diff(binary.(<<255, 1>>), binary.(<<255, 2>>)).result == :different
    end

    test "bodies whose types or encodings disagree" do
      xml = request(%{request_text_body: "<a>1</a>", request_content_type: "text/xml"})
      untyped = request(%{request_text_body: "<a>2</a>", request_content_type: nil})
      untyped = %{untyped | request_headers: %{}}
      assert {:body, nil, :changed} in found(RequestDiffer.diff(xml, untyped))

      octets =
        &request(%{
          request_text_body: nil,
          request_binary_body: &1,
          request_storage_type: :inline_binary,
          request_content_type: "application/octet-stream"
        })

      assert found(RequestDiffer.diff(octets.("abc"), octets.(<<255, 1>>))) ==
               [{:body, nil, :changed}]
    end

    test "10.0 and 10 are one number, in arrays too" do
      assert found(RequestDiffer.diff(body("[1.0,2.0,3.0]"), body("[0,1,2,3]"))) ==
               [{:body, "$[0]", :added}]

      assert found(RequestDiffer.diff(body("[1.5]"), body("[1]"))) == [{:body, "$[0]", :changed}]
    end

    test "a body of another kind" do
      xml = request(%{request_text_body: "<a/>", request_content_type: "application/xml"})
      assert found(RequestDiffer.diff(request(), xml)) == [{:body, nil, :changed}]
    end

    test "JSON that does not decode is compared as text and logged" do
      Logger.put_module_level(MessageDiffer, :warning)
      on_exit(fn -> Logger.delete_module_level(MessageDiffer) end)

      log =
        capture_log(fn ->
          assert found(RequestDiffer.diff(request(), body("{oops"))) == [{:body, nil, :changed}]
        end)

      assert log =~ "does not decode"
    end
  end

  describe "not comparable" do
    test "a body cut at recording, also when both starts are equal" do
      cut = request(%{request_is_truncated: true, request_body_size: 100_000})
      diff = RequestDiffer.diff(cut, cut)
      assert diff.result == :not_comparable
      assert gaps(diff) == [{:body, nil, :truncated}]
      assert gaps(RequestDiffer.diff(request(), cut)) == [{:body, nil, :truncated}]
    end

    test "a body that was lost" do
      lost = request(%{request_storage_type: :capture_failed, request_text_body: nil})
      assert gaps(RequestDiffer.diff(lost, request())) == [{:body, nil, :capture_failed}]
    end

    test "a redacted header, parameter or field, equal markers too" do
      redacted =
        request(%{
          url: "https://erp.internal/orders?dry=1&tag=#{@marker}",
          request_headers: Map.put(request().request_headers, "Authorization", @marker),
          request_text_body: ~s({"sku":"KB-204","quantity":2,"items":[{"pin":"#{@marker}"}]})
        })

      diff = RequestDiffer.diff(redacted, redacted)
      assert diff.result == :not_comparable
      assert diff.differences == []

      assert gaps(diff) == [
               {:query, "tag", :redacted},
               {:header, "authorization", :redacted},
               {:body, "$.items[0].pin", :redacted}
             ]
    end

    test "a redacted value against a real one, but a missing one is a difference" do
      redacted = headers(%{"Authorization" => @marker})

      assert gaps(RequestDiffer.diff(redacted, headers(%{"Authorization" => "Bearer x"}))) ==
               [{:header, "authorization", :redacted}]

      assert RequestDiffer.diff(redacted, headers(%{})).result == :different
    end

    test "a redacted value in a text body" do
      text = request(%{request_text_body: "pw=#{@marker}", request_content_type: "text/plain"})
      assert gaps(RequestDiffer.diff(text, text)) == [{:body, nil, :redacted}]
    end

    test "a text body with a redacted value still shows what else changed" do
      xml = &request(%{request_text_body: &1, request_content_type: "text/xml"})
      old = xml.("<a>\n<p>#{@marker}</p>\n<k/>\n<b>1</b>\n</a>")

      changed = RequestDiffer.diff(old, xml.("<a>\n<p>#{@marker}</p>\n<k/>\n<b>2</b>\n</a>"))
      assert changed.result == :different
      assert found(changed) == [{:body, nil, :changed}]
      assert gaps(changed) == [{:body, nil, :redacted}]

      # The other side's value may be the redacted one.
      unknown = RequestDiffer.diff(old, xml.("<a>\n<p>secret</p>\n<k/>\n<b>1</b>\n</a>"))
      assert unknown.result == :not_comparable
      assert unknown.differences == []
    end

    test "a redacted text body of another kind" do
      xml = request(%{request_text_body: "<a>#{@marker}</a>", request_content_type: "text/xml"})
      diff = RequestDiffer.diff(request(), xml)
      assert {found(diff), gaps(diff)} == {[{:body, nil, :changed}], [{:body, nil, :redacted}]}
    end

    test "a known difference wins over what could not be compared" do
      cut = request(%{method: "PUT", request_is_truncated: true, request_body_size: 100_000})
      assert %{result: :different, not_comparable: [_]} = RequestDiffer.diff(request(), cut)
    end
  end

  describe "ignore rules" do
    test "cover fields, headers and gaps, and leave the difference in the list" do
      rules = %{
        "body" => %{"ignored_field_patterns" => [%{"path" => "$.sent"}, %{"path" => "$.pin"}]},
        "headers" => %{"ignored" => [%{"name" => "User-Agent"}, %{"name" => "authorization"}]}
      }

      old =
        request(%{
          request_headers: %{"User-Agent" => "Mule", "Authorization" => @marker},
          request_text_body: ~s({"sent":1,"pin":"#{@marker}"})
        })

      new =
        request(%{
          request_headers: %{"User-Agent" => "Alternera", "Authorization" => @marker},
          request_text_body: ~s({"sent":2,"pin":"#{@marker}"})
        })

      diff = RequestDiffer.diff(old, new, rules: rules)
      assert diff.result == :same
      assert diff.not_comparable == []

      assert Enum.map(diff.differences, &{&1.name, &1.ignored?}) ==
               [{"user-agent", true}, {"$.sent", true}]
    end

    test "each blanket body rule covers its own kind of change" do
      old = body(~s({"v":1,"gone":1,"l":[1]}))
      new = body(~s({"v":2,"l":[1,2]}))

      ignored = fn rule ->
        RequestDiffer.diff(old, new, rules: %{"body" => %{rule => true}}).differences
        |> Enum.filter(& &1.ignored?)
        |> Enum.map(& &1.name)
      end

      assert ignored.("ignore_value_changes") == ["$.v"]
      assert ignored.("ignore_structural_changes") == ["$.gone"]
      assert ignored.("ignore_array_length_changes") == ["$.l[1]"]
      assert ignored.("ignore_all") == ["$.gone", "$.l[1]", "$.v"]
    end

    test "a rule for a nested field does not cover a top-level one of that name" do
      rules = %{"body" => %{"ignored_field_patterns" => [%{"path" => "$.order.id"}]}}

      assert RequestDiffer.diff(body(~s({"id":1})), body(~s({"id":2})), rules: rules).result ==
               :different

      nested = &body(~s({"order":{"id":#{&1}}}))
      assert RequestDiffer.diff(nested.(1), nested.(2), rules: rules).result == :same
    end

    test "an ignored field in each item does not keep items from lining up" do
      rules = %{"body" => %{"ignored_field_patterns" => [%{"path" => "$.lines[].ts"}]}}
      old = body(~s({"lines":[{"sku":"A","ts":1},{"sku":"B","ts":2}]}))
      new = body(~s({"lines":[{"sku":"X","ts":7},{"sku":"A","ts":8},{"sku":"B","ts":9}]}))
      diff = RequestDiffer.diff(old, new, rules: rules)

      assert Enum.map(diff.differences, &{&1.name, &1.change, &1.ignored?}) == [
               {"$.lines[0]", :added, false},
               {"$.lines[0].ts", :changed, true},
               {"$.lines[1].ts", :changed, true}
             ]
    end

    test "a text body goes by the text rules" do
      text = &request(%{request_text_body: &1, request_content_type: "text/plain"})
      rules = %{"body" => %{"ignored_text_line_patterns" => [%{"regex" => "^at "}]}}
      assert RequestDiffer.diff(text.("x\nat 1"), text.("x\nat 2"), rules: rules).result == :same

      assert RequestDiffer.diff(text.("x\nat 1"), text.("y\nat 2"), rules: rules).result ==
               :different
    end
  end
end
