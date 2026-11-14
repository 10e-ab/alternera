defmodule AlterneraProxy.ExportImport.PipelineTextTest do
  @moduledoc """
  A pipeline as text (`ExportImport.PipelineText`): written as the export
  writes it, read back into the stored shape, and refused with the line
  of what does not read.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.ExportImport.PipelineText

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
        implementation: [%{"id" => "upstream", "type" => "upstream"}],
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

  describe "a step that fails, of a plugin that continues on its own" do
    test "says on_error: fail in the text, and reads back as it was stored" do
      set = fn extra ->
        Map.merge(%{"id" => "tag", "plugin" => "set", "settings" => %{"values" => []}}, extra)
      end

      before = [
        set.(%{}),
        Map.merge(set.(%{"on_error" => "continue"}), %{"id" => "tag-on"}),
        %{"id" => "shape", "plugin" => "script", "settings" => %{"source" => "return nil\n"}}
      ]

      text = PipelineText.render(pipeline(%{before: before}), %{})

      # Set continues on its own: one that stores none fails, and says so.
      assert text =~ ~r/id: tag\n(.*\n)*?    on_error: fail\n/
      assert text =~ ~r/id: tag-on\n(.*\n)*?    on_error: continue\n/
      # Script fails on its own: nothing to say.
      refute text =~ ~r/id: shape\n(.*\n)*?    on_error:/

      assert {:ok, fields} = PipelineText.parse(text, %{})
      assert [%{"on_error" => "fail"}, %{"on_error" => "continue"}, script] = fields["before"]
      refute Map.has_key?(script, "on_error")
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

    test "a Throttle step in Before and its Close in After read back as they were stored" do
      before = [
        %{
          "id" => "erp-turn",
          "plugin" => "throttle",
          "settings" => %{"name" => "erp", "calls" => 10, "per_ms" => 5000}
        }
      ]

      after_steps = [
        %{
          "id" => "mark",
          "plugin" => "set",
          "settings" => %{
            "values" => [%{"to" => %{"in" => "vars", "name" => "done"}, "value" => "yes"}]
          }
        },
        %{"id" => "erp-turn-close", "plugin" => "close", "settings" => %{"of" => "erp-turn"}}
      ]

      text = PipelineText.render(pipeline(%{before: before, after: after_steps}))
      assert text =~ "plugin: throttle"
      assert text =~ "plugin: close"

      assert {:ok, fields} = PipelineText.parse(text)

      assert [%{"id" => "erp-turn", "plugin" => "throttle", "settings" => settings}] =
               fields["before"]

      assert settings == %{"name" => "erp", "calls" => 10, "per_ms" => 5000}

      assert [_mark, %{"id" => "erp-turn-close", "plugin" => "close", "settings" => close}] =
               fields["after"]

      assert close == %{"of" => "erp-turn"}
    end

    test "private, as the export writes it: only when it is" do
      assert PipelineText.render(pipeline(%{private: true})) =~ ~r/^private: true$/m
      refute PipelineText.render(pipeline(%{private: false})) =~ "private:"

      assert {:ok, %{"private" => true}} = PipelineText.parse("name: x\nprivate: true\n")
      assert {:ok, %{"private" => false}} = PipelineText.parse("name: x\n")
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

      assert {:error,
              [
                %{
                  line: 2,
                  message:
                    "YAML could not be read on line 2: check brackets, quotes and indentation."
                }
              ]} = PipelineText.parse("name: x\nbefore: [1\n")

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

    test "a key a step does not have is refused, not dropped by the save" do
      # A model wrote a Set step's values beside configuration: a save
      # would keep the step and drop the values, leaving it empty.
      text = """
      name: x
      before:
        - id: tag
          plugin: set
          values:
            - to: {in: request_headers, name: X-Env}
              value: staging
        - id: loop
          type: for_each
          configuration: {inline: true, items: "request.headers"}
          steps: []
      """

      assert {:error, [%{line: 3, message: message}]} = PipelineText.parse(text)
      assert message =~ "Step tag: values is not a key of a step"
      assert message =~ "go under configuration"
    end

    test "an unclosed bracket or quote is marked where it opened, not where YAML gave up" do
      text = "name: x\npriority: [1\nbefore:\n  - id: a\n    plugin: rewrite\n"

      assert {:error, [%{line: 2, message: "YAML could not be read on line 2" <> _}]} =
               PipelineText.parse(text)

      text = "name: x\ndescription: \"open\nbefore: []\nafter: []\n"
      assert {:error, [%{line: 2}]} = PipelineText.parse(text)

      # Brackets and quotes in a script are its own, not YAML's.
      text = """
      name: x
      before:
        - id: s
          plugin: script
          configuration:
            source: |
              local t = { "a", [1] = 2
      priority: [1
      after: []
      """

      assert {:error, [%{line: 8}]} = PipelineText.parse(text)

      # A bracket inside a plain value opens nothing: the parser's line stands.
      text = "name: a[0\nbefore:\n  - id: a\n   plugin: x\n"
      assert {:error, [%{line: 4}]} = PipelineText.parse(text)
    end

    test "a step without an id reads: the save gives it one" do
      assert {:ok, %{"after" => [%{"type" => "upstream"} = step]}} =
               PipelineText.parse("name: x\nafter:\n  - type: upstream\n")

      refute Map.has_key?(step, "id")
    end
  end

  describe "diagnostics/2" do
    test "a script that does not compile is marked on the line of its source" do
      text = """
      name: x
      before:
        - id: shape
          plugin: script
          configuration:
            source: |
              local a = 1
              local b = "x
              return a
        - id: other
          plugin: script
          configuration:
            source: |
              return 1
      """

      lines = String.split(text, "\n")
      line_of = fn needle -> Enum.find_index(lines, &(&1 =~ needle)) + 1 end
      compile = "Script does not compile: "

      result = %{
        errors: [
          %{
            field: "before",
            section: "before",
            node: "shape",
            message: compile <> "line 2: syntax error near '\"'"
          },
          %{
            field: "before",
            section: "before",
            node: "shape",
            message: compile <> "line 9: before: end of script"
          },
          %{field: "before", section: "before", node: "other", message: compile <> "line 1: bad"}
        ],
        warnings: []
      }

      assert [
               %{
                 line: near,
                 message:
                   "Step shape: Script does not compile: syntax error near '\"' (line 2 of the script)"
               },
               %{line: last},
               %{line: other}
             ] = PipelineText.diagnostics(text, result)

      assert near == line_of.(~s(local b = "x))
      # Past the end of the script: its last line.
      assert last == line_of.("return a")
      assert other == line_of.("return 1")
    end

    test "puts a node's error on its id's line, a field's on its key" do
      text = PipelineText.render(pipeline())

      result = %{
        errors: [
          %{field: "before", section: "before", node: "pick", message: "branch 0: bad"},
          %{field: "priority", section: nil, node: nil, message: "must be a number"},
          %{field: nil, section: nil, node: nil, message: "something"}
        ],
        warnings: ["cannot produce a response", "Step pick: a warning about one step"]
      }

      lines = String.split(text, "\n")
      line_of = fn needle -> Enum.find_index(lines, &(&1 =~ needle)) + 1 end

      assert [
               %{line: pick, severity: "error", message: "Step pick: branch 0: bad"},
               %{line: priority, message: "priority: must be a number"},
               %{line: 1, message: "something"},
               %{line: implementation, severity: "warning"},
               %{line: step_warning, severity: "warning"}
             ] = PipelineText.diagnostics(text, result)

      assert pick == line_of.("- id: pick")
      assert step_warning == pick
      assert priority == line_of.(~r/^priority:/)
      assert implementation == line_of.(~r/^implementation:/)
    end
  end

  describe "removals/2" do
    @stored %{
      before: [
        %{"id" => "tag", "plugin" => "set", "settings" => %{}},
        %{
          "id" => "guard",
          "type" => "try",
          "steps" => [%{"id" => "call", "plugin" => "request", "settings" => %{}}],
          "catches" => []
        }
      ],
      implementation: [%{"id" => "upstream", "type" => "upstream"}],
      after: [],
      on_error: [],
      conditions: [%{"type" => "path", "operator" => "starts_with", "value" => "/a"}],
      parameters: [%{"name" => "customer", "type" => "string"}],
      context: [],
      labels: %{"team" => "shop", "host" => "a.example"},
      access_groups: ["staff"]
    }

    test "names what a text that left lists out would remove" do
      {:ok, fields} =
        PipelineText.parse("""
        name: a
        host_pattern: a.example
        before:
          - id: tag
            plugin: set
            configuration: {values: []}
        labels: {team: shop}
        """)

      assert PipelineText.removals(@stored, fields) == [
               "before: guard (try), call (request)",
               "implementation: upstream (upstream)",
               "conditions: all 1",
               "access_groups: staff",
               "labels: host",
               "parameters: customer"
             ]
    end

    test "is empty for a text that keeps everything" do
      {:ok, fields} =
        PipelineText.parse("""
        name: a
        host_pattern: a.example
        conditions:
          - {type: path, operator: starts_with, value: /b}
        before:
          - id: tag
            plugin: set
            configuration: {values: []}
          - id: guard
            type: try
            steps:
              - id: call
                plugin: request
                configuration: {}
            catches:
              - errors: [timeout]
                steps: []
                then: continue
        implementation:
          - id: upstream
            type: upstream
        parameters:
          - {name: customer, type: string}
        labels: {team: shop, host: a.example}
        access_groups: [staff]
        """)

      assert PipelineText.removals(@stored, fields) == []
    end
  end
end
