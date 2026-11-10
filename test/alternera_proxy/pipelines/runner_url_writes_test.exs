defmodule AlterneraProxy.Pipelines.RunnerUrlWritesTest do
  @moduledoc """
  The runner's side of a step's writes (step 6 of the plugin model): a URL
  write only from a plugin that declares `writes_url: true`, the `Host`
  header following a moved host or port, a reverse site's `upstream.url`
  following it too, and every write recorded as the step's `written`.

  async: false: switches the global `:plugins` key.
  """
  use ExUnit.Case, async: false

  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.UpstreamUrl

  # Writes the URL path without declaring it may.
  defmodule Undeclared do
    use AlterneraProxy.Plugin,
      sdk: 1,
      id: "url_undeclared",
      name: "Undeclared",
      description: "Writes the URL path without writes_url: true."

    def settings_schema, do: []
    def init(settings), do: {:ok, settings}
    def describe(_settings), do: "undeclared"
    def editor, do: __MODULE__

    def signature(_settings, derived),
      do: %{derived | writes: [%{location: %{in: :url, name: "path"}, at: []}]}

    def call(_inputs, _opts, _context), do: {:ok, [{%{in: :url, name: "path"}, "/elsewhere"}]}
  end

  # Writes the URL host and the Host header itself.
  defmodule OwnHost do
    use AlterneraProxy.Plugin,
      sdk: 1,
      id: "url_own_host",
      name: "Own host",
      description: "Moves the host and names its own Host header.",
      writes_url: true

    def settings_schema, do: []
    def init(settings), do: {:ok, settings}
    def describe(_settings), do: "own host"
    def editor, do: __MODULE__

    def signature(_settings, derived),
      do: %{
        derived
        | writes: [
            %{location: %{in: :url, name: "host"}, at: []},
            %{location: %{in: :request_headers, name: "Host"}, at: []}
          ]
      }

    def call(_inputs, _opts, _context),
      do:
        {:ok,
         [
           {%{in: :url, name: "host"}, "backend.example"},
           {%{in: :request_headers, name: "Host"}, "virtual.example"}
         ]}
  end

  setup do
    previous = Application.get_env(:alternera_proxy, :plugins)
    Application.put_env(:alternera_proxy, :plugins, [Undeclared, OwnHost])

    on_exit(fn ->
      if previous,
        do: Application.put_env(:alternera_proxy, :plugins, previous),
        else: Application.delete_env(:alternera_proxy, :plugins)
    end)
  end

  @request %{
    method: "GET",
    scheme: "https",
    host: "front.example",
    port: 443,
    path: "/x",
    query_string: "a=1",
    url: "https://front.example/x?a=1",
    headers: %{"host" => "front.example", "accept" => "*/*"}
  }

  defp run(steps, request \\ @request) do
    pipeline =
      Map.merge(%{id: "p", name: "u", tenant_id: nil}, Runner.prepare(%{on_receive: steps}))

    Runner.run_request(pipeline, request)
  end

  defp rewrite(rewrites), do: %{"plugin" => "rewrite", "settings" => %{"rewrites" => rewrites}}

  test "a plugin without writes_url: true is refused a URL write" do
    result = run([%{"plugin" => "url_undeclared", "settings" => %{}}])

    assert result.status == :error
    assert result.error.message =~ "writes_url: true"
    assert result.message.path == "/x"
  end

  test "the Host header follows a moved host and port, in the client's spelling" do
    result =
      run([rewrite([%{"type" => "rewrite_host", "target_host" => "backend.example:8443"}])])

    assert result.status == :cont
    assert result.message.host == "backend.example"
    assert result.message.port == 8443
    assert result.message.headers == %{"host" => "backend.example:8443", "accept" => "*/*"}
    assert result.message.url == "https://backend.example:8443/x?a=1"
  end

  test "a step that writes Host itself keeps its own" do
    result = run([%{"plugin" => "url_own_host", "settings" => %{}}])

    assert result.message.host == "backend.example"
    assert result.message.headers["host"] == "virtual.example"
  end

  test "upstream.url follows a moved host where the request has one" do
    request = UpstreamUrl.put(@request, %{scheme: :https, host: "origin.internal", port: 9443})

    result =
      run([rewrite([%{"type" => "rewrite_host", "target_host" => "other.internal"}])], request)

    assert result.message.upstream_url =~ "other.internal"

    refute Map.has_key?(
             run([rewrite([%{"type" => "path", "action" => "prefix", "value" => "/v2"}])]).message,
             :upstream_url
           )
  end

  test "every write is recorded as a change: where, how, the value before and after" do
    result =
      run([
        rewrite([
          %{"type" => "headers", "set" => %{"X-Env" => "staging"}, "remove" => ["accept"]},
          %{"type" => "path", "action" => "prefix", "value" => "/v2"},
          %{"type" => "query", "remove" => ["a"]}
        ])
      ])

    assert [%{outcome: :applied, written: changes}] = result.outcomes

    assert %{
             at: %{"in" => "request_headers", "name" => "X-Env"},
             op: "set",
             old: nil,
             new: "staging"
           } in changes

    assert %{
             at: %{"in" => "request_headers", "name" => "accept"},
             op: "remove",
             old: "*/*",
             new: nil
           } in changes

    assert %{at: %{"in" => "url", "name" => "path"}, op: "set", old: "/x", new: "/v2/x"} in changes

    assert %{at: %{"in" => "query", "name" => "a"}, op: "remove", old: "1", new: nil} in changes
  end

  test "a write that changes nothing is not recorded" do
    result = run([rewrite([%{"type" => "headers", "set" => %{"accept" => "*/*"}}])])

    assert [%{outcome: :applied} = outcome] = result.outcomes
    assert Map.get(outcome, :written, []) == []
  end

  test "a header rewrite leaves the framing headers to the proxy and says so" do
    result =
      run([rewrite([%{"type" => "headers", "set" => %{"Content-Length" => "0", "X-A" => "1"}}])])

    assert [%{outcome: :applied, summary: summary}] = result.outcomes

    assert summary.skipped == [
             %{action: "Content-Length", reason: "frames the body and is set by the proxy"}
           ]

    assert result.message.headers["X-A"] == "1"
    refute Map.has_key?(result.message.headers, "Content-Length")
  end

  describe "a protocol rewrite" do
    @to_http [%{"type" => "protocol", "target_protocol" => "http"}]

    test "moves a default port with the scheme where the request goes where its URL says" do
      result = run([rewrite(@to_http)])

      assert result.message.scheme == "http"
      assert result.message.port == 80
      assert result.message.url == "http://front.example/x?a=1"
    end

    # The port is the one the client came in on; the door dials the site's
    # upstream host and port with the new scheme.
    test "changes only the scheme on a reverse site" do
      request = UpstreamUrl.put(@request, %{scheme: :https, host: "origin.internal", port: 9443})
      result = run([rewrite(@to_http)], request)

      assert result.message.scheme == "http"
      assert result.message.port == 443
      assert result.message.host == "front.example"
      assert result.message.upstream_url == "http://origin.internal:9443/"
    end
  end
end
