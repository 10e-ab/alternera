defmodule AlterneraProxy.LicensingFeaturesTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Licensing

  # Calls go through apply/3 where a literal call would let the compiler
  # infer the answer and flag the assertion as always true.
  defp call(fun, args), do: apply(Licensing, fun, args)

  test "features/0 lists every feature feature_enabled?/1 accepts" do
    features = call(:features, [])
    refute Enum.empty?(features)
    for feature <- features, do: assert(is_boolean(Licensing.feature_enabled?(feature)))
    assert_raise ArgumentError, fn -> call(:feature_enabled?, [:no_such_feature]) end
  end

  test "free_features/0 is a subset of features/0" do
    free = call(:free_features, [])
    refute Enum.empty?(free)
    assert Enum.all?(free, &(&1 in Licensing.features()))
  end

  test "every feature has a one-sentence description that never says Pro" do
    for feature <- call(:features, []) do
      description = call(:description, [feature])
      assert String.ends_with?(description, "."), "#{feature}: not a sentence"
      refute description =~ ~r/\bpro\b/i, "#{feature}: says Pro"
    end
  end

  test "description/1 refuses an unknown feature" do
    assert_raise FunctionClauseError, fn -> call(:description, [:no_such_feature]) end
  end
end
