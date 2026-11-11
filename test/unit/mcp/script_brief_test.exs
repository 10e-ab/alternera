defmodule AlterneraProxy.Mcp.ScriptBriefTest do
  @moduledoc """
  The Script brief (`Plugins.Script.brief/0`, the `script` topic of
  `get_pipeline_guide`) is what a small model copies from, so its step and
  its three examples must do what it says they do: each runs here through
  the plugin, the way a pipeline runs it.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Plugins.Script
  alias AlterneraProxy.ScriptStep

  @context %{
    tenant_id: "00000000-0000-0000-0000-000000000000",
    pipeline_id: "00000000-0000-0000-0000-000000000001",
    pipeline_name: "brief",
    step: 1,
    phase: :response_body,
    content_type: "application/json"
  }

  defp examples do
    ~r/```lua\n(.*?)```/s
    |> Regex.scan(Script.brief(), capture: :all_but_first)
    |> Enum.map(fn [source] -> source end)
  end

  defp request_pipeline(source, target) do
    step = %{
      "id" => "s",
      "plugin" => "script",
      "settings" => %{"language" => "lua", "source" => source, "target" => target}
    }

    Map.merge(%{id: "p", name: "brief", tenant_id: nil}, Runner.prepare(%{on_receive: [step]}))
  end

  test "the step it shows is one save accepts" do
    [json] = Regex.run(~r/```json\n(.*?)```/s, Script.brief(), capture: :all_but_first)
    %{"plugin" => "script", "settings" => settings} = Jason.decode!(json)
    # The section gives a stored step its direction.
    assert {:ok, _opts} = Script.init(Map.put(settings, "direction", "request"))
  end

  test "it has the three examples it names" do
    assert length(examples()) == 3
  end

  test "the first removes one field from a JSON response body" do
    [source | _] = examples()

    {:ok, opts} =
      ScriptStep.init(%{"direction" => "response", "language" => "lua", "source" => source})

    assert {:ok, body, _} =
             ScriptStep.run(~s({"id":1,"internal_id":"x","name":"a"}), opts, @context)

    assert Jason.decode!(body) == %{"id" => 1, "name" => "a"}
  end

  test "the second writes a query parameter in upper case to a header" do
    [_, source, _] = examples()
    p = request_pipeline(source, %{"in" => "request_headers", "name" => "X-Name"})

    %{message: request} =
      Runner.run_request(p, %{headers: %{}, query_string: "name=ada", url: "http://h/?name=ada"})

    assert request.headers["X-Name"] == "ADA"
  end

  test "the third reads a JSON field and leaves the header out when it cannot" do
    [_, _, source] = examples()
    target = %{"in" => "request_headers", "name" => "X-Customer"}

    {:ok, opts} =
      ScriptStep.init(%{
        "direction" => "request",
        "language" => "lua",
        "source" => source,
        "target" => target
      })

    context = %{@context | phase: :request_body}

    for {body, expected} <- [
          {~s({"customer_id":42}), "42"},
          {~s({"customer_id":" "}), nil},
          {"not json", nil}
        ] do
      assert expected == written(ScriptStep.run(body, opts, context)), inspect(body)
    end
  end

  # A header target comes back as the step's writes; nil writes nothing.
  defp written({:ok, _body, _meta, %{writes: writes}}) do
    Enum.find_value(writes, fn {%{name: "X-Customer"}, value} -> value end)
  end

  defp written({:ok, _body, _meta}), do: nil
  defp written({:skip, _}), do: nil
  defp written(other), do: flunk("unexpected #{inspect(other)}")
end
