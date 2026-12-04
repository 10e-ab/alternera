defmodule Alternera.Testing.HooksTest do
  @moduledoc """
  `Testing` calls `Workers` through `Testing.Hooks`. The callers are tested
  where they always were, by the sweeps and staleness checks they start; this
  pins what moved with the inversion: that config names an implementation of the
  whole contract.
  """
  use ExUnit.Case, async: true

  alias Alternera.Application.TestingHooks
  alias Alternera.Testing.Hooks

  test "config names an implementation of every hook" do
    implementation = Application.fetch_env!(:alternera, :testing_hooks)
    assert implementation == TestingHooks
    assert Code.ensure_loaded?(implementation)

    for {name, arity} <- Hooks.behaviour_info(:callbacks) do
      assert function_exported?(implementation, name, arity), "#{name}/#{arity}"
    end
  end
end
