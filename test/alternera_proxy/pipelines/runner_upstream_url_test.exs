defmodule AlterneraProxy.Pipelines.RunnerUpstreamUrlTest do
  @moduledoc """
  A reverse site's request carries `upstream_url`, where the door will send
  it. The door sets it before the steps run, from the site's upstream; a
  step that moves the target (a host or port rewrite) or changes the scheme
  changes where the door sends the request, and a later step reading
  `upstream_url` (an Authorize step picking its profile) must see that, not
  the site's upstream.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Proxy.Streaming.H2HolderCodec

  defmodule Capture do
    use AlterneraProxy.Plugin,
      id: "capture-upstream-url",
      name: "Capture upstream URL",
      description: "Sends the request's upstream_url to the test.",
      feature: nil,
      exchange: true

    def init(settings), do: {:ok, settings}

    # Reads the request off the view of the exchange (`exchange: true`).
    def call(_inputs, %{test: pid}, %{view: %{request: request}}) do
      send(pid, {:upstream_url, Map.get(request, :upstream_url)})
      {:ok, []}
    end

    def editor, do: __MODULE__
    def describe(_settings), do: "capture"
  end

  @site %{scheme: :https, host: "10.0.0.5", port: 8080}

  # The request as the HTTP/2 door builds it for a reverse site whose
  # client-facing address is `site.test:8443` over TLS.
  defp site_request(authority \\ [{":authority", "site.test:8443"}]) do
    H2HolderCodec.build_pipeline_request(
      %{reverse: %{fixed_upstream: @site}, tenant_id: nil},
      [{":method", "GET"}, {":scheme", "https"}] ++ authority ++ [{":path", "/orders"}]
    )
  end

  defp run(rewrites, request \\ site_request()) do
    prepared =
      Runner.prepare(%{
        "on_receive" => [%{"plugin" => "rewrite", "settings" => %{"rewrites" => rewrites}}]
      })

    capture = %{
      plugin: Capture.__plugin__().id,
      module: Capture,
      opts: %{test: self()},
      error: nil,
      exchange?: true
    }

    pipeline =
      Map.merge(
        %{
          id: "00000000-0000-0000-0000-000000000001",
          name: "p1",
          tenant_id: "00000000-0000-0000-0000-000000000000"
        },
        update_in(prepared, [:flow, :request], &(&1 ++ [capture]))
      )

    Runner.run_request(pipeline, request)
    assert_receive {:upstream_url, url}
    url
  end

  test "the door seeds it with the site's upstream" do
    assert site_request().upstream_url == "https://10.0.0.5:8080/"
  end

  test "a step that leaves the target alone leaves it as the site's upstream" do
    assert run([%{"type" => "headers", "set" => %{"x-a" => "1"}}]) == "https://10.0.0.5:8080/"
  end

  test "a host rewrite before the reading step moves it to the new target" do
    assert run([%{"type" => "rewrite_host", "target_host" => "other.test:9443"}]) ==
             "https://other.test:9443/"
  end

  test "a scheme-only rewrite keeps the site's upstream with the new scheme" do
    # The port is not the scheme's default, so it stays, and the target
    # stays the site's upstream (the doors dial it with the step's scheme).
    assert run([%{"type" => "protocol", "target_protocol" => "http"}]) ==
             "http://10.0.0.5:8080/"

    assert run([
             %{"type" => "protocol", "target_protocol" => "http"},
             %{"type" => "protocol", "target_protocol" => "https"}
           ]) == "https://10.0.0.5:8080/"
  end

  # The HTTP/2 door dials the site's upstream for a stream without
  # `:authority`, whatever a step writes (`H2HolderCodec.upstream_target/3`).
  test "a stream without :authority keeps the site's upstream after a host rewrite" do
    request = site_request([])

    assert run([%{"type" => "rewrite_host", "target_host" => "other.test:9443"}], request) ==
             "https://10.0.0.5:8080/"
  end
end
