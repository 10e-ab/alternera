defmodule AlterneraProxyWeb.Components.AssertionBuilderOperatorsTest do
  @moduledoc """
  The assertion builder's operator dropdown and the evaluators that run the
  stored assertion are maintained separately. This test holds them together:
  an operator offered for a type must be one the type's evaluator accepts,
  otherwise the assertion saves fine and fails every execution with
  "Unknown operator".
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Testing.Assertions.Evaluator
  alias AlterneraProxyWeb.Components.AssertionBuilder

  test "every operator the builder offers is accepted by that type's evaluator" do
    evaluators = Evaluator.available_assertion_types()
    assert map_size(evaluators) > 0

    for {type, module} <- evaluators do
      offered = AssertionBuilder.get_operators_for_type(type)
      assert offered != [], "the builder offers no operators for #{type}"

      supported = module.supported_operators()

      for operator <- offered do
        assert operator in supported,
               "#{type}: the builder offers #{inspect(operator)} but " <>
                 "#{inspect(module)} supports only #{inspect(supported)}"
      end
    end
  end
end
