defmodule Alternera.Pipelines.FlowCheckTemplatesTest do
  @moduledoc """
  A `${…}` no template knows (`Plugin.Template.check/1`) in a step being
  written is refused with the label its plugin's `exchange_templates/1`
  gives it; a stored step keeps it; a body is not checked.
  """
  use ExUnit.Case, async: true

  alias Alternera.Pipelines.FlowCheck
  alias Alternera.Plugin.RowError
  alias Alternera.Plugin.Template

  # Wherever the SDK dependency lives: the alternera-sdk checkout under deps/
  # or the one ALTERNERA_SDK_PATH names.
  @sdk_lib Path.join(
             Mix.Project.deps_paths()[:alternera_plugin_sdk],
             "lib/alternera/plugin"
           )

  defp set(value),
    do: %{
      "id" => "set-1",
      "plugin" => "set",
      "settings" => %{
        "values" => [
          %{"to" => %{"in" => "vars", "name" => "a"}, "value" => "fine"},
          %{"to" => %{"in" => "request_headers", "name" => "X-Greeting"}, "value" => value}
        ]
      }
    }

  defp messages({:error, errors}), do: Enum.map(errors, &elem(&1, 1))
  defp messages(_ok), do: []

  describe "Template.check/1" do
    test "every reference a template resolves is known" do
      for text <- [
            "plain",
            "${var.x} ${var.x.y.z} ${error.message} ${steps.a.status} ${input.n}",
            "${context.tier} ${path.id} ${client_cert.subject} ${client.ref}",
            "${method} ${path} ${client_ip} ${request_id} ${timestamp} ${allowed_methods}",
            "{{NAME}} {{secret.TOKEN}}"
          ] do
        assert Template.check(text) == :ok, text
      end
    end

    test "a slip names what it most likely meant" do
      assert {:error, "${vars.greeting} is not a reference: did you mean ${var.greeting}?"} =
               Template.check("hello ${vars.greeting}")

      assert {:error, message} = Template.check("${request.method}")
      assert message =~ "did you mean ${method}?"

      assert {:error, message} = Template.check("${step.auth.status}")
      assert message =~ "did you mean ${steps.auth.status}?"

      assert {:error, message} = Template.check("${clientip}")
      assert message =~ "did you mean ${client_ip}?"
    end

    # The vocabulary is written out by hand; this reads the names the
    # resolver's own patterns and literals use (`Plugin.Variables`, and
    # `Plugin.StepOutputs` for `${steps.…}`) and holds the two together.
    test "the vocabulary is what the resolver substitutes" do
      sources =
        for file <- ~w(variables.ex step_outputs.ex),
            do: File.read!(Path.join(@sdk_lib, file))

      # `~r/\$\{var\.`, `~r/\$\{(input|context)\.` and `"${client_ip}"`.
      pattern = Regex.compile!(~S<~r/\\\$\\\{\(?([a-z_|]+)|"\$\{([a-z_]+)\}">)

      found =
        for source <- sources,
            [_ | groups] <- Regex.scan(pattern, source),
            group <- groups,
            name <- String.split(group, "|"),
            name != "",
            into: MapSet.new(),
            do: name

      %{facts: facts, namespaces: namespaces, error_fields: error_fields} =
        Template.vocabulary()

      assert found == MapSet.new(facts ++ namespaces)

      # `~r/\$\{error\.(type|message|…)` and `~r/\$\{error\.outputs\.`.
      error_pattern = Regex.compile!(~S"\\\$\\\{error\\\.\(?([a-z_|]+)")

      found_fields =
        for source <- sources,
            [_, group] <- Regex.scan(error_pattern, source),
            name <- String.split(group, "|"),
            into: MapSet.new(),
            do: name

      assert found_fields == MapSet.new(error_fields)
    end

    test "an error field is checked too, its fixed names known" do
      for text <- ["${error.message}", "${error.outputs.code}", "${error.response.status}"],
          do: assert(Template.check(text) == :ok, text)

      assert {:error, "${error.mesage} is not a reference: did you mean ${error.message}?"} =
               Template.check("${error.mesage}")
    end

    test "one far from every reference lists what a template takes" do
      assert {:error, message} = Template.check("${header.x-api-key}")
      assert message =~ "${header.x-api-key} is not a reference a template knows"
      assert message =~ "${var.…}"
      assert message =~ "${method}"
    end
  end

  test "a Set value with an unknown reference is refused at its row" do
    assert [
             "before step set-1: Set value 2: ${vars.greeting} is not a reference: " <>
               "did you mean ${var.greeting}?"
           ] =
             messages(FlowCheck.check(%{"before" => [set("hi ${vars.greeting}")]}, %{}))

    assert {:ok, _} = FlowCheck.check(%{"before" => [set("hi ${var.greeting}")]}, %{})
  end

  test "a Set default says so, and is still read as its row" do
    step =
      put_in(set("fine")["settings"]["values"], [
        %{
          "to" => %{"in" => "vars", "name" => "a"},
          "from" => %{"in" => "vars", "name" => "b"},
          "default" => "${var.c}"
        },
        %{
          "to" => %{"in" => "vars", "name" => "d"},
          "from" => %{"in" => "vars", "name" => "e"},
          "default" => "${vars.c}"
        }
      ])

    assert [message] = messages(FlowCheck.check(%{"before" => [step]}, %{}))
    assert message =~ "Set value 2 (default): ${vars.c} is not a reference"

    assert {1, "${vars.c} is not a reference: did you mean ${var.c}?"} =
             RowError.parse(message, "Set value")
  end

  test "a stored step keeps its text; changing it makes it checked" do
    stored = %{"before" => [set("hi ${vars.greeting}")]}
    assert {:ok, _} = FlowCheck.check(stored, stored)

    changed = %{"before" => [set("hello ${vars.greeting}")]}
    assert [_refused] = messages(FlowCheck.check(changed, stored))
  end

  test "the other plugins' templates are checked, a Respond body is not" do
    respond = fn settings ->
      %{"id" => "r", "plugin" => "respond", "settings" => Map.put(settings, "status", 200)}
    end

    body = "<script>const t = `${user.name}`;</script>"
    assert {:ok, _} = FlowCheck.check(%{"implementation" => [respond.(%{"body" => body})]}, %{})

    header = %{"headers" => [%{"name" => "X-Who", "value" => "${vars.who}"}]}

    assert ["implementation step r: header X-Who: ${vars.who} is not a reference" <> _] =
             messages(FlowCheck.check(%{"implementation" => [respond.(header)]}, %{}))

    limit = %{
      "id" => "limit",
      "plugin" => "rate_limit",
      "settings" => %{"requests" => 10, "per_seconds" => 60, "key" => "${header.x-api-key}"}
    }

    assert ["before step limit: key: ${header.x-api-key} is not a reference" <> _] =
             messages(FlowCheck.check(%{"before" => [limit]}, %{}))
  end
end
