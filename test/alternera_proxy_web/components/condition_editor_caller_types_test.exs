defmodule AlterneraProxyWeb.Components.ConditionEditorCallerTypesTest do
  @moduledoc """
  The caller conditions (`caller_group`, `caller_scope`) are offered only
  under the `client_auth` licence, which is what signs a caller in, and the
  tests editor leaves them out.
  """
  # async: false — sets the global :features application env (client_auth).
  use ExUnit.Case, async: false

  alias AlterneraProxyWeb.Components.ConditionEditor

  setup do
    original = Application.fetch_env(:alternera_proxy, :features)

    on_exit(fn ->
      case original do
        {:ok, value} -> Application.put_env(:alternera_proxy, :features, value)
        :error -> Application.delete_env(:alternera_proxy, :features)
      end
    end)

    :ok
  end

  defp put_client_auth(enabled?) do
    features = Map.new(Application.get_env(:alternera_proxy, :features, %{}))
    Application.put_env(:alternera_proxy, :features, Map.put(features, :client_auth, enabled?))
  end

  defp types(list), do: Enum.map(list, &elem(&1, 1))

  test "with the licence, the match and the branches offer both" do
    put_client_auth(true)

    assert {"Caller Scope", "caller_scope"} in ConditionEditor.match_types()
    assert "caller_group" in types(ConditionEditor.match_types())
    assert "caller_scope" in types(ConditionEditor.node_types("request"))

    assert ConditionEditor.default_condition("caller_scope", "name") ==
             %{"type" => "caller_scope", "value" => ""}
  end

  test "without it, neither is offered" do
    put_client_auth(false)

    refute "caller_scope" in types(ConditionEditor.match_types())
    refute "caller_group" in types(ConditionEditor.match_types())
    refute "caller_scope" in types(ConditionEditor.node_types("request"))
  end

  test "each can be left out on its own" do
    put_client_auth(true)

    offered = types(ConditionEditor.match_types(caller_scope: false))
    assert "caller_group" in offered
    refute "caller_scope" in offered
  end
end
