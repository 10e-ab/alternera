defmodule AlterneraProxy.SSL.TrustedRootsFixtures do
  @moduledoc """
  Sample roots for the trust store's tests, read from the CA bundle the
  `castore` dependency ships, and Mozilla's list of removed roots built from
  them (`AlterneraProxy.SSL.MozillaRemovedRoots.t()`).
  """

  alias AlterneraProxy.SSL.RootCertificate

  @doc "Real root certificates, each described as the store describes it, with its DER."
  def sample_roots do
    CAStore.file_path()
    |> File.read!()
    |> :public_key.pem_decode()
    |> Enum.flat_map(fn
      {:Certificate, der, :not_encrypted} ->
        case RootCertificate.describe_der(der) do
          {:ok, root} -> [root]
          :error -> []
        end

      _other ->
        []
    end)
  end

  @doc "Mozilla's list naming `roots` as removed."
  def removed_list(roots, sha256 \\ "list-1") do
    %{
      sha256: sha256,
      roots:
        Enum.map(roots, fn root ->
          %{
            fingerprint_sha256: root.fingerprint_sha256,
            label: root.label,
            organization: root.organization,
            removed_in: "NSS 3.132, Firefox 160",
            removal_ref: "https://bugzilla.mozilla.org/show_bug.cgi?id=2084101"
          }
        end)
    }
  end

  @doc "Mozilla's report as CSV, naming `roots`, as the CCADB serves it."
  def removed_csv(roots) do
    header =
      ~s("Owner","Certificate Issuer Organization","Root Certificate Name","SHA-256 Fingerprint",) <>
        ~s("NSS Release When Removed","Firefox Release When Removed","Removal Bug No. or Date"\r\n)

    rows =
      Enum.map(roots, fn root ->
        fp = root.fingerprint_sha256 |> String.upcase()

        [
          "Owner, Inc.",
          root.organization || "",
          root.label,
          fp,
          "NSS 3.132",
          "Firefox 160",
          "https://bugzilla.mozilla.org/show_bug.cgi?id=2084101"
        ]
        |> Enum.map_join(",", &(~s(") <> String.replace(&1, ~s("), ~s("")) <> ~s(")))
        |> Kernel.<>("\r\n")
      end)

    IO.iodata_to_binary([header | rows])
  end
end
