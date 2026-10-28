defmodule AlterneraProxy.Pipelines.ConditionChangesetTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Condition

  defp build(attrs), do: Condition.changeset(%Condition{}, attrs)

  test "case_sensitive: true is refused because no matcher reads it" do
    cs = build(%{"type" => "path", "pattern" => "/x", "case_sensitive" => true})
    refute cs.valid?

    assert {:case_sensitive, {message, _}} =
             Enum.find(cs.errors, &(elem(&1, 0) == :case_sensitive))

    assert message =~ "not supported"
  end

  test "case_sensitive: false is accepted" do
    cs = build(%{"type" => "path", "pattern" => "/x", "case_sensitive" => false})
    assert cs.valid?
  end

  describe "a method condition naming several methods" do
    # Both engines read a list value as "any of these"; the schema's string
    # `value` could not cast one, so validation refused what the matchers run.
    test "is accepted" do
      assert build(%{"type" => "method", "value" => ["GET", "POST"]}).valid?
      assert build(%{type: "method", value: ["GET"]}).valid?
    end

    test "is refused when an entry is not a method name" do
      for value <- [["GET", 1], ["GET", ""], []] do
        cs = build(%{"type" => "method", "value" => value})
        refute cs.valid?, "expected #{inspect(value)} to be refused"
        assert {:value, {message, _}} = Enum.find(cs.errors, &(elem(&1, 0) == :value))
        assert message =~ "list of method names"
      end
    end

    test "is still refused for other condition types, which read a single value" do
      refute build(%{"type" => "path", "value" => ["/a", "/b"]}).valid?
    end
  end

  describe "a proxy_user condition" do
    test "is accepted with a proxy user id" do
      assert build(%{"type" => "proxy_user", "value" => Ecto.UUID.generate()}).valid?
    end

    # A blank or malformed id can never equal an authenticated user's id.
    test "is refused without a valid id" do
      for value <- [nil, "", "alice"] do
        cs = build(%{"type" => "proxy_user", "value" => value})
        refute cs.valid?, "expected #{inspect(value)} to be refused"
        assert {:value, {message, _}} = Enum.find(cs.errors, &(elem(&1, 0) == :value))
        assert message =~ "id of a proxy user"
      end
    end
  end

  describe "the operator" do
    # An operator a type does not tell apart was read as the type's
    # default (equality): a path condition with `ends_with` saved and then
    # never matched what its author meant.
    test "an operator the type does not take is refused, naming the ones it does" do
      cs = build(%{"type" => "path", "operator" => "ends_with", "pattern" => "/health"})
      refute cs.valid?
      assert {:operator, {message, _}} = Enum.find(cs.errors, &(elem(&1, 0) == :operator))
      assert message =~ ~s("ends_with" is not an operator of a path condition)

      assert message =~
               "equals, equals_with_query, starts_with, contains, regex, matches, wildcard"
    end

    test "every operator the matcher tells apart is accepted" do
      for {type, operators} <- [
            {"path", ~w(equals equals_with_query starts_with contains regex matches wildcard)},
            {"url", ~w(equals equals_without_query starts_with contains regex matches wildcard)},
            {"host", ~w(equals wildcard matches starts_with contains regex)},
            {"headers",
             ~w(equals exists contains_key starts_with contains regex matches wildcard)},
            {"query", ~w(equals exists starts_with contains regex matches wildcard)},
            {"client_ip", ~w(equals starts_with contains regex in_list wildcard)},
            {"request_body", ~w(contains equals regex)}
          ],
          operator <- operators do
        assert build(%{"type" => type, "operator" => operator, "pattern" => "x", "value" => "x"}).valid?,
               "expected #{type} #{operator} to be accepted"
      end
    end

    test "= is a spelling of equals, where the type takes equals" do
      assert build(%{"type" => "header", "operator" => "=", "name" => "x-a", "value" => "1"}).valid?

      assert build(%{"type" => "method", "operator" => "=", "value" => "GET"}).valid?
      refute build(%{"type" => "path", "operator" => "==", "pattern" => "/x"}).valid?
    end

    test "no operator, or an empty one, takes the type's default" do
      assert build(%{"type" => "path", "pattern" => "/x"}).valid?
      assert build(%{"type" => "path", "operator" => "", "pattern" => "/x"}).valid?
    end

    test "a type that ignores its operator takes equals only" do
      assert build(%{"type" => "method", "operator" => "equals", "value" => "GET"}).valid?
      refute build(%{"type" => "method", "operator" => "not_equals", "value" => "GET"}).valid?
      refute build(%{"type" => "port", "operator" => "in_list", "value" => "443"}).valid?
    end

    test "a type whose operator is not checked keeps what it has" do
      assert build(%{
               "type" => "request_body_json",
               "operator" => "json_path",
               "json_path" => "$.a"
             }).valid?

      assert build(%{"type" => "user_agent", "operator" => "matches", "pattern" => "curl*"}).valid?
    end
  end
end
