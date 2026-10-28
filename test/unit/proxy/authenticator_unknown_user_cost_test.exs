defmodule AlterneraProxy.Proxy.AuthenticatorUnknownUserCostTest do
  @moduledoc """
  A password that cannot match still costs a Bcrypt verification (finding
  FWD-6 of `docs/PROXY_SECURITY_REVIEW.md`).

  A username nobody has, and a user who does not authenticate by password,
  used to be refused without hashing anything, so they answered faster than
  a wrong password for a real user and the difference told the two apart.
  Timing a hash in a test would be a flake; the test watches for the call
  instead, with a call trace on this process, where the authenticator runs.
  A process is not sent its own trace, so a second one receives it and
  passes it on.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Proxy.Authenticator

  setup do
    Authenticator.start_test_instance(self())

    # A trace pattern matches nothing in a module that is not loaded yet.
    Code.ensure_loaded!(Bcrypt)
    :erlang.trace_pattern({Bcrypt, :no_user_verify, :_}, true, [])
    :erlang.trace_pattern({Bcrypt, :verify_pass, 2}, true, [])
    test_pid = self()
    tracer = spawn_link(fn -> forward_traces(test_pid) end)
    :erlang.trace(self(), true, [:call, {:tracer, tracer}])

    on_exit(fn ->
      :erlang.trace_pattern({Bcrypt, :no_user_verify, :_}, false, [])
      :erlang.trace_pattern({Bcrypt, :verify_pass, 2}, false, [])
    end)

    {:ok, tenant: create_tenant()}
  end

  defp forward_traces(test_pid) do
    receive do
      {:trace, _pid, :call, _mfa} = trace -> send(test_pid, trace)
    end

    forward_traces(test_pid)
  end

  defp basic(username, password) do
    %{"proxy-authorization" => "Basic " <> Base.encode64("#{username}:#{password}")}
  end

  defp hashed? do
    receive do
      {:trace, _pid, :call, {Bcrypt, function, _args}}
      when function in [:no_user_verify, :verify_pass] ->
        true
    after
      # The trace comes by way of the forwarding process.
      200 -> false
    end
  end

  test "a wrong password for a real user is hashed (the baseline)", %{tenant: tenant} do
    user = create_proxy_user(tenant, %{auth_methods: [:password], auth_match: :any})

    assert {:error, :authentication_failed} =
             Authenticator.authenticate(basic(user.username, "wrong"))

    assert hashed?()
  end

  test "an unknown username costs a hash too" do
    assert {:error, :authentication_failed} =
             Authenticator.authenticate(
               basic("nobody-#{System.unique_integer([:positive])}", "x")
             )

    assert hashed?()
  end

  test "so does a user who does not authenticate by password", %{tenant: tenant} do
    user = create_proxy_user(tenant, %{auth_methods: [:ip], auth_match: :any})

    assert {:error, :authentication_failed} =
             Authenticator.authenticate(basic(user.username, "x"))

    assert hashed?()
  end
end
