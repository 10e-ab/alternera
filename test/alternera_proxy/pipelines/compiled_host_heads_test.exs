defmodule AlterneraProxy.Pipelines.CompiledHostHeadsTest do
  @moduledoc """
  The compiled pipelines module proves every host the restricted Host field
  can name in the clause head: the host slot is the normalised host
  reversed, so an exact host is a literal and a `*.suffix` a binary prefix
  that keeps its apex out, and a Port condition fills the port slot.
  Compiled and interpreted evaluation pick the same pipeline for every
  request, and the generated source calls no interpreted host check.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines

  @tenant "00000000-0000-0000-0000-000000000000"

  defp pipeline(name, host, conditions \\ [], priority \\ 100) do
    %{
      "id" => name,
      "name" => name,
      "enabled" => true,
      "priority" => priority,
      "host_pattern" => host,
      "conditions" => conditions,
      "before" => [],
      "implementation" => [%{"id" => "upstream", "plugin" => "upstream"}],
      "after" => [],
      "on_error" => []
    }
  end

  defp port(port), do: %{"type" => "port", "operator" => "equals", "value" => port}

  defp request(host, port) do
    %{method: "GET", path: "/x", host: host, port: port, headers: %{"host" => host}}
  end

  defp interpreted(pipelines, request) do
    structs =
      Enum.map(pipelines, fn p ->
        %{
          id: p["id"],
          name: p["name"],
          priority: p["priority"],
          host_pattern: p["host_pattern"],
          conditions: p["conditions"],
          before: p["before"],
          implementation: p["implementation"],
          after: p["after"],
          on_error: p["on_error"]
        }
      end)

    {:ok, _request, applied} =
      Pipelines.Evaluator.evaluate(request, @tenant, structs, compiled_version_override: 0)

    Enum.map(applied, & &1.id)
  end

  defp compiled(module, request) do
    case module.evaluate_cascade(request) do
      nil -> []
      {_request, matched} -> Enum.map(matched, & &1.id)
    end
  end

  setup do
    pipelines = [
      pipeline("exact", "api.example.com"),
      pipeline("suffix", "*.example.com", [], 110),
      pipeline("deep-suffix", "*.b.example.net"),
      pipeline("port", "mule.local", [port(443)]),
      pipeline("port-string", "string.local", [port("8443")])
    ]

    {:ok, result} =
      Pipelines.Compiler.compile_pipelines(Ecto.UUID.generate(), pipelines, version: 1)

    {:ok, pipelines: pipelines, module: result.module_name, source: result.source}
  end

  test "compiled and interpreted pick the same pipeline", ctx do
    expectations = [
      {request("api.example.com", 443), ["exact"]},
      {request("API.Example.com.", 443), ["exact"]},
      {request("www.example.com", 443), ["suffix"]},
      {request("a.b.c.example.com", 443), ["suffix"]},
      {request("example.com", 443), []},
      {request("badexample.com", 443), []},
      {request("x.b.example.net", 443), ["deep-suffix"]},
      {request("b.example.net", 443), []},
      {request("mule.local", 443), ["port"]},
      {request("mule.local", 8443), []},
      {request("string.local", 8443), ["port-string"]},
      {request("string.local", 443), []},
      {request("other.org", 443), []}
    ]

    for {request, expected} <- expectations do
      assert interpreted(ctx.pipelines, request) == expected, inspect(request)
      assert compiled(ctx.module, request) == expected, inspect(request)
    end
  end

  test "hosts and ports are proven in the head, reversed", %{source: source} do
    assert source =~ ~s("moc.elpmaxe.ipa")
    assert source =~ ~s(<<"moc.elpmaxe."::binary, _, _::binary>>)
    assert source =~ ~s(<<"ten.elpmaxe.b."::binary, _, _::binary>>)
    assert source =~ ~r/"lacol.elum",\s+443,/
    refute source =~ "compiled_host_matches?"
    refute source =~ "compiled_conditions_match?"
  end

  test "the source explains the reversed host once and names each clause's host", %{
    source: source
  } do
    assert source =~ "The host slot (`dhost`) holds the request host normalised and reversed"
    assert source =~ "# dhost is the normalised host reversed"
    assert source =~ "# Host: api.example.com\n"
    assert source =~ "# Host: *.example.com\n"
    assert source =~ "# Host: mule.local · Port: 443\n"
    assert source =~ "# Host: string.local · Port: 8443\n"
  end

  test "a resumed walk's clauses carry the host line too" do
    pipelines = [
      pipeline("cidr", "*.example.com", [
        %{"type" => "client_ip", "operator" => "starts_with", "value" => "10."}
      ]),
      pipeline("any", "*", [], 110)
    ]

    {:ok, %{source: source}} =
      Pipelines.Compiler.compile_pipelines(Ecto.UUID.generate(), pipelines, version: 1)

    assert source =~ "defp try_pipeline("
    # Above its do_match, try_pipeline and pipeline_match clauses.
    assert length(Regex.scan(~r/# Host: \*\.example\.com\n/, source)) == 3
    assert length(Regex.scan(~r/# Host: any\n/, source)) == 3
  end

  test "a glob, a regex or a port in the host matches nothing" do
    pipelines = [
      pipeline("glob", "api-*.example.com"),
      pipeline("regex", "^api\\.example\\.com$"),
      pipeline("host-port", "api.example.com:443")
    ]

    {:ok, result} =
      Pipelines.Compiler.compile_pipelines(Ecto.UUID.generate(), pipelines, version: 1)

    request = request("api.example.com", 443)
    assert interpreted(pipelines, request) == []
    assert compiled(result.module_name, request) == []
    refute result.module_name.has_pipelines_for_host?("api.example.com")
  end
end
