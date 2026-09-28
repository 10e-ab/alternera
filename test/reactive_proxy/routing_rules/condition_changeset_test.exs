defmodule ReactiveProxy.RoutingRules.ConditionChangesetTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.RoutingRules.Condition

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
end
