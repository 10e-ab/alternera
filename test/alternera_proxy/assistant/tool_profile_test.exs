defmodule AlterneraProxy.Assistant.Turn.ToolProfileTest do
  @moduledoc """
  `Turn.ToolProfile`: what each profile offers, how `find_tools` ranks,
  and how a `call_tool` use becomes a use of the tool it names.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Assistant.PageContext
  alias AlterneraProxy.Assistant.Turn.ToolProfile

  @tools Enum.map(
           [
             {"list_pipelines", "Lists the pipelines. Each with its sections."},
             {"search_certificate_errors", "Searches TLS certificate errors the proxy recorded."},
             {"run_pipeline_tests", "Runs a pipeline's tests and reports each one."}
           ],
           fn {name, description} ->
             %{name: name, description: description, input_schema: %{"type" => "object"}}
           end
         )

  test "the full profile offers every tool; the compact one the core and two of its own" do
    assert {@tools, full} = ToolProfile.offer(@tools, nil)
    assert MapSet.member?(full, "run_pipeline_tests")
    refute MapSet.member?(full, "find_tools")

    {offered, callable} = ToolProfile.offer(@tools, "compact")
    assert Enum.map(offered, & &1.name) == ["list_pipelines", "find_tools", "call_tool"]
    assert MapSet.member?(callable, "search_certificate_errors")
    assert MapSet.member?(callable, "call_tool")
  end

  test "the page's area adds its tools after the core, and only under the compact profile" do
    {offered, _callable} = ToolProfile.offer(@tools, "compact", :pipelines)

    assert Enum.map(offered, & &1.name) ==
             ["list_pipelines", "run_pipeline_tests", "find_tools", "call_tool"]

    assert {@tools, _full} = ToolProfile.offer(@tools, nil, :pipelines)
  end

  test "each page names its area" do
    area = fn fields -> fields |> PageContext.new() |> ToolProfile.area() end

    assert area.(page: :monitor) == :traffic
    assert area.(page: :search) == :traffic
    assert area.(page: :tests) == :tests
    assert area.(page: :pipelines) == :pipelines
    assert area.(page: :pipelines, review_item: "item-1") == :review
    assert area.(page: :tenant_admin, tab: "reverse_sites") == :reverse_sites
    assert area.(page: :tenant_admin, tab: "client_certificates") == :certificates
    assert area.(page: :tenant_admin) == nil
    assert area.(page: :docs) == nil
    assert ToolProfile.area(nil) == nil
  end

  test "find_tools puts a match in the name first and gives the first ones' schemas" do
    found = ToolProfile.find(@tools, "certificate errors")
    assert found =~ ~r/\A- search_certificate_errors: Searches TLS certificate errors/
    assert found =~ "input: {"
    refute found =~ "list_pipelines"

    assert ToolProfile.find(@tools, "pipeline tests") =~ ~r/\A- run_pipeline_tests/
    assert ToolProfile.find(@tools, "zebra") =~ "No tool matches"
    assert ToolProfile.find(@tools, nil) =~ "- list_pipelines: Lists the pipelines."
  end

  test "a call_tool use becomes the tool it names; anything else stays as it is" do
    use = %{
      id: "1",
      name: "call_tool",
      input: %{"name" => "list_pipelines", "arguments" => %{"a" => 1}}
    }

    assert %{name: "list_pipelines", input: %{"a" => 1}, via_call: true} = ToolProfile.unwrap(use)

    assert %{name: "list_pipelines", input: %{}} =
             ToolProfile.unwrap(%{use | input: %{"name" => "list_pipelines"}})

    assert %{name: "", input: nil} =
             ToolProfile.unwrap(%{use | input: %{"name" => 3, "arguments" => "x"}})

    plain = %{id: "2", name: "list_pipelines", input: %{}}
    assert ToolProfile.unwrap(plain) == plain
  end

  test "the compact profile tells the model that find_tools reaches the rest" do
    assert ToolProfile.prompt("Be brief.", nil) == "Be brief."
    assert ToolProfile.prompt("Be brief.", "compact") =~ ~r/\ABe brief\.\n\nYour tool list/
    assert ToolProfile.prompt(nil, "compact") =~ "recorded traffic"
  end

  test "a nameless use with one of the profile's own shapes is read as that tool" do
    assert %{name: "find_tools", input: %{"query" => "certificates"}} =
             ToolProfile.unwrap(%{id: "1", name: "", input: %{"query" => "certificates"}})

    assert %{name: "list_pipelines", input: %{"a" => 1}, via_call: true} =
             ToolProfile.unwrap(%{
               id: "2",
               name: "",
               input: %{"name" => "list_pipelines", "arguments" => %{"a" => 1}}
             })

    assert %{name: "list_tests", input: %{"b" => 2}, via_call: true} =
             ToolProfile.unwrap(%{
               id: "4",
               name: "",
               input: %{"name" => "list_tests", "parameters" => %{"b" => 2}}
             })

    # Anything else stays nameless, to be answered as such.
    for input <- [
          %{"query" => "x", "limit" => 1},
          %{"name" => "x", "description" => "y"},
          %{"name" => "x", "arguments" => %{}, "parameters" => %{}}
        ] do
      assert %{name: ""} = ToolProfile.unwrap(%{id: "3", name: "", input: input})
    end
  end

  test "the compact profile refuses the whole plugin catalogue and names the smaller ways" do
    whole = %{name: "describe_pipelines", input: %{}}
    assert ToolProfile.refusal("compact", whole) =~ "topic recipes"
    assert ToolProfile.refusal("compact", %{whole | input: %{"plugin" => " "}}) =~ "plugin"
    assert ToolProfile.refusal("compact", %{whole | input: nil}) =~ "too much"

    assert ToolProfile.refusal("compact", %{whole | input: %{"plugin" => "set"}}) == nil
    assert ToolProfile.refusal("compact", %{whole | input: %{"vocabulary" => true}}) == nil
    assert ToolProfile.refusal("full", whole) == nil
    assert ToolProfile.refusal(nil, whole) == nil
    assert ToolProfile.refusal("compact", %{name: "list_pipelines", input: %{}}) == nil
  end

  test "the user guide is a find_tools away under the compact profile" do
    refute "search_user_docs" in ToolProfile.core()
    refute "get_user_doc" in ToolProfile.core()
  end

  test "the compact profile refuses a new pipeline saved without its tests" do
    save = %{name: "save_pipeline_text", input: %{"text" => "name: x"}}
    assert ToolProfile.refusal("compact", save) =~ "as tests, the tests that passed"
    assert ToolProfile.refusal("compact", %{save | input: nil}) =~ "Nothing was saved"

    with_tests = %{save | input: %{"text" => "name: x", "tests" => "- name: t"}}
    assert ToolProfile.refusal("compact", with_tests) == nil

    stored = %{save | input: %{"text" => "name: x", "pipeline_id" => Ecto.UUID.generate()}}
    assert ToolProfile.refusal("compact", stored) == nil
    assert ToolProfile.refusal("full", save) == nil
  end

  test "a refusal reads the arguments inside the turn's input wrapper" do
    wrapped = fn name, args -> %{name: name, input: %{"input" => args}} end

    assert ToolProfile.refusal("compact", wrapped.("describe_pipelines", %{"plugin" => "set"})) ==
             nil

    assert ToolProfile.refusal("compact", wrapped.("describe_pipelines", %{})) =~ "recipes"

    assert ToolProfile.refusal(
             "compact",
             wrapped.("save_pipeline_text", %{"text" => "x", "tests" => "- name: t"})
           ) == nil

    assert ToolProfile.refusal("compact", wrapped.("save_pipeline_text", %{"text" => "x"})) =~
             "Nothing was saved"
  end
end
