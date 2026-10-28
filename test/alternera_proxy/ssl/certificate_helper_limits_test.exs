defmodule AlterneraProxy.SSL.CertificateHelperLimitsTest do
  @moduledoc """
  Two smaller items of finding TLS-7 in `docs/PROXY_SECURITY_REVIEW.md`.

  CA generation ran `openssl` with whatever key size and validity the caller
  passed; the limits were the resource's, applied when the row was saved,
  after the key had been generated. And a CA key was written to disk with
  the default mode and restricted afterwards.
  """
  use ExUnit.Case, async: true

  import Bitwise, only: [&&&: 2]

  alias AlterneraProxy.SSL.CertificateHelper

  @params %{organization: "Limits Test", common_name: "Limits Test Root CA"}

  describe "generate_ca_certificate/1" do
    test "refuses a key size outside 2048..4096 without generating anything" do
      for key_size <- [1024, 2047, 4097, 16_384, "2048", :not_a_number] do
        assert {:error, message} =
                 CertificateHelper.generate_ca_certificate(Map.put(@params, :key_size, key_size))

        assert message =~ "key size"
      end
    end

    test "refuses a validity outside 1..7300 days without generating anything" do
      for validity_days <- [0, -1, 7301, "365"] do
        assert {:error, message} =
                 CertificateHelper.generate_ca_certificate(
                   Map.put(@params, :validity_days, validity_days)
                 )

        assert message =~ "validity"
      end
    end

    test "generates inside the limits, and with the defaults" do
      assert {:ok, %{cert_pem: "-----BEGIN CERTIFICATE-----" <> _, key_pem: key_pem}} =
               CertificateHelper.generate_ca_certificate(
                 Map.merge(@params, %{key_size: 2048, validity_days: 30})
               )

      assert key_pem =~ "PRIVATE KEY"
    end
  end

  describe "write_private_key_file!/2" do
    setup do
      dir = Path.join(System.tmp_dir!(), "key_file_test_#{Ecto.UUID.generate()}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      %{dir: dir, path: Path.join(dir, "ca-key.pem")}
    end

    test "leaves the key readable by its owner alone, in a directory that is too", ctx do
      :ok = CertificateHelper.write_private_key_file!(ctx.path, "KEY")

      assert File.read!(ctx.path) == "KEY"
      assert mode(ctx.path) == 0o600
      assert mode(ctx.dir) == 0o700
    end

    test "replaces a file that was open to others", ctx do
      File.write!(ctx.path, "OLD")
      File.chmod!(ctx.path, 0o644)

      :ok = CertificateHelper.write_private_key_file!(ctx.path, "NEW")

      assert File.read!(ctx.path) == "NEW"
      assert mode(ctx.path) == 0o600
    end
  end

  defp mode(path), do: File.stat!(path).mode &&& 0o777
end
