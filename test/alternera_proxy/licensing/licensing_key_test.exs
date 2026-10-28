defmodule AlterneraProxy.LicensingKeyTest do
  @moduledoc """
  `Licensing.activate/1` and what a loaded key does to `pro?/0` and
  `feature_enabled?/1`, without a database. Mutates the application env,
  hence `async: false`.
  The boot log lines are not asserted: the test config runs Logger at level
  `:none`, so `capture_log` sees nothing; `status/0` carries the same facts.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import AlterneraProxy.LicenseFixtures

  alias AlterneraProxy.Licensing

  setup do
    # The suite compiles with `pro: true`; turn it off for this process tree so
    # the key is the only thing that can make pro?() true.
    Licensing.put_test_override(:pro, false)
    {pub, priv} = keypair()
    %{pub: pub, priv: priv}
  end

  test "no key: Free mode, status :none" do
    assert %{state: :none, license: nil} = Licensing.status()
    refute Licensing.pro?()
    refute Licensing.feature_enabled?(:metrics)
  end

  test "a valid full key makes the installation PRO", %{pub: pub, priv: priv} do
    capture_log(fn -> load(token(priv), pub) end)

    assert %{state: :valid, license: %{name: "Acme AB"}} = Licensing.status()
    assert Licensing.pro?()
    assert Licensing.feature_enabled?(:metrics)
    assert Licensing.license().id == "lic_test"
  end

  test "a subset key enables its features without making the installation PRO", %{
    pub: pub,
    priv: priv
  } do
    capture_log(fn -> load(token(priv, %{features: ["metrics"]}), pub) end)
    refute Licensing.pro?()
    assert Licensing.feature_enabled?(:metrics)
    refute Licensing.feature_enabled?(:variables)
    # Free features stay free whatever the key says.
    assert Licensing.feature_enabled?(:secure_ingress)
  end

  test "a key past its grace period licenses nothing", %{pub: pub, priv: priv} do
    capture_log(fn -> load(token(priv, %{expires: "2020-01-01"}), pub) end)
    assert %{state: :expired} = Licensing.status()
    refute Licensing.pro?()
  end

  test "a key inside its grace period still licenses", %{pub: pub, priv: priv} do
    yesterday = Date.utc_today() |> Date.add(-1) |> Date.to_iso8601()
    capture_log(fn -> load(token(priv, %{expires: yesterday}), pub) end)
    assert %{state: :grace, days_left: -1} = Licensing.status()
    assert Licensing.pro?()
  end

  test "a key that does not verify logs an error and leaves Free mode", %{pub: pub} do
    {_pub, other_priv} = keypair()
    capture_log(fn -> load(token(other_priv), pub) end)
    assert %{state: :invalid, reason: :bad_signature} = Licensing.status()
    refute Licensing.pro?()
  end
end
