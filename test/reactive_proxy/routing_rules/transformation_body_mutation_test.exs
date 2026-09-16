defmodule ReactiveProxy.RoutingRules.TransformationBodyMutationTest do
  @moduledoc """
  Feature 024 / FR-027 / T064: body-mutating transformation types are
  refused at the Transformation changeset.

  See docs/BODY_MUTATION_DEPRECATION.md.
  """

  use ExUnit.Case, async: true

  alias ReactiveProxy.RoutingRules.Transformation

  defp build(attrs) do
    Transformation.changeset(%Transformation{}, attrs)
  end

  defp has_error?(changeset, field) do
    changeset.errors |> Enum.any?(fn {f, _} -> f == field end)
  end

  describe "refused: type 'body' + body-mutating action" do
    for action <- ["replace", "append", "prepend", "regex_replace"] do
      test "type=body action=#{action} is refused" do
        cs = build(%{"type" => "body", "action" => unquote(action), "value" => "x"})
        refute cs.valid?
        assert has_error?(cs, :action)

        {message, _} =
          Enum.find(cs.errors, fn {field, _} -> field == :action end) |> elem(1)

        assert message =~ "FR-027"
        assert message =~ "BODY_MUTATION_DEPRECATION"
      end
    end
  end

  describe "refused: dotted body-mutating types" do
    for type <- ~w(body.replace body.append body.prepend body.regex_replace
                   body.json_set body.json_remove body.json_merge) do
      test "type=#{type} is refused" do
        cs = build(%{"type" => unquote(type), "value" => "x"})
        refute cs.valid?
        assert has_error?(cs, :type)
      end
    end
  end

  describe "refused: XML body-mutating types" do
    for type <- ~w(xml_set xml_remove xml_add_element xml_set_attribute) do
      test "type=#{type} is refused" do
        cs =
          build(%{
            "type" => unquote(type),
            "element" => "foo",
            "value" => "bar"
          })

        refute cs.valid?
        assert has_error?(cs, :type)
      end
    end
  end

  describe "allowed: non-body transformations are unaffected" do
    test "header replace still allowed" do
      cs = build(%{"type" => "header", "action" => "replace", "field" => "X", "value" => "Y"})
      assert cs.valid?
    end

    test "header add still allowed" do
      cs = build(%{"type" => "header", "action" => "add", "field" => "X", "value" => "Y"})
      assert cs.valid?
    end

    test "url rewrite still allowed" do
      cs = build(%{"type" => "url", "action" => "replace", "value" => "http://x.test/y"})
      assert cs.valid?
    end

    test "method change still allowed" do
      cs = build(%{"type" => "method", "value" => "POST"})
      assert cs.valid?
    end

    test "query param append still allowed" do
      cs =
        build(%{"type" => "query_param", "action" => "append", "field" => "k", "value" => "v"})

      assert cs.valid?
    end

    test "path rewrite still allowed" do
      cs = build(%{"type" => "path", "action" => "replace", "value" => "/new"})
      assert cs.valid?
    end
  end

  describe "retired?/1" do
    # The editor renders stored transformations and needs the changeset's
    # answer for a rule written before the retirement, not a copy of the lists.
    test "agrees with the changeset on every retired form" do
      for t <- [
            %{"type" => "body", "action" => "replace"},
            %{"type" => "body.json_set"},
            %{"type" => "xml_set"}
          ] do
        assert Transformation.retired?(t)
        refute build(t).valid?
      end
    end

    test "agrees with the changeset on the kinds still allowed" do
      for t <- [
            %{"type" => "headers", "add" => %{"x" => "1"}},
            %{"type" => "path", "action" => "replace", "value" => "/new"}
          ] do
        refute Transformation.retired?(t)
        assert build(t).valid?
      end
    end

    test "answers false for anything that is not a transformation" do
      refute Transformation.retired?("not a map")
    end
  end
end
