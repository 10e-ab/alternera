defmodule AlterneraProxy.Plugin.LocationTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Plugin.JsonDoc
  alias AlterneraProxy.Plugin.JsonPath
  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Proxy.Response

  defp parse!(settings) do
    {:ok, location} = Location.parse(settings)
    location
  end

  defp view(overrides \\ %{}) do
    Map.merge(
      %{
        Location.empty_view()
        | request: %{
            headers: %{"X-User-Id" => "42", "Accept" => "a/b"},
            query_string: "page=2&tag=x&tag=y&q=a+b",
            url: "https://api.example.com/items?page=2&tag=x&tag=y&q=a+b"
          },
          request_body: ~s({"user":{"id":1},"items":[{"sku":"a"}]})
      },
      overrides
    )
  end

  describe "parse/1" do
    test "every kind, with its address" do
      assert Location.parse(%{"in" => "query", "name" => "page"}) ==
               {:ok, %{in: :query, name: "page"}}

      assert Location.parse(%{"in" => "request_headers", "name" => " X-User-Id "}) ==
               {:ok, %{in: :request_headers, name: "X-User-Id", lower: "x-user-id"}}

      assert Location.parse(%{"in" => "response_body"}) ==
               {:ok, %{in: :response_body, path: nil}}

      assert Location.parse(%{"in" => "request_body", "path" => "$.user.id"}) ==
               {:ok, %{in: :request_body, path: ["user", "id"]}}

      assert Location.parse(%{"in" => "request_body", "path" => "$"}) ==
               {:ok, %{in: :request_body, path: nil}}

      assert Location.parse(%{"in" => "vars", "name" => "order_id"}) ==
               {:ok, %{in: :vars, name: "order_id"}}
    end

    test "refuses what it cannot use" do
      assert {:error, "unknown location \"cookies\"" <> _} = Location.parse(%{"in" => "cookies"})
      assert {:error, "no location (in)"} = Location.parse(%{"name" => "x"})
      assert {:error, _} = Location.parse("request_body")
      assert {:error, "a variable needs a name"} = Location.parse(%{"in" => "vars"})

      assert {:error, "a variable needs a name"} =
               Location.parse(%{"in" => "vars", "name" => " "})

      assert {:error, "request_body takes no name"} =
               Location.parse(%{"in" => "request_body", "name" => "x"})

      assert {:error, "query takes no path"} =
               Location.parse(%{"in" => "query", "name" => "a", "path" => "b"})

      assert {:error, "\"X Bad\" is not a valid header name"} =
               Location.parse(%{"in" => "response_headers", "name" => "X Bad"})

      assert {:error, "variable name \"1x\"" <> _} =
               Location.parse(%{"in" => "vars", "name" => "1x"})

      assert {:error, "the name of query is over 256 bytes"} =
               Location.parse(%{"in" => "query", "name" => String.duplicate("a", 257)})
    end

    test "to_settings/1 gives back what parse/1 takes" do
      for settings <- [
            %{"in" => "query", "name" => "page"},
            %{"in" => "response_headers", "name" => "X-A"},
            %{"in" => "request_body"},
            %{"in" => "response_body", "path" => "user.id"},
            %{"in" => "vars", "name" => "v"}
          ] do
        assert settings |> parse!() |> Location.to_settings() == settings
      end
    end
  end

  test "the query or the headers without a name are all of them, read only" do
    all_query = parse!(%{"in" => "query"})
    all_headers = parse!(%{"in" => "request_headers", "name" => " "})
    assert all_query == %{in: :query, name: nil}
    assert Location.to_settings(all_headers) == %{"in" => "request_headers"}
    assert Location.describe(all_query) == "query parameters"

    assert {:ok, %Jason.OrderedObject{values: [{"page", "2"}, {"q", "a b"}, {"tag", "x, y"}]}} =
             Location.read(all_query, view())

    assert {:ok, %Jason.OrderedObject{values: [{"accept", "a/b"}, {"x-user-id", "42"}]}} =
             Location.read(all_headers, view())

    assert {:error, "the request headers cannot be written at once: name one"} =
             Location.allowed(all_headers, :request, :write)

    assert {:error, _} = Location.write(all_query, "x", view())
  end

  test "allowed/3: a request step stays on the request; a response step reads all, writes the response" do
    request_header = parse!(%{"in" => "request_headers", "name" => "A"})
    response_body = parse!(%{"in" => "response_body"})
    var = parse!(%{"in" => "vars", "name" => "v"})

    assert :ok = Location.allowed(request_header, :request, :read)
    assert :ok = Location.allowed(request_header, :request, :write)
    assert :ok = Location.allowed(var, :request, :write)
    assert :ok = Location.allowed(var, :response, :write)
    assert :ok = Location.allowed(request_header, :response, :read)
    assert :ok = Location.allowed(response_body, :response, :write)

    assert {:error, "a request step cannot read the response body: there is no response yet"} =
             Location.allowed(response_body, :request, :read)

    assert {:error, "a response step cannot write the request header A: " <> _} =
             Location.allowed(request_header, :response, :write)
  end

  test "describe/1" do
    assert Location.describe(parse!(%{"in" => "query", "name" => "page"})) ==
             "query parameter page"

    assert Location.describe(parse!(%{"in" => "response_body", "path" => "$.a.0"})) ==
             "response body at a.0"

    assert Location.describe(parse!(%{"in" => "vars", "name" => "v"})) == "variable v"
  end

  # A step's header names are lower-cased once, when it is prepared.
  describe "a header location's lower-case name" do
    test "header/2 and parse/1 work it out; same?/2 leaves it out" do
      built = Location.header(:response_headers, "X-Trace")
      assert built == %{in: :response_headers, name: "X-Trace", lower: "x-trace"}
      assert parse!(%{"in" => "response_headers", "name" => "X-Trace"}) == built

      assert Location.same?(built, %{in: :response_headers, name: "X-Trace"})
      refute Location.same?(built, %{in: :response_headers, name: "x-trace"})
    end

    test "a read and a write find the header by it; one without it still works" do
      view = %{Location.empty_view() | request: %{headers: %{"x-trace" => "1"}}}

      for location <- [
            Location.header(:request_headers, "X-TRACE"),
            %{in: :request_headers, name: "X-TRACE"}
          ] do
        assert Location.read(location, view) == {:ok, "1"}
        assert {:ok, written} = Location.write(location, "2", view)
        assert written.request.headers == %{"x-trace" => "2"}
      end
    end

    test "a head indexed again takes a name's lower-case form from the index it carries" do
      head = Location.with_header_names(%{headers: %{"X-A" => "1"}})
      assert Location.header_names(head) == %{"x-a" => "X-A"}

      # The index given is used as it stands: an entry is never worked out
      # again, so a stand-in shows it was taken, not recomputed.
      assert %{headers: %{"X-A" => "1"}}
             |> Location.with_header_names(%{"stand-in" => "X-A"})
             |> Location.header_names() == %{"stand-in" => "X-A"}

      assert Location.header_names(%{headers: %{}}) == nil
    end
  end

  describe "a path inside a variable" do
    test "parses, round-trips and describes; an empty path is the variable itself" do
      location = parse!(%{"in" => "vars", "name" => "order", "path" => "$.items.0"})
      assert location == %{in: :vars, name: "order", path: ["items", "0"]}

      assert Location.to_settings(location) ==
               %{"in" => "vars", "name" => "order", "path" => "items.0"}

      assert Location.describe(location) == "variable order at items.0"

      assert parse!(%{"in" => "vars", "name" => "order", "path" => ""}) == %{
               in: :vars,
               name: "order"
             }

      assert {:error, "the path of vars is not text"} =
               Location.parse(%{"in" => "vars", "name" => "order", "path" => 1})
    end

    test "reads the value there, missing when the path leads nowhere" do
      {:ok, order} = JsonPath.decode(~s({"items":[{"sku":"a"}]}))
      vars = %{"order" => order, "h" => %{"etag" => "v1"}, "text" => ~s({"a":1})}
      view = view(%{vars: vars})

      read = fn settings -> Location.read(parse!(Map.put(settings, "in", "vars")), view) end

      assert read.(%{"name" => "order", "path" => "items.0.sku"}) == {:ok, "a"}
      assert read.(%{"name" => "h", "path" => "etag"}) == {:ok, "v1"}
      assert read.(%{"name" => "text", "path" => "a"}) == {:ok, 1}
      assert read.(%{"name" => "order", "path" => "items.5"}) == :missing
      assert read.(%{"name" => "nope", "path" => "a"}) == :missing
    end

    test "is written into the variable, which is stored back whole" do
      at = fn name, path -> parse!(%{"in" => "vars", "name" => name, "path" => path}) end
      assert :ok = Location.allowed(at.("order", "status"), :request, :write)

      {:ok, order} = JsonPath.decode(~s({"items":[{"sku":"a"}]}))

      vars = %{
        "order" => order,
        "h" => %{"etag" => "v1"},
        "text" => ~s({"a":1}),
        "n" => 5,
        "words" => "not json"
      }

      write = fn location, value ->
        case Location.write(location, value, view(%{vars: vars})) do
          {:ok, view} -> {:ok, view.vars}
          error -> error
        end
      end

      plain = fn value -> value |> Jason.encode!() |> Jason.decode!() end

      # An unset variable starts as an empty object.
      assert {:ok, %{"ctx" => ctx}} = write.(at.("ctx", "tenant.id"), "acme")
      assert plain.(ctx) == %{"tenant" => %{"id" => "acme"}}

      # Key order kept; an array element set inside.
      assert {:ok, %{"order" => order}} = write.(at.("order", "items.0.qty"), 2)
      assert Jason.encode!(order) == ~s({"items":[{"sku":"a","qty":2}]})

      # A plain map is set by key; JSON text is decoded and stays decoded.
      assert {:ok, %{"h" => %{"etag" => "v1", "x" => "y"}}} = write.(at.("h", "x"), "y")
      assert {:ok, %{"text" => text}} = write.(at.("text", "b"), 2)
      assert plain.(text) == %{"a" => 1, "b" => 2}

      assert {:error, "variable order at items.5.qty: no array element 5"} =
               write.(at.("order", "items.5.qty"), 1)

      assert {:error, "variable n at x: x is not inside an object or array"} =
               write.(at.("n", "x"), 1)

      assert {:error, "variable words holds text that is not JSON"} = write.(at.("words", "a"), 1)
    end
  end

  describe "read/2" do
    test "headers ignore case; repeated values are joined" do
      assert Location.read(parse!(%{"in" => "request_headers", "name" => "x-user-id"}), view()) ==
               {:ok, "42"}

      response = %Response{status: 200, headers: %{"Set-Cookie" => ["a=1", "b=2"]}}

      assert Location.read(
               parse!(%{"in" => "response_headers", "name" => "set-cookie"}),
               view(%{response: response})
             ) == {:ok, "a=1, b=2"}

      assert Location.read(parse!(%{"in" => "request_headers", "name" => "Nope"}), view()) ==
               :missing
    end

    test "query parameters are decoded and joined" do
      assert Location.read(parse!(%{"in" => "query", "name" => "tag"}), view()) ==
               {:ok, "x, y"}

      assert Location.read(parse!(%{"in" => "query", "name" => "q"}), view()) == {:ok, "a b"}
      assert Location.read(parse!(%{"in" => "query", "name" => "none"}), view()) == :missing
    end

    test "a query is read from the URL when the head has no query_string" do
      v = view(%{request: %{headers: %{}, url: "http://h/p?a=1"}})
      assert Location.read(parse!(%{"in" => "query", "name" => "a"}), v) == {:ok, "1"}
    end

    test "bodies: whole, by path, absent, not held, not JSON" do
      assert {:ok, ~s({"user") <> _} = Location.read(parse!(%{"in" => "request_body"}), view())

      assert Location.read(parse!(%{"in" => "request_body", "path" => "user.id"}), view()) ==
               {:ok, 1}

      assert Location.read(parse!(%{"in" => "request_body", "path" => "items.0.sku"}), view()) ==
               {:ok, "a"}

      assert Location.read(parse!(%{"in" => "request_body", "path" => "user.name"}), view()) ==
               :missing

      assert Location.read(parse!(%{"in" => "response_body"}), view()) ==
               {:error, "the response body is not held"}

      assert Location.read(
               parse!(%{"in" => "request_body", "path" => "a"}),
               view(%{request_body: "plain"})
             ) == {:error, "the body is not JSON"}
    end

    # From 64 KiB a body path is read through a `JsonDoc`, with the same
    # answers as a whole decode: the first of a repeated key, `:missing`,
    # and the same error for text that is not JSON.
    test "a large body by path, read through its index" do
      items = for i <- 0..4_999, do: %{"sku" => "s-#{i}"}
      body = ~s({"user": {"id": 7}, "user": {"id": 8}, "items": ) <> Jason.encode!(items) <> "}"
      assert byte_size(body) > 65_536

      read =
        &Location.read(
          parse!(%{"in" => "request_body", "path" => &1}),
          view(%{request_body: body})
        )

      assert read.("user.id") == {:ok, 7}
      assert read.("items.4321.sku") == {:ok, "s-4321"}
      assert read.("items.5000") == :missing
      assert read.("user.name") == :missing
      assert {:ok, [first | _] = all} = read.("items")
      assert first.values == [{"sku", "s-0"}] and length(all) == 5_000

      broken = binary_part(body, 0, byte_size(body) - 1)
      at = parse!(%{"in" => "request_body", "path" => "user.id"})
      assert Location.read(at, view(%{request_body: broken})) == {:error, "the body is not JSON"}
    end

    # A body held in a file reaches only a step that takes handles
    # (`body_handles?/1`): whole, it is handed back unread; by a path it is
    # read, within the exchange's body limit the view carries.
    test "a body handle: whole as it is, by path read within the exchange's body limit" do
      dir = Path.join(System.tmp_dir!(), "location_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)
      path = Path.join(dir, "held")
      File.write!(path, ~s({"a":{"b":2}}))
      file = {:file, path, 13}

      assert Location.read(parse!(%{"in" => "request_body"}), view(%{request_body: file})) ==
               {:ok, file}

      assert Location.read(
               parse!(%{"in" => "request_body"}),
               view(%{request_body: {:inline, "text"}})
             ) == {:ok, "text"}

      assert Location.read(
               parse!(%{"in" => "request_body", "path" => "a.b"}),
               view(%{request_body: file})
             ) == {:ok, 2}

      # The size comes from the handle: the file is never opened.
      limit = 16 * 1024 * 1024

      limited = fn body ->
        Map.put(view(%{request_body: body}), :limits, %{body_bytes: %{request_body: limit}})
      end

      huge = {:file, Path.join(dir, "gone"), 17 * 1024 * 1024}

      assert {:error, message} =
               Location.read(parse!(%{"in" => "request_body", "path" => "a"}), limited.(huge))

      assert message =~ "#{17 * 1024 * 1024} bytes"
      assert message =~ "body limit of #{limit} bytes"

      # Just over the limit reads as over it.
      over = {:file, Path.join(dir, "gone"), limit + 1}

      assert {:error, "the body is " <> rest} =
               Location.read(parse!(%{"in" => "request_body", "path" => "a"}), limited.(over))

      assert rest =~ "#{limit + 1} bytes, over"

      # Within the limit the file is read.
      assert Location.read(parse!(%{"in" => "request_body", "path" => "a.b"}), limited.(file)) ==
               {:ok, 2}
    end

    test "variables" do
      v = view(%{vars: %{"n" => %{"a" => [1]}}})
      assert Location.read(parse!(%{"in" => "vars", "name" => "n"}), v) == {:ok, %{"a" => [1]}}
      assert Location.read(parse!(%{"in" => "vars", "name" => "m"}), v) == :missing
    end

    test "the response is not there in the request phase" do
      assert Location.read(parse!(%{"in" => "response_headers", "name" => "A"}), view()) ==
               {:error, "the response is not available"}
    end
  end

  describe "write/3" do
    test "a header keeps the spelling it has, a new one the one typed" do
      {:ok, v} =
        Location.write(parse!(%{"in" => "request_headers", "name" => "x-user-id"}), "7", view())

      assert v.request.headers["X-User-Id"] == "7"
      refute Map.has_key?(v.request.headers, "x-user-id")

      {:ok, v} = Location.write(parse!(%{"in" => "request_headers", "name" => "X-New"}), 5, v)
      assert v.request.headers["X-New"] == "5"
    end

    test ":remove drops a named header, every spelling, and nothing else" do
      v = view(%{request: %{headers: %{"X-Caller" => "a", "x-caller" => "b", "Accept" => "*/*"}}})

      assert {:ok, v} =
               Location.write(
                 parse!(%{"in" => "request_headers", "name" => "x-caller"}),
                 :remove,
                 v
               )

      assert v.request.headers == %{"Accept" => "*/*"}

      assert {:ok, ^v} =
               Location.write(
                 parse!(%{"in" => "request_headers", "name" => "x-gone"}),
                 :remove,
                 v
               )

      assert {:error, "only a named header or query parameter" <> _} =
               Location.write(parse!(%{"in" => "vars", "name" => "n"}), :remove, v)

      assert {:error, "content-length frames the body" <> _} =
               Location.write(
                 parse!(%{"in" => "request_headers", "name" => "content-length"}),
                 :remove,
                 v
               )
    end

    test "a response header stays a list" do
      response = %Response{status: 200, headers: %{"content-type" => ["text/plain"]}}

      {:ok, v} =
        Location.write(
          parse!(%{"in" => "response_headers", "name" => "X-Order"}),
          %{"id" => 1},
          view(%{response: response})
        )

      assert %Response{headers: %{"X-Order" => [~s({"id":1})]}} = v.response
    end

    test "the framing headers are the proxy's" do
      assert {:error, "content-length frames the body and is set by the proxy"} =
               Location.write(
                 parse!(%{"in" => "request_headers", "name" => "content-length"}),
                 "3",
                 view()
               )
    end

    test "a header value with a line break is refused" do
      assert {:error, "a header value cannot hold" <> _} =
               Location.write(
                 parse!(%{"in" => "request_headers", "name" => "X-A"}),
                 "a\r\nB: c",
                 view()
               )
    end

    test "a query parameter is replaced where it stands, the rest kept as sent" do
      {:ok, v} = Location.write(parse!(%{"in" => "query", "name" => "tag"}), "z w", view())
      assert v.request.query_string == "page=2&tag=z+w&q=a+b"
      assert v.request.url == "https://api.example.com/items?page=2&tag=z+w&q=a+b"

      {:ok, v} = Location.write(parse!(%{"in" => "query", "name" => "new"}), "1", v)
      assert v.request.query_string == "page=2&tag=z+w&q=a+b&new=1"
    end

    test "bodies: whole, by path, into an empty body, not JSON" do
      {:ok, v} = Location.write(parse!(%{"in" => "request_body"}), "raw", view())
      assert v.request_body == "raw"

      {:ok, v} =
        Location.write(parse!(%{"in" => "request_body", "path" => "user.name"}), "Ann", view())

      assert v.request_body == ~s({"user":{"id":1,"name":"Ann"},"items":[{"sku":"a"}]})

      {:ok, v} =
        Location.write(
          parse!(%{"in" => "request_body", "path" => "a.b"}),
          [1],
          view(%{request_body: ""})
        )

      assert v.request_body == ~s({"a":{"b":[1]}})

      assert {:error, "the body is not JSON"} =
               Location.write(
                 parse!(%{"in" => "request_body", "path" => "a"}),
                 1,
                 view(%{request_body: "plain"})
               )

      assert {:error, "the response body is not held"} =
               Location.write(parse!(%{"in" => "response_body"}), "x", view())
    end

    # A body field is written through the body's document: the view's for
    # these bytes when it carries one, and the edited one goes in the view
    # and is noted for the host.
    test "a body field written through the document keeps the body's other bytes" do
      body = ~s({ "user" : {"id": 1.50},\n  "items": [] })
      {:ok, doc} = JsonDoc.open(body)
      at = parse!(%{"in" => "request_body", "path" => "user.name"})
      JsonDoc.take_built()

      view = view(%{request_body: body, json_docs: %{request_body: doc}, json_index: %{}})
      assert {:ok, v} = Location.write(at, "Ann", view)
      assert v.request_body == ~s({ "user" : {"id": 1.50,"name":"Ann"},\n  "items": [] })
      assert %{request_body: edited} = v.json_docs
      assert JsonDoc.reads?(edited, v.request_body)
      assert JsonDoc.take_built() == %{request_body: edited}

      # A second write in the same step edits that document.
      at = parse!(%{"in" => "request_body", "path" => "items.0"})
      assert {:error, "no array element 0"} = Location.write(at, 1, v)

      # Under `off` the edited document is neither kept in the view nor
      # noted, and the one for the old body goes.
      off = %{view | json_index: %{request_body: :off}}
      at = parse!(%{"in" => "request_body", "path" => "user.id"})
      assert {:ok, v} = Location.write(at, 2, off)
      assert v.json_docs == %{}
      assert JsonDoc.take_built() == %{}
    end

    test "variables take any JSON value, within limits" do
      var = parse!(%{"in" => "vars", "name" => "v"})
      {:ok, v} = Location.write(var, %{"a" => [true, 1.5]}, view())
      assert v.vars == %{"v" => %{"a" => [true, 1.5]}}

      big = String.duplicate("x", Location.max_var_bytes())
      assert {:error, "variable v would hold" <> _} = Location.write(var, big, view())

      full = Map.new(1..Location.max_vars(), &{"v#{&1}", &1})

      assert {:error, "a pipeline holds at most 64 variables"} =
               Location.write(var, 1, view(%{vars: full}))

      assert {:ok, _} =
               Location.write(parse!(%{"in" => "vars", "name" => "v1"}), 2, view(%{vars: full}))

      assert {:error, "the value is not JSON" <> _} = Location.write(var, {:tuple}, view())
    end

    test "nil is not a value" do
      assert {:error, "no value to write"} =
               Location.write(parse!(%{"in" => "vars", "name" => "v"}), nil, view())
    end
  end

  describe "write/3 ops" do
    @front %{
      method: "GET",
      url: "https://front.example/x?debug=1&a=b&a=c",
      path: "/x",
      query_string: "debug=1&a=b&a=c",
      host: "front.example",
      port: 443,
      scheme: "https",
      headers: %{"host" => "front.example", "Accept" => "*/*", "x-env" => "old"}
    }

    defp front, do: %{Location.empty_view() | request: @front}

    defp write!(view, settings, value) do
      {:ok, view} = Location.write(parse!(settings), value, view)
      view
    end

    test "a query parameter: removed, set only where present, appended" do
      v =
        front()
        |> write!(%{"in" => "query", "name" => "a"}, :remove)
        |> write!(%{"in" => "query", "name" => "debug"}, {:put_if_present, "0"})
        |> write!(%{"in" => "query", "name" => "z"}, {:put_if_present, "1"})
        |> write!(%{"in" => "query", "name" => "v"}, {:append, "2"})

      assert v.request.query_string == "debug=0&v=2"
      assert v.request.url == "https://front.example/x?debug=0&v=2"
    end

    test "a query write goes in at the `?` and keeps the fragment, a `?` in it too" do
      request = %{@front | url: "https://front.example/x?debug=1#top?no", query_string: "debug=1"}
      v = write!(%{front() | request: request}, %{"in" => "query", "name" => "v"}, {:append, "2"})

      assert v.request.query_string == "debug=1&v=2"
      assert v.request.url == "https://front.example/x?debug=1&v=2#top?no"

      v =
        v
        |> write!(%{"in" => "query", "name" => "debug"}, :remove)
        |> write!(%{"in" => "query", "name" => "v"}, :remove)

      assert v.request.url == "https://front.example/x#top?no"
    end

    test "an encoded parameter name is matched decoded, the others left as written" do
      request = %{
        @front
        | url: "https://front.example/x?a%20b=1&c=%41&a+b=2",
          query_string: "a%20b=1&c=%41&a+b=2"
      }

      v = %{front() | request: request}
      name = %{"in" => "query", "name" => "a b"}

      assert Location.read(parse!(name), v) == {:ok, "1, 2"}
      assert Location.read(parse!(%{"in" => "query", "name" => "c"}), v) == {:ok, "A"}

      v = write!(v, name, :remove)
      assert v.request.query_string == "c=%41"
      assert v.request.url == "https://front.example/x?c=%41"
    end

    test "a header: appended to a comma list, set only where present, in the client's spelling" do
      v =
        front()
        |> write!(%{"in" => "request_headers", "name" => "X-Env"}, {:append, "new"})
        |> write!(%{"in" => "request_headers", "name" => "accept"}, {:put_if_present, "a/b"})
        |> write!(%{"in" => "request_headers", "name" => "x-none"}, {:put_if_present, "1"})

      assert v.request.headers == %{
               "Accept" => "a/b",
               "host" => "front.example",
               "x-env" => "old, new"
             }
    end

    test "Cookie joins with \"; \" when read, read whole, and appended to" do
      cookies = %{Location.empty_view() | request: %{headers: %{"cookie" => ["a=1", "b=2,3"]}}}

      assert Location.read(parse!(%{"in" => "request_headers", "name" => "Cookie"}), cookies) ==
               {:ok, "a=1; b=2,3"}

      assert Location.headers(%{headers: %{"Cookie" => "a=1", "cookie" => "b=2", "X-A" => "1"}})
             |> Map.take(["cookie"]) == %{"cookie" => "a=1; b=2"}

      # An indexed head (the runner's) whose key the index does not cover,
      # an atom, is still found by its lower-case name.
      indexed = Location.with_header_names(%{headers: %{:"Content-Type" => "a", "x-b" => "1"}})
      assert Location.headers(indexed) == %{"content-type" => "a", "x-b" => "1"}

      v =
        %{Location.empty_view() | request: %{headers: %{"Cookie" => "a=1"}}}
        |> write!(%{"in" => "request_headers", "name" => "cookie"}, {:append, "b=2"})

      assert v.request.headers == %{"Cookie" => "a=1; b=2"}
    end
  end

  describe "write/3 to the URL" do
    test "a host with a port and a path: the parts and the URL rebuilt" do
      v =
        front()
        |> write!(%{"in" => "url", "name" => "host"}, "backend.example:8443")
        |> write!(%{"in" => "url", "name" => "path"}, "/api/x")

      assert Map.take(v.request, [:host, :port, :scheme, :path, :url]) == %{
               host: "backend.example",
               port: 8443,
               scheme: "https",
               path: "/api/x",
               url: "https://backend.example:8443/api/x?debug=1&a=b&a=c"
             }
    end

    test "the whole URL, an IPv6 host kept in brackets" do
      v = write!(front(), %{"in" => "url"}, "http://[::1]:8080/p?q=1")

      assert Map.take(v.request, [:host, :port, :scheme, :path, :query_string, :url]) == %{
               host: "[::1]",
               port: 8080,
               scheme: "http",
               path: "/p",
               query_string: "q=1",
               url: "http://[::1]:8080/p?q=1"
             }

      assert Location.read(parse!(%{"in" => "url", "name" => "host"}), v) == {:ok, "::1"}
    end

    test "the query and the port removed, the scheme switched" do
      v =
        front()
        |> write!(%{"in" => "url", "name" => "query"}, :remove)
        |> write!(%{"in" => "url", "name" => "port"}, :remove)
        |> write!(%{"in" => "url", "name" => "scheme"}, "http")

      assert Map.take(v.request, [:port, :query_string, :url]) ==
               %{port: nil, query_string: "", url: "http://front.example/x"}
    end

    test "refuses what would break the request line, and the response side" do
      assert {:error, "URL host: " <> _} =
               Location.write(parse!(%{"in" => "url", "name" => "host"}), "a@b", front())

      assert {:error, "URL path: " <> _} =
               Location.write(parse!(%{"in" => "url", "name" => "path"}), "x y", front())

      assert {:error, _} =
               Location.allowed(parse!(%{"in" => "url", "name" => "path"}), :response, :write)
    end
  end
end
