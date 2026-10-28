defmodule AlterneraProxy.ScopedEnvTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.ScopedEnv

  # Unset in every environment, so the global value is the default.
  @key :scoped_env_test_key

  test "reads the application env when nothing is overridden" do
    assert ScopedEnv.get(@key) == nil
    assert ScopedEnv.get(@key, :fallback) == :fallback
  end

  test "an override is seen by the test process and its Tasks" do
    ScopedEnv.put_test_override(@key, "/tmp/scoped")

    assert ScopedEnv.get(@key) == "/tmp/scoped"
    assert Task.await(Task.async(fn -> ScopedEnv.get(@key) end)) == "/tmp/scoped"
  end

  test "an override of false still wins over the default" do
    ScopedEnv.put_test_override(@key, false)

    assert ScopedEnv.get(@key, :fallback) == false
  end

  test "an override is invisible to processes outside the test's tree" do
    ScopedEnv.put_test_override(@key, "/tmp/scoped")
    parent = self()

    # A bare spawn has no `$callers`, like another test's process.
    spawn(fn -> send(parent, {:seen, ScopedEnv.get(@key)}) end)

    assert_receive {:seen, nil}
  end
end
