defmodule AlterneraProxy.Testing.MockScriptStarterTest do
  @moduledoc """
  *Convert to script* writes the stored response out as Lua literals, so
  the script is the mock: served as it is, it answers what the stored
  response answers. A body it cannot write out is left to the stored one.
  """

  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Plugins.Script.Lua
  alias AlterneraProxy.Plugins.Script.Settings
  alias AlterneraProxy.Testing.MockScript
  alias AlterneraProxy.Testing.MockScriptStarter

  # The stored response the starter is made from is served by the script;
  # `stored_body` is what the mock holds when the script leaves its body out.
  defp serve(source, stored_body \\ "STORED") do
    response = %{status_code: 599, headers: %{"x-stored" => "1"}, body: stored_body}
    request = %{method: "GET", path: "/orders/7", query_string: "", headers: %{}}

    MockScript.apply(
      response,
      %{id: Ecto.UUID.generate(), response_script: source},
      request,
      Ecto.UUID.generate()
    )
  end

  defp ordered(json), do: Jason.decode!(json, objects: :ordered_objects)

  test "a JSON body is written out and served as the same value, keys in order" do
    body =
      ~s({"id":7,"status":"open","total":12.5,"paid":false,"note":null,) <>
        ~s("tags":[],"meta":{},"lines":[{"sku":"a\\"b","qty":2},{"sku":"\\u00e5\\n","qty":null}],) <>
        ~s("big":9007199254740992,"nested":[[1,[2,[3]]]]})

    source =
      MockScriptStarter.starter(%{
        status: 201,
        headers: %{"content-type" => "application/json", "x-trace" => "abc"},
        body: body,
        content_type: "application/json"
      })

    assert :ok = Lua.check(source)
    assert source =~ ~s("id", 7)
    assert source =~ "json.null"
    assert source =~ "arr()"
    refute source =~ "json.decode(res.body)"

    response = serve(source)

    # Status and headers are commented out: the stored ones are sent.
    assert source =~ "  -- status = 201,\n"
    assert source =~ "  -- headers = {},\n"
    refute source =~ "x-trace"

    assert response.status_code == 599
    assert response.headers["content-type"] == "application/json"
    assert response.headers["x-stored"] == "1"
    assert ordered(response.body) == ordered(body)
    # `==` takes 7 for 7.0: the bytes show an integer stays one.
    assert response.body =~ ~s("id":7,)
    assert response.body =~ ~s("total":12.5,)
  end

  test "a JSON array body and empty ones" do
    for body <- [~s([{"a":1},{"a":2}]), "[]", "{}"] do
      response = %{status: 200, headers: %{}, body: body, content_type: "application/json"}
      assert ordered(serve(MockScriptStarter.starter(response)).body) == ordered(body)
    end
  end

  test "text is written as a Lua string, multi-line text as a long string" do
    for body <- [
          "plain text",
          "with \"quotes\" and \\ and \t tab",
          "\nstarts with a newline\nand ]] closes ]=] brackets\n",
          ""
        ] do
      source = MockScriptStarter.starter(%{status: 200, headers: %{}, body: body})
      assert :ok = Lua.check(source)
      assert serve(source).body == body
    end
  end

  test "a JSON body under a non-JSON type is sent as text" do
    body = ~s({"looks": "like json"})

    source =
      MockScriptStarter.starter(%{
        status: 200,
        headers: %{},
        body: body,
        content_type: "text/plain"
      })

    refute source =~ "obj("
    assert serve(source).body == body
  end

  test "a body it cannot write out is left to the stored one" do
    large = Jason.encode!(%{"data" => String.duplicate("x", Settings.max_source_bytes())})

    for {body, reason} <- [
          {nil, "does not hold it"},
          {<<0xFF, 0xFE>>, "not text"},
          {large, "too large"}
        ] do
      source = MockScriptStarter.starter(%{status: 200, headers: %{}, body: body})

      assert source =~ reason
      assert source =~ "res.body"
      assert byte_size(source) < Settings.max_source_bytes()
      assert :ok = Lua.check(source)
      assert serve(source, "STORED").body == "STORED"
    end
  end

  test "the commented status defaults to 200, and the stored status and headers are sent" do
    source = MockScriptStarter.starter(%{headers: %{}, body: "x"})

    assert source =~ "-- status = 200,"
    response = serve(source)
    assert response.status_code == 599
    assert response.headers["x-stored"] == "1"
  end

  test "every starter names what a script reads" do
    source = MockScriptStarter.starter(%{status: 200, headers: %{}, body: "hi"})

    for name <- ~w[req.method req.path req.query req.headers req.body res.status res.body
                   store. fail(] do
      assert source =~ name
    end
  end
end
