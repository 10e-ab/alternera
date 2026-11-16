defmodule AlterneraProxy.Licensing.LicenseTest do
  use ExUnit.Case, async: true

  import AlterneraProxy.LicenseFixtures

  alias AlterneraProxy.Licensing.License

  setup do
    {pub, priv} = keypair()
    %{pub: pub, priv: priv}
  end

  describe "parse/2" do
    test "accepts a key signed with the matching private key", %{pub: pub, priv: priv} do
      assert {:ok, %License{} = license} = License.parse(token(priv), pub)
      assert license.id == "lic_test"
      assert license.name == "Acme AB"
      assert license.issued == ~D[2026-01-01]
      assert license.expires == ~D[2030-01-01]
      assert license.features == nil
    end

    test "tolerates surrounding whitespace", %{pub: pub, priv: priv} do
      assert {:ok, _} = License.parse("  " <> token(priv) <> "\n", pub)
    end

    test "rejects a key signed by another pair", %{pub: pub} do
      {_other_pub, other_priv} = keypair()
      assert {:error, :bad_signature} = License.parse(token(other_priv), pub)
    end

    test "rejects a payload edited after signing", %{pub: pub, priv: priv} do
      "RPL1-" <> body = token(priv)
      blob = Base.url_decode64!(body, padding: false)
      size = byte_size(blob) - 64
      <<payload::binary-size(^size), sig::binary-size(64)>> = blob
      edited = String.replace(payload, "2030-01-01", "2099-01-01")
      tampered = "RPL1-" <> Base.url_encode64(edited <> sig, padding: false)
      assert {:error, :bad_signature} = License.parse(tampered, pub)
    end

    test "names each malformed-shape failure", %{pub: pub, priv: priv} do
      assert {:error, :bad_prefix} = License.parse("RPL2-abc", pub)
      assert {:error, :bad_prefix} = License.parse("", pub)
      assert {:error, :bad_encoding} = License.parse("RPL1-not*base64", pub)

      assert {:error, :too_short} =
               License.parse("RPL1-" <> Base.url_encode64("short", padding: false), pub)

      assert {:error, {:bad_payload, _}} =
               License.parse(token(priv, %{raw_payload: "not json"}), pub)

      assert {:error, {:bad_payload, _}} = License.parse(token(priv, %{raw_payload: "[1]"}), pub)
    end

    test "requires the fields it relies on", %{pub: pub, priv: priv} do
      assert {:error, {:bad_payload, "unsupported payload version 2"}} =
               License.parse(token(priv, %{v: 2}), pub)

      assert {:error, {:bad_payload, "missing or empty name"}} =
               License.parse(token(priv, %{name: ""}), pub)

      assert {:error, {:bad_payload, "missing or empty id"}} =
               License.parse(token(priv, %{id: :drop}), pub)

      assert {:error, {:bad_payload, "expires is not an ISO date"}} =
               License.parse(token(priv, %{expires: "next year"}), pub)

      assert {:error, {:bad_payload, "features must be a list of strings"}} =
               License.parse(token(priv, %{features: "metrics"}), pub)
    end

    test "issued and features are optional", %{pub: pub, priv: priv} do
      assert {:ok, %License{issued: nil, features: nil}} =
               License.parse(token(priv, %{issued: :drop}), pub)

      assert {:ok, %License{features: ["metrics", "variables"]}} =
               License.parse(token(priv, %{features: ["metrics", "variables"]}), pub)
    end

    test "a feature since renamed is read under its new name", %{pub: pub, priv: priv} do
      assert {:ok, %License{features: ["pipeline_triggers", "metrics"]} = license} =
               License.parse(token(priv, %{features: ["pipeline_schedules", "metrics"]}), pub)

      assert License.grants?(license, :pipeline_triggers)
    end
  end

  describe "state/2" do
    setup %{pub: pub, priv: priv} do
      {:ok, license} = License.parse(token(priv, %{expires: "2026-09-30"}), pub)
      %{license: license}
    end

    test "valid, expiring, grace, expired", %{license: license} do
      assert License.state(license, ~D[2026-08-01]) == :valid
      assert License.state(license, ~D[2026-08-31]) == :expiring
      assert License.state(license, ~D[2026-09-30]) == :expiring
      assert License.state(license, ~D[2026-10-01]) == :grace
      assert License.state(license, ~D[2026-10-14]) == :grace
      assert License.state(license, ~D[2026-10-15]) == :expired
    end

    test "active? covers the grace period and stops after it", %{license: license} do
      assert License.active?(license, ~D[2026-09-30])
      assert License.active?(license, ~D[2026-10-14])
      refute License.active?(license, ~D[2026-10-15])
    end

    test "grace_days_left counts today and reaches 1 on the last grace day", %{license: license} do
      assert License.grace_days_left(license, ~D[2026-09-30]) == 0
      assert License.grace_days_left(license, ~D[2026-10-01]) == 14
      assert License.grace_days_left(license, ~D[2026-10-14]) == 1
      assert License.grace_days_left(license, ~D[2026-10-15]) == 0
    end

    test "days_left is signed", %{license: license} do
      assert License.days_left(license, ~D[2026-09-29]) == 1
      assert License.days_left(license, ~D[2026-10-02]) == -2
    end
  end

  describe "full?/1 and grants?/2" do
    test "a key without features is full and grants nothing by name", %{pub: pub, priv: priv} do
      {:ok, license} = License.parse(token(priv), pub)
      assert License.full?(license)
      refute License.grants?(license, :metrics)
    end

    test "a subset key grants only the listed features", %{pub: pub, priv: priv} do
      {:ok, license} = License.parse(token(priv, %{features: ["metrics"]}), pub)
      refute License.full?(license)
      assert License.grants?(license, :metrics)
      refute License.grants?(license, :variables)
    end
  end
end
