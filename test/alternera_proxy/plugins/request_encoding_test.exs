defmodule AlterneraProxy.Plugins.RequestEncodingTest do
  @moduledoc """
  A Request step's response body is decoded before anything reads it
  (spec 056 S1, contract case 11; DESIGN.md decision 10): `gzip` and
  `deflate` are decoded and `Content-Encoding` is dropped; any other coding
  fails the step with `unsupported_encoding`, logged.

  async: false — the forward side is stubbed through the application env.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias AlterneraProxy.Pipelines.Runner

  defmodule StubCall do
    @moduledoc false
    @behaviour AlterneraProxy.Proxy.ForwardCall

    @impl true
    def request(_call, _opts) do
      {headers, body} = Agent.get(__MODULE__, & &1)
      {:ok, %{status: 200, headers: headers, body: body, exchange_id: "call-1"}}
    end
  end

  @request %{id: "exch-1", method: "GET", url: "http://h/x", path: "/x", headers: %{}}
  @json ~s({"languages":["sv","en"]})

  setup do
    previous = Application.get_env(:alternera_proxy, :forward_call)
    Application.put_env(:alternera_proxy, :forward_call, StubCall)

    start_supervised!(%{
      id: StubCall,
      start: {Agent, :start_link, [fn -> {[], ""} end, [name: StubCall]]}
    })

    on_exit(fn ->
      if previous,
        do: Application.put_env(:alternera_proxy, :forward_call, previous),
        else: Application.delete_env(:alternera_proxy, :forward_call)
    end)

    :ok
  end

  defp backend(coding, body) do
    headers =
      [{"content-type", "application/json"}] ++
        if(coding, do: [{"content-encoding", coding}], else: [])

    Agent.update(StubCall, fn _ -> {headers, body} end)
  end

  defp step(targets),
    do: %{
      "id" => "google",
      "plugin" => "request",
      "settings" => %{
        "method" => "GET",
        "url" => "https://backend.example/languages",
        "proxy_user_id" => "0192f0c4-0000-7000-8000-000000000001",
        "targets" => targets
      }
    }

  defp to_vars,
    do: [
      %{"output" => "body", "to" => %{"in" => "vars", "name" => "langs"}},
      %{"output" => "headers", "to" => %{"in" => "vars", "name" => "hdrs"}}
    ]

  defp run(flow) do
    pipeline =
      %{id: "p", name: "p", tenant_id: "t"}
      |> Map.merge(Runner.prepare(%{flow: flow}, %{tenant_id: "t", pipeline_id: "p"}))

    Runner.run_request(pipeline, @request)
  end

  defp plain(value), do: value |> Jason.encode!() |> Jason.decode!()

  test "a gzip body is decoded and Content-Encoding dropped" do
    backend("gzip", :zlib.gzip(@json))

    result = run([step(to_vars())])

    assert result.status == :cont
    assert plain(result.exchange.vars["langs"]) == %{"languages" => ["sv", "en"]}
    refute Map.has_key?(plain(result.exchange.vars["hdrs"]), "content-encoding")
  end

  test "a deflate body is decoded" do
    backend("deflate", :zlib.compress(@json))

    result = run([step(to_vars())])
    assert plain(result.exchange.vars["langs"]) == %{"languages" => ["sv", "en"]}
  end

  test "an identity or absent coding passes as it is" do
    backend(nil, @json)
    assert plain(run([step(to_vars())]).exchange.vars["langs"]) == %{"languages" => ["sv", "en"]}

    backend("identity", @json)
    assert plain(run([step(to_vars())]).exchange.vars["langs"]) == %{"languages" => ["sv", "en"]}
  end

  test "br fails the step with unsupported_encoding, logged" do
    backend("br", <<0x1B, 0x00, 0x01>>)

    Logger.put_module_level(AlterneraProxy.Plugins.Request, :warning)
    on_exit(fn -> Logger.delete_module_level(AlterneraProxy.Plugins.Request) end)

    log =
      capture_log([level: :warning], fn ->
        send(self(), {:result, run([step(to_vars())])})
      end)

    assert_received {:result, result}
    assert result.status == :error
    assert result.error.type == "unsupported_encoding"
    assert log =~ "unsupported_encoding"
  end

  test "a corrupt gzip body fails unsupported_encoding too" do
    backend("gzip", "not gzip at all")

    capture_log(fn -> send(self(), {:result, run([step(to_vars())])}) end)
    assert_received {:result, %{status: :error, error: %{type: "unsupported_encoding"}}}
  end

  test "a gzip body cut short fails unsupported_encoding instead of passing a shorter body" do
    gzipped = :zlib.gzip(String.duplicate(@json, 50))
    backend("gzip", binary_part(gzipped, 0, div(byte_size(gzipped), 2)))

    capture_log(fn -> send(self(), {:result, run([step(to_vars())])}) end)
    assert_received {:result, %{status: :error, error: %{type: "unsupported_encoding"}}}
  end

  test "as a pivotless flow's response: the decoded body, no Content-Encoding" do
    backend("gzip", :zlib.gzip(@json))

    answer_rows = [
      %{"output" => "body", "to" => %{"in" => "response_body"}},
      %{"output" => "status", "to" => %{"in" => "response_status"}},
      %{
        "output" => "headers",
        "key" => "content-type",
        "to" => %{"in" => "response_headers", "name" => "Content-Type"}
      }
    ]

    pipeline =
      %{id: "p", name: "p", tenant_id: "t"}
      |> Map.merge(
        Runner.prepare(%{flow: [step(answer_rows)]}, %{tenant_id: "t", pipeline_id: "p"})
      )

    {next, applied, false} = Runner.cascade_step(pipeline, @request)
    {request, _applied} = Runner.finish_cascade(next, [applied])

    assert %{status: :respond, answer: answer} = request.pipeline_result
    assert answer.body == @json
    names = Enum.map(answer.headers, fn {name, _} -> String.downcase(name) end)
    refute "content-encoding" in names
  end
end
