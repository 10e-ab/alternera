defmodule AlterneraProxy.Plugin.Provisional.ChildEnvTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Plugin.Provisional.ChildEnv

  @inherited %{
    "PATH" => "/usr/bin",
    "JAVA_HOME" => "/opt/java",
    "CLOAK_KEY" => "k",
    "DATABASE_URL" => "ecto://u:p@h/db",
    "SECRET_KEY_BASE" => "s",
    "RELEASE_COOKIE" => "c",
    "ASSISTANT_PROVIDER_API_KEY" => "a"
  }

  test "without_proxy_secrets/1 unsets the proxy's secrets and nothing else" do
    unset = ChildEnv.without_proxy_secrets(@inherited)

    assert Enum.sort(unset) ==
             Enum.sort([
               {~c"CLOAK_KEY", false},
               {~c"DATABASE_URL", false},
               {~c"SECRET_KEY_BASE", false},
               {~c"RELEASE_COOKIE", false},
               {~c"ASSISTANT_PROVIDER_API_KEY", false}
             ])
  end

  test "only/2 unsets everything outside the allowlist" do
    unset = ChildEnv.only(["PATH"], @inherited)

    assert {~c"JAVA_HOME", false} in unset
    assert {~c"CLOAK_KEY", false} in unset
    refute Enum.any?(unset, fn {name, _} -> name == ~c"PATH" end)
  end
end
