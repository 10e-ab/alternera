defmodule AlterneraProxy.Pipelines.PipelineTextTest do
  @moduledoc """
  A pipeline as text (`Pipelines.PipelineText`): written as the export
  writes it, read back into the stored shape, and refused with the line
  of what does not read.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.PipelineText

  defp pipeline(overrides \\ %{}) do
    Map.merge(
      %{
        name: "orders",
        description: nil,
        enabled: true,
        host_pattern: "api.example.com",
        conditions: [],
        priority: 100,
        deadline_ms: 30_000,
        body_max_bytes: nil,
        over_limit: "refuse",
        failure_log_level: "debug",
        labels: %{},
        parameters: [],
        context: [],
        before: [
          %{
            "id" => "shape",
            "plugin" => "script",
            "settings" => %{"source" => "local x = 1\nreturn x\n"}
          },
          %{
            "id" => "pick",
            "type" => "choice",
            "branches" => [
              %{
                "when" => [%{"type" => "method", "value" => "POST"}],
                "steps" => [
                  %{"id" => "auth", "plugin" => "call", "settings" => %{"pipeline_id" => "p-1"}}
                ]
              }
            ],
            "otherwise" => []
          }
        ],
        implementation: [%{"id" => "upstream", "plugin" => "upstream", "settings" => %{}}],
        after: [],
        on_error: []
      },
      overrides
    )
  end

  describe "render/2" do
    test "writes the export's YAML without its header, a step's settings as configuration" do
      text = PipelineText.render(pipeline(), %{"p-1" => "auth-check"})

      assert text =~ ~r/\Aname: orders\n/
      refute text =~ "format_version"
      refute text =~ "resource_type"
      # Nothing for an empty field of the pipeline's own; the lists stay.
      refute text =~ "description:"
      refute text =~ "conditions:"
      assert text =~ "after: []"
      # A script's source as a block, a Call step naming what it calls.
      assert text =~ "      source: |\n        local x = 1\n        return x\n"
      assert text =~ "pipeline_name: auth-check"
      refute text =~ "settings:"
    end
  end

  describe "parse/2" do
    test "reads the text back into the stored shape" do
      text = PipelineText.render(pipeline(), %{"p-1" => "auth-check"})

      assert {:ok, fields} = PipelineText.parse(text, %{"auth-check" => "p-1"})
      assert fields["name"] == "orders"
      assert fields["description"] == nil
      assert fields["conditions"] == []
      assert fields["labels"] == %{}

      assert [%{"id" => "shape", "settings" => %{"source" => "local x = 1\nreturn x\n"}}, choice] =
               fields["before"]

      refute Map.has_key?(hd(fields["before"]), "configuration")

      assert [%{"steps" => [%{"settings" => %{"pipeline_id" => "p-1"} = call}]}] =
               choice["branches"]

      refute Map.has_key?(call, "pipeline_name")
    end

    test "a Call step's pipeline_name gives its pipeline_id" do
      text = """
      name: x
      before:
        - id: auth
          plugin: call
          configuration:
            pipeline_name: auth-check
      """

      assert {:ok, %{"before" => [%{"settings" => settings}]}} =
               PipelineText.parse(text, %{"auth-check" => "p-9"})

      assert settings == %{"pipeline_id" => "p-9"}
    end

    test "refuses what it cannot read, on its line" do
      assert {:error, [%{line: 1, message: "The pipeline is empty."}]} =
               PipelineText.parse("  \n")

      assert {:error, [%{line: 2, message: "YAML: " <> _}]} =
               PipelineText.parse("name: x\nbefore: [1\n")

      assert {:error, [%{line: 2, message: "Unknown field \"bogus\"" <> _}]} =
               PipelineText.parse("name: x\nbogus: 1\n")

      text = """
      name: x
      before:
        - id: one
          plugin: nope
        - id: two
          type: loop
        - description: neither
      """

      assert {:error, errors} = PipelineText.parse(text)

      assert [
               %{line: 3, message: "Step one: unknown plugin \"nope\"."},
               %{line: 5, message: "Step two: unknown type \"loop\"" <> _},
               %{line: 2, message: "before/2: a step names its plugin" <> _}
             ] = errors
    end

    test "a step without an id reads: the save gives it one" do
      assert {:ok, %{"after" => [%{"plugin" => "upstream", "settings" => %{}} = step]}} =
               PipelineText.parse("name: x\nafter:\n  - plugin: upstream\n")

      refute Map.has_key?(step, "id")
    end
  end

  describe "diagnostics/2" do
    test "puts a node's error on its id's line, a field's on its key" do
      text = PipelineText.render(pipeline())

      result = %{
        errors: [
          %{field: "before", section: "before", node: "pick", message: "branch 0: bad"},
          %{field: "priority", section: nil, node: nil, message: "must be a number"},
          %{field: nil, section: nil, node: nil, message: "something"}
        ],
        warnings: ["cannot produce a response"]
      }

      lines = String.split(text, "\n")
      line_of = fn needle -> Enum.find_index(lines, &(&1 =~ needle)) + 1 end

      assert [
               %{line: pick, severity: "error", message: "Step pick: branch 0: bad"},
               %{line: priority, message: "priority: must be a number"},
               %{line: 1, message: "something"},
               %{line: implementation, severity: "warning"}
             ] = PipelineText.diagnostics(text, result)

      assert pick == line_of.("- id: pick")
      assert priority == line_of.(~r/^priority:/)
      assert implementation == line_of.(~r/^implementation:/)
    end
  end
end
