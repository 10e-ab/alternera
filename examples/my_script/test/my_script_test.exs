defmodule MyScriptTest do
  use ExUnit.Case, async: true
  use AlterneraProxy.Plugin.Test.Contract

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias AlterneraProxy.Plugin.Provisional.Store
  alias AlterneraProxy.Plugin.Test, as: PluginTest
  alias MyScript.Plugin

  @source ~s(upper\n# a comment\nprefix "<"\nsuffix ">"\ncount "visits" "total"\ncall "audit")
  @settings %{"direction" => "response", "source" => @source}

  plugin_contract(Plugin, settings: [@settings])

  defp run(source, context \\ %{}) do
    step = PluginTest.step!(Plugin, %{"direction" => "response", "source" => source})
    context = PluginTest.context(Map.merge(%{tenant_id: "t", phase: :response_body}, context))
    PluginTest.run_step(step, :response_body, "hello", context)
  end

  test "the Gleam language runs the script" do
    # The script writes its own body; the runner applies the write.
    assert {:ok, "hello", %{ran: 5, counted: 1, called: 0},
            %{writes: [{%{in: :response_body}, "<HELLO>"}]}} = run(@source)
  end

  test "count writes the tenant's store" do
    run(~s(count "visits" "total"))
    run(~s(count "visits" "total"))
    assert {:ok, %{value: 2}} = Store.get("t", "visits", "total")
  end

  test "a dry run counts nothing" do
    run(~s(count "visits" "total"), %{dry_run?: true})
    assert Store.get("t", "visits", "total") == :miss
  end

  test "a line that is no instruction refuses the settings, and says which" do
    assert Plugin.init(%{"direction" => "response", "source" => "upper\nshout"}) ==
             {:error, ["line 2: not an instruction: shout"]}
  end

  test "the editor shows the script and the line that is wrong in it" do
    html =
      render_component(MyScript.Editor, id: "e", prefix: "p", settings: %{"source" => "shout"})

    assert html =~ "shout</textarea>"
    assert html =~ "line 1: not an instruction: shout"
  end

  test "the proxy can read what a script touches without running it" do
    assert Plugin.pipelines_called(@settings) == ["audit"]
    assert Plugin.stores(@settings) == {[], ["visits"]}
    assert Plugin.step_reads(@settings) == %{fields: ["res.body"], unknown: false}
  end
end
