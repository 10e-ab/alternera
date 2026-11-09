defmodule AlterneraProxyWeb.PipelinesLive.FlowRequestTest do
  @moduledoc """
  The request typed over the recorded one in the flow's Preview
  (`FlowRequest`), above all its masking rule: text left as the viewer was
  shown it must never replace the raw value, and the raw value must never
  be in what the form draws.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.PipelinesLive.FlowInputs
  alias AlterneraProxyWeb.PipelinesLive.FlowRequest

  @raw_token "Bearer raw-secret"
  @masked "••••••••"

  # A base as `base/3` builds it for a viewer shown `authorization` masked.
  defp base(overrides \\ %{}) do
    Map.merge(
      %{
        raw: %{
          method: "GET",
          url: "https://a.example.com/p?key=k-secret",
          body: "{\"password\":\"pw-secret\"}",
          headers: %{
            "authorization" => @raw_token,
            "accept" => "text/plain",
            "x-many" => ["a", "b"]
          }
        },
        shown: %{
          url: "https://a.example.com/p?key=#{@masked}",
          headers: [
            %{"name" => "accept", "value" => "text/plain"},
            %{"name" => "authorization", "value" => @masked},
            %{"name" => "x-many", "value" => "a, b"}
          ],
          body: "{\"password\":\"#{@masked}\"}"
        },
        body_note: nil,
        masking: %{
          permitted: false,
          scope: nil,
          tenant_id: nil,
          open: MapSet.new(),
          stored: MapSet.new(),
          headers: ["authorization"],
          query: []
        }
      },
      overrides
    )
  end

  defp posted(base, change) do
    FlowRequest.new() |> FlowRequest.change(as_form(base)) |> FlowRequest.change(change)
  end

  # Every field, as the form posts them on any change.
  defp as_form(base) do
    rows = for {row, at} <- Enum.with_index(base.shown.headers), into: %{}, do: {"#{at}", row}

    Map.merge(
      %{"method" => "GET", "url" => base.shown.url, "headers" => rows},
      if(base.shown.body, do: %{"body" => base.shown.body}, else: %{})
    )
  end

  defp header_rows(base, fun) do
    %{
      "headers" =>
        Map.new(Enum.with_index(fun.(base.shown.headers)), &{"#{elem(&1, 1)}", elem(&1, 0)})
    }
  end

  describe "base/3" do
    test "a viewer's masked values are what it shows; the raw head stays apart" do
      exchange = %{
        id: "e",
        method: "POST",
        url: "https://a.example.com/p",
        request_headers: %{"x-list" => ["one", "two"], "accept" => "*/*"},
        request_body_storage_type: :none
      }

      base = FlowRequest.base({:ok, exchange}, nil, nil)

      assert base.raw.method == "POST"
      assert base.shown.url == "https://a.example.com/p"
      assert %{"name" => "x-list", "value" => "one, two"} in base.shown.headers
      assert base.raw.headers["x-list"] == ["one", "two"]
    end

    test "no exchange, no base" do
      assert FlowRequest.base(:gone, nil, nil) == nil
      assert FlowRequest.base(:error, nil, nil) == nil
    end

    test "a body is offered when it is text of at most 256 KiB" do
      text = %{request_text_body: "hello", request_body_storage_type: :database}
      assert %{shown: %{body: "hello"}, body_note: nil} = with_body(text)
    end

    test "a body too large is not offered" do
      large = String.duplicate("a", 256 * 1024 + 1)

      assert %{shown: %{body: nil}, body_note: note} =
               with_body(%{request_text_body: large, request_body_storage_type: :database})

      assert note =~ "256 KiB"
    end

    test "a body of exactly the limit is offered" do
      limit = String.duplicate("a", 256 * 1024)

      assert %{shown: %{body: ^limit}, body_note: nil} =
               with_body(%{request_text_body: limit, request_body_storage_type: :database})
    end

    test "a body that is not text is not offered" do
      assert %{shown: %{body: nil}, body_note: "The body is not text."} =
               with_body(%{
                 request_text_body: <<0, 255, 1>>,
                 request_body_storage_type: :database
               })
    end

    defp with_body(fields),
      do:
        FlowRequest.base(
          {:ok,
           Map.merge(%{id: "e", method: "POST", url: "http://a/", request_headers: %{}}, fields)},
          nil,
          nil
        )
  end

  describe "the masking rule" do
    test "the whole form posted back as shown sends nothing" do
      base = base()
      assert FlowRequest.values(base, posted(base, %{})) == %{}
      refute FlowRequest.edited?(%{request_base: base, edit: %{request: posted(base, %{})}})
    end

    test "a masked header left alone keeps its raw value when another changes" do
      base = base()

      request =
        posted(
          base,
          header_rows(base, fn rows ->
            Enum.map(rows, fn
              %{"name" => "accept"} = row -> %{row | "value" => "text/html"}
              row -> row
            end)
          end)
        )

      assert %{headers: headers} = FlowRequest.values(base, request)
      assert headers["authorization"] == @raw_token
      assert headers["accept"] == "text/html"
      assert headers["x-many"] == ["a", "b"]
    end

    test "a masked header changed uses what was typed" do
      base = base()

      request =
        posted(
          base,
          header_rows(base, fn rows ->
            Enum.map(rows, fn
              %{"name" => "authorization"} = row -> %{row | "value" => "Bearer mine"}
              row -> row
            end)
          end)
        )

      assert FlowRequest.values(base, request).headers["authorization"] == "Bearer mine"
    end

    test "a removed row drops the header" do
      base = base()
      {:ok, request} = FlowRequest.remove_header(base, FlowRequest.new(), 1)

      headers = FlowRequest.values(base, request).headers
      refute Map.has_key?(headers, "authorization")
      assert headers["accept"] == "text/plain"
    end

    test "a header the viewer is not shown stays as recorded" do
      base = base()
      raw = Map.put(base.raw.headers, "x-hidden", "kept")
      base = put_in(base.raw.headers, raw)

      request = %{FlowRequest.new() | headers: [%{"name" => "x-new", "value" => "1"}]}

      assert FlowRequest.values(base, request).headers == %{"x-hidden" => "kept", "x-new" => "1"}
    end

    test "an unchanged URL with a masked query is not sent" do
      base = base()
      refute Map.has_key?(FlowRequest.values(base, posted(base, %{})), :url)
    end

    test "a changed URL is sent as typed" do
      base = base()
      request = posted(base, %{"url" => " https://b.example.com/q "})
      assert FlowRequest.values(base, request).url == "https://b.example.com/q"
    end

    test "an unchanged body with a masked value is not sent, CRLF or not" do
      base = base(%{shown: %{base().shown | body: "a\r\nb"}})
      assert FlowRequest.values(base, posted(base, %{"body" => "a\nb"})) == %{}
    end

    test "a masked body typed over runs as typed, its mask text included" do
      base = base()
      typed = "{\"password\":\"#{@masked}\",\"more\":1}"

      assert FlowRequest.values(base, posted(base, %{"body" => typed})).body == typed
    end

    test "a changed body is sent, an emptied one too" do
      base = base()
      assert FlowRequest.values(base, posted(base, %{"body" => "new"})).body == "new"
      assert FlowRequest.values(base, posted(base, %{"body" => ""})).body == ""
    end

    test "fields/2 draws the shown values, never the raw ones" do
      fields = FlowRequest.fields(base(), FlowRequest.new())
      refute inspect(fields) =~ "raw-secret"

      assert %{"name" => "authorization", "value" => @masked, "masked" => "masked"} =
               Enum.find(fields.headers, &(&1["name"] == "authorization"))
    end
  end

  # The form as posted with header `name`'s value typed over.
  defp header_typed(base, name, value) do
    rows =
      for {row, at} <- Enum.with_index(base.shown.headers), into: %{} do
        {"#{at}", if(row["name"] == name, do: %{row | "value" => value}, else: row)}
      end

    posted(base, %{"headers" => rows})
  end

  describe "a masked header typed over" do
    test "for a viewer who may not see it, the recorded value counts as a change" do
      # Typing the secret itself must not read as \"no change\": that would
      # confirm a guess.
      base = base()
      values = FlowRequest.values(base, header_typed(base, "authorization", @raw_token))
      assert values.headers["authorization"] == @raw_token

      assert FlowRequest.values(base, header_typed(base, "authorization", "a guess")).headers[
               "authorization"
             ] == "a guess"
    end

    test "for a viewer who may see it, the recorded value left as revealed is no change" do
      base = put_in(base().masking.permitted, true)
      assert FlowRequest.values(base, header_typed(base, "authorization", @raw_token)) == %{}
    end
  end

  describe "an edited URL or body that keeps a masked part" do
    # The shown text as `base/3` masks it, with the real token.
    defp masked_base do
      token = AlterneraProxy.DataMasker.mask_value()

      base(%{
        shown: %{
          base().shown
          | url: "https://a.example.com/p?key=#{token}",
            body: "{\"password\":\"#{token}\"}"
        }
      })
    end

    test "runs with the recorded value where the token stood" do
      base = masked_base()
      token = AlterneraProxy.DataMasker.mask_value()

      url =
        FlowRequest.values(base, posted(base, %{"url" => "https://a.example.com/q?key=#{token}"})).url

      assert url == "https://a.example.com/q?key=k-secret"

      body =
        FlowRequest.values(
          base,
          posted(base, %{"body" => "{\"password\":\"#{token}\",\"qty\":2}"})
        ).body

      assert body == "{\"password\":\"pw-secret\",\"qty\":2}"
    end

    test "runs as typed when the tokens no longer line up" do
      base = masked_base()
      token = AlterneraProxy.DataMasker.mask_value()
      typed = "https://a.example.com/q?key=#{token}&other=#{token}"
      assert FlowRequest.values(base, posted(base, %{"url" => typed})).url == typed
    end
  end

  describe "values/2" do
    test "a body the form does not offer is never sent" do
      base = base(%{shown: %{base().shown | body: nil}, body_note: "The body is not text."})
      assert FlowRequest.values(base, posted(base, %{"body" => "sneaked"})) == %{}
    end

    test "the method is trimmed and upcased; a blank or the recorded one is ignored" do
      base = base()
      assert FlowRequest.values(base, posted(base, %{"method" => " post "})).method == "POST"
      assert FlowRequest.values(base, posted(base, %{"method" => "  "})) == %{}
      assert FlowRequest.values(base, posted(base, %{"method" => "get"})) == %{}
    end

    test "header names are trimmed and lowercased, blank-named rows dropped" do
      base = base()

      rows = fn rows ->
        rows ++ [%{"name" => " X-New ", "value" => "1"}, %{"name" => "  ", "value" => "lost"}]
      end

      headers = FlowRequest.values(base, posted(base, header_rows(base, rows))).headers

      assert headers["x-new"] == "1"
      refute Map.has_key?(headers, "  ")
      refute Map.has_key?(headers, "")
    end

    test "an empty row added changes nothing" do
      base = base()
      assert FlowRequest.values(base, FlowRequest.add_header(base, FlowRequest.new())) == %{}
    end

    test "no base, nothing" do
      assert FlowRequest.values(nil, FlowRequest.new()) == %{}
    end
  end

  describe "url_note/2" do
    test "a URL with no scheme or host keeps the recorded one and says so" do
      base = base()

      for typed <- ["/only/a/path", "a.example.com/p", ""] do
        request = posted(base, %{"url" => typed})

        refute Map.has_key?(FlowRequest.values(base, request), :url)
        assert FlowRequest.url_note(base, request) == "Not a full URL: the recorded URL runs."
      end
    end

    test "says nothing of a full URL or the recorded one" do
      base = base()
      assert FlowRequest.url_note(base, FlowRequest.new()) == nil
      assert FlowRequest.url_note(base, posted(base, %{})) == nil
      assert FlowRequest.url_note(base, posted(base, %{"url" => "http://b/"})) == nil
    end
  end

  describe "remove_header/3" do
    test "an index that is none is refused" do
      for index <- ["9", "-1", "x", nil] do
        assert FlowRequest.remove_header(base(), FlowRequest.new(), index) == :error
      end
    end
  end

  describe "FlowInputs.edited?/1" do
    defp preview(edit) do
      %{request_base: base(), edit: Map.merge(FlowInputs.new(), edit)}
    end

    test "nothing typed is not an edit, nor is the sampling or a run on the whole body" do
      refute FlowInputs.edited?(preview(%{}))
      refute FlowInputs.edited?(preview(%{full?: true}))

      refute FlowInputs.edited?(preview(%{sampling: %{enabled: false, max_items: 1, max_kb: 1}}))
    end

    test "each thing that changes the run is" do
      assert FlowInputs.edited?(preview(%{inputs: %{start: %{"a" => "1"}, inner: %{}}}))
      assert FlowInputs.edited?(preview(%{call: %{"a" => "1"}}))
      assert FlowInputs.edited?(preview(%{as_call: false}))
      assert FlowInputs.edited?(preview(%{context: []}))
      assert FlowInputs.edited?(preview(%{request: %{FlowRequest.new() | method: "POST"}}))
    end

    test "nothing to preview is no edit" do
      refute FlowInputs.edited?(nil)
      refute FlowInputs.edited?(:none)
    end
  end
end
