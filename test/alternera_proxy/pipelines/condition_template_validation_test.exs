defmodule AlterneraProxy.Pipelines.ConditionTemplateValidationTest do
  @moduledoc """
  What a write refuses about path templates (spec 056 S3, FR-050 to
  FR-052, `contracts/path-templates.md`):

    * the template's syntax (`Pipelines.Condition`): an empty, unnamed or
      repeated parameter, a parameter that is not a whole segment, an
      empty segment;
    * two template conditions in one pipeline;
    * a reference to a parameter the template does not name: `${path.x}`
      in a step's template, or the location `{"in": "path", "name": "x"}`.

  `${path}` alone is the whole request path (D1) and needs no template.
  """

  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.PipelineFactory
  alias AlterneraProxy.Pipelines.Condition
  alias AlterneraProxy.Pipelines.Pipeline

  defp template(pattern), do: %{"type" => "path", "operator" => "template", "pattern" => pattern}

  defp condition_errors(pattern) do
    cs = Condition.changeset(%Condition{}, template(pattern))
    {cs.valid?, Enum.map(cs.errors, fn {field, {message, _}} -> {field, message} end)}
  end

  describe "the template's syntax" do
    test "a template of literal segments and named parameters is accepted" do
      for pattern <- ["/a/{id}", "/a/{id}/b/{n}", "/{id}", "/erp-sapi/v1/items/{part_no}"] do
        assert {true, []} = condition_errors(pattern), "expected #{pattern} to be accepted"
      end
    end

    test "a malformed template is refused, saying what is wrong" do
      for pattern <- ["/a/{}", "/a/{1x}", "/a/{id}/{id}", "/a//b", "/a/{id", "/a/x{id}"] do
        assert {false, errors} = condition_errors(pattern), "expected #{pattern} to be refused"
        assert {:pattern, message} = List.keyfind(errors, :pattern, 0)
        assert message =~ "template", "#{pattern}: #{message}"
      end
    end
  end

  describe "a pipeline write" do
    setup do
      {:ok, tenant: AlterneraProxy.TestHelpers.create_tenant()}
    end

    defp create(tenant, conditions, flow) do
      %{tenant_id: tenant.id, conditions: conditions, flow: flow}
      |> PipelineFactory.pipeline_attrs()
      |> then(
        &Ash.Changeset.for_create(Pipeline, :create, &1, authorize?: false, tenant: tenant.id)
      )
      |> Ash.create(tenant: tenant.id)
    end

    defp respond(body),
      do: %{
        "id" => "answer",
        "plugin" => "respond",
        "settings" => %{"status" => 200, "body" => body}
      }

    defp copy(from),
      do: %{
        "id" => "copy",
        "plugin" => "transform",
        "settings" => %{"source" => from, "target" => %{"in" => "vars", "name" => "seen"}}
      }

    defp message(error), do: Exception.message(error)

    test "with one template, reading its parameters, is accepted", %{tenant: tenant} do
      assert {:ok, _pipeline} =
               create(tenant, [template("/a/{id}")], [
                 copy(%{"in" => "path", "name" => "id"}),
                 respond("${path.id} of ${path}")
               ])
    end

    test "with two template conditions is refused", %{tenant: tenant} do
      assert {:error, error} =
               create(tenant, [template("/a/{id}"), template("/{x}/{y}")], [respond("ok")])

      assert message(error) =~ "one template"
    end

    test "a template reference to a parameter the template does not name is refused",
         %{tenant: tenant} do
      assert {:error, error} = create(tenant, [template("/a/{id}")], [respond("${path.x}")])
      assert message(error) =~ "path.x"
    end

    test "a path location naming a parameter the template does not name is refused",
         %{tenant: tenant} do
      assert {:error, error} =
               create(tenant, [template("/a/{id}")], [copy(%{"in" => "path", "name" => "x"})])

      assert message(error) =~ "x"
      assert message(error) =~ "template"
    end

    test "a parameter reference in a pipeline with no template is refused", %{tenant: tenant} do
      conditions = [%{"type" => "path", "operator" => "starts_with", "pattern" => "/a"}]
      assert {:error, error} = create(tenant, conditions, [respond("${path.id}")])
      assert message(error) =~ "path.id"
    end

    test "${path} alone needs no template", %{tenant: tenant} do
      conditions = [%{"type" => "path", "operator" => "starts_with", "pattern" => "/a"}]
      assert {:ok, _pipeline} = create(tenant, conditions, [respond("${path}")])
    end

    test "the path location cannot be written", %{tenant: tenant} do
      step = %{
        "id" => "write",
        "plugin" => "transform",
        "settings" => %{
          "source" => %{"in" => "vars", "name" => "v"},
          "target" => %{"in" => "path", "name" => "id"}
        }
      }

      assert {:error, _error} = create(tenant, [template("/a/{id}")], [step, respond("ok")])
    end
  end
end
