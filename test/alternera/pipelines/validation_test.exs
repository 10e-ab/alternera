defmodule Alternera.Pipelines.ValidationTest do
  @moduledoc """
  `Pipelines.Validation.validate/2` checks a pipeline as a save would,
  with the same changes the create and update actions run, and writes
  nothing. Errors are keyed by field, section (`before`, `implementation`,
  `after` or `on_error`) and node, so a program (and the editor) can put
  each one where it belongs.
  """
  use Alternera.DataCase, async: true

  require Ash.Query

  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Validation

  @header %{
    "plugin" => "rewrite",
    "settings" => %{"rewrites" => [%{"type" => "headers", "add" => %{"X-A" => "1"}}]}
  }

  @continue %{"id" => "continue", "type" => "continue"}

  setup do
    tenant = Alternera.TestHelpers.create_tenant()
    {:ok, tenant_id: tenant.id}
  end

  defp attrs(extra),
    do: Map.merge(%{name: "checked", host_pattern: "api.example.com"}, extra)

  defp count(tenant_id) do
    Pipeline
    |> Ash.Query.filter(tenant_id == ^tenant_id)
    |> Ash.count!(authorize?: false, tenant: tenant_id)
  end

  test "a refused group name or scope is said in words, once, not as the pattern", %{
    tenant_id: t
  } do
    %{valid: false, errors: errors} =
      Validation.validate(
        attrs(%{
          implementation: [@continue],
          access_groups: ["ok", "bad name", "Caps", String.duplicate("a", 70)],
          access_scopes: ["read", "has space"]
        }),
        tenant_id: t
      )

    # A name over 64 characters breaks the pattern and the length both:
    # one message still.
    assert [groups] = for(%{field: "access_groups", message: m} <- errors, do: m)
    assert groups =~ ~s("bad name", "Caps", "aaaa)
    assert groups =~ "a group name is lower-case letters"

    assert [scopes] = for(%{field: "access_scopes", message: m} <- errors, do: m)
    assert scopes =~ ~s("has space": a scope is 1 to 128 printable characters)

    refute Enum.any?(errors, &(&1.message =~ "must match the pattern"))
  end

  test "too many groups is said apart from a refused name", %{tenant_id: t} do
    groups = ["Bad" | Enum.map(1..32, &"g#{&1}")]

    %{valid: false, errors: errors} =
      Validation.validate(attrs(%{implementation: [@continue], access_groups: groups}),
        tenant_id: t
      )

    messages = for %{field: "access_groups", message: m} <- errors, do: m
    assert length(messages) == 2
    assert Enum.any?(messages, &(&1 =~ ~s("Bad": a group name)))
    assert "at most 32 groups" in messages
  end

  test "a valid pipeline: valid, no errors, the sections as save stores them", %{tenant_id: t} do
    assert %{
             valid: true,
             errors: [],
             before: before,
             implementation: implementation,
             after: after_steps,
             on_error: on_error
           } =
             Validation.validate(
               attrs(%{before: [@header], implementation: [@continue], after: [@header]}),
               tenant_id: t
             )

    assert [%{"id" => "rewrite-1"}] = before
    assert [%{"id" => "continue"}] = implementation
    assert [%{"id" => "rewrite-2"}] = after_steps
    assert on_error == []
    assert count(t) == 0
  end

  describe "streaming" do
    @append %{
      "plugin" => "transform",
      "settings" => %{"actions" => [%{"action" => "append", "value" => "!"}]}
    }

    @regex %{
      "plugin" => "transform",
      "settings" => %{
        "actions" => [%{"action" => "regex_replace", "pattern" => "a", "replacement" => "b"}]
      }
    }

    test "says per side whether its body steps stream, and why not", %{tenant_id: t} do
      assert %{valid: true, streaming: streaming} =
               Validation.validate(
                 attrs(%{before: [@append], implementation: [@continue], after: [@regex]}),
                 tenant_id: t
               )

      assert streaming.request == true
      assert %{holds: reason} = streaming.response
      assert reason =~ "regex_replace needs the whole body"
    end

    test "a side without body steps says nothing", %{tenant_id: t} do
      assert %{streaming: %{request: nil, response: nil}} =
               Validation.validate(attrs(%{before: [@header], implementation: [@continue]}),
                 tenant_id: t
               )
    end

    test "an invalid pipeline has no streaming answer", %{tenant_id: t} do
      assert %{valid: false, streaming: nil} =
               Validation.validate(%{name: "", host_pattern: "a.example.com"}, tenant_id: t)
    end
  end

  test "string keys are taken as well", %{tenant_id: t} do
    assert %{valid: true} =
             Validation.validate(
               %{
                 "name" => "s",
                 "host_pattern" => "a.example.com",
                 "before" => [@header],
                 "implementation" => [@continue]
               },
               tenant_id: t
             )
  end

  test "a step the plugin refuses: keyed by section and node", %{tenant_id: t} do
    bad = %{"plugin" => "rewrite", "settings" => %{"rewrites" => "nope"}}

    assert %{valid: false, errors: [error]} =
             Validation.validate(attrs(%{before: [@header, bad], implementation: [@continue]}),
               tenant_id: t
             )

    assert error.field == "before"
    assert error.section == "before"
    assert error.node == "before/1"
    assert is_binary(error.message) and error.message != ""
    refute error.message =~ "before step"
    assert count(t) == 0
  end

  test "a node with an id is named by its id", %{tenant_id: t} do
    bad = %{"id" => "broken", "plugin" => "nope", "settings" => %{}}

    assert %{valid: false, errors: [%{node: "broken", section: "on_error", message: message}]} =
             Validation.validate(attrs(%{on_error: [bad]}), tenant_id: t)

    assert message =~ "not installed"
  end

  test "a step on a side its plugin does not allow", %{tenant_id: t} do
    config = %{"plugin" => "configuration", "settings" => %{"timeout_ms" => 3000}}

    assert %{valid: false, errors: [%{section: "after", node: "after/0", message: message}]} =
             Validation.validate(attrs(%{implementation: [@continue], after: [config]}),
               tenant_id: t
             )

    # The request side is named by its section now.
    assert message =~ "stands on Before"
  end

  test "a Call to a pipeline that does not exist is refused, as save refuses it", %{tenant_id: t} do
    call = %{"plugin" => "call", "settings" => %{"pipeline_id" => Ecto.UUID.generate()}}

    assert %{valid: false, errors: [%{section: "before", node: "call-1", message: message}]} =
             Validation.validate(attrs(%{before: [call], implementation: [@continue]}),
               tenant_id: t
             )

    assert message =~ "does not exist"
  end

  test "a field outside the sections: no section, no node", %{tenant_id: t} do
    assert %{valid: false, errors: errors} =
             Validation.validate(%{host_pattern: "a.example.com"}, tenant_id: t)

    assert %{field: "name", section: nil, node: nil} = Enum.find(errors, &(&1.field == "name"))
  end

  describe "against a stored pipeline (update semantics)" do
    setup %{tenant_id: t} do
      config = %{"plugin" => "configuration", "settings" => %{"timeout_ms" => 3000}}

      {:ok, pipeline} =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          Map.put(attrs(%{before: [config], implementation: [@continue]}), :tenant_id, t)
        )
        |> Ash.create(authorize?: false, tenant: t)

      {:ok, pipeline: pipeline, config: config}
    end

    test "only the given fields are checked; a changed step is checked again",
         %{tenant_id: t, pipeline: pipeline, config: config} do
      assert %{valid: true} =
               Validation.validate(%{before: pipeline.before, after: [@header]},
                 tenant_id: t,
                 pipeline: pipeline
               )

      changed = put_in(config, ["settings", "timeout_ms"], 50)

      assert %{valid: false, errors: [%{message: message}]} =
               Validation.validate(%{before: [changed]},
                 tenant_id: t,
                 pipeline: pipeline
               )

      assert message =~ "timeout_ms"
      assert count(t) == 1
    end
  end

  describe "locate/1" do
    test "splits a section message into section, node and text" do
      assert Validation.locate("before step rewrite-1: bad settings") ==
               {"before", "rewrite-1", "bad settings"}

      assert Validation.locate("implementation step implementation/0/try/0: bad") ==
               {"implementation", "implementation/0/try/0", "bad"}

      assert Validation.locate("after step after/1: bad") == {"after", "after/1", "bad"}

      assert Validation.locate("on_error step choice-1 branch 0: needs a when") ==
               {"on_error", "choice-1", "branch 0: needs a when"}

      assert Validation.locate("before must be a list of steps") == nil
    end
  end
end
