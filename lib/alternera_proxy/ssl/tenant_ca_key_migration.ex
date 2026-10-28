defmodule AlterneraProxy.SSL.TenantCaKeyMigration do
  @moduledoc """
  Moves tenant CA private keys onto the Cloak vault, and recovers rows whose
  stored ciphertext can no longer be decrypted.

  ## Why a recovery path exists at all

  Tenant CA keys used to be wrapped in an envelope keyed on
  `sha256("<secret_key_base>:<tenant_id>")`. `secret_key_base` has the
  cookie-signing secret's lifecycle, not a certificate authority's, so changing
  it orphans every stored CA key — and silently, because the interception path
  reads the plaintext `ca-key.pem` it already materialised and never consults
  the database copy again. A tenant in that state keeps intercepting until the
  SSL storage directory is cleared, at which point it drops to HTTPS
  passthrough permanently.

  Recovery is only sound because the disk copy can be *proven* to belong to the
  row: `recover/1` compares the RSA modulus of the on-disk private key against
  the modulus in that row's own `ca_cert_pem` and refuses any row where they
  differ or where either side fails to parse. A row is never rewritten on a
  guess, and a row that cannot be read is reported rather than overwritten.

  This module is the single implementation. `scripts/recover_tenant_ca_keys.exs`
  drives it over RPC on a dev instance, and `AlterneraProxy.Release` exposes it
  to a production release, where loose `.exs` scripts are not shipped. Both run
  the same code, which matters for an operation that writes private keys.
  """

  require Logger

  alias AlterneraProxy.Repo
  alias AlterneraProxy.SSL.CertificateHelper
  alias AlterneraProxy.Vault
  alias Ecto.Adapters.SQL

  @typedoc """
  Per-row assessment. `:healthy` needs nothing; `:recoverable` can be rebuilt
  from disk; the remaining three are refusals and are never written.
  """
  @type state ::
          :healthy | :recoverable | :recovered | :missing_plaintext | :unparsable | :mismatch

  @type row :: %{
          id: String.t(),
          tenant_id: String.t(),
          name: String.t() | nil,
          active: boolean(),
          state: state(),
          modulus: String.t() | nil,
          detail: String.t() | nil
        }

  @doc """
  Assess every tenant CA key without writing anything.
  """
  @spec analyze() :: [row()]
  def analyze, do: recover(apply: false).rows

  @doc """
  Assess every tenant CA key and, with `apply: true`, rewrite the recoverable
  ones under the Cloak vault.

  Returns counts plus the per-row detail. Plaintext key material is never
  included in the result — only a short modulus fingerprint, so two sides can
  be shown to agree without putting a key in a log.

  The verification steps before each write are assertions on purpose: a
  re-encrypted value that does not read back byte-identically, or that is not
  tagged `AES.GCM.V2`, aborts the run rather than warning and continuing.
  """
  @spec recover(keyword()) :: %{
          rows: [row()],
          healthy: non_neg_integer(),
          recovered: non_neg_integer(),
          recoverable: non_neg_integer(),
          refused: non_neg_integer()
        }
  def recover(opts \\ []) do
    apply? = Keyword.get(opts, :apply, false)

    rows =
      fetch_rows()
      |> Enum.map(&assess/1)
      |> Enum.map(fn
        {%{state: :recoverable} = row, plaintext} when apply? -> persist!(row, plaintext)
        {row, _plaintext} -> row
      end)

    %{
      rows: rows,
      healthy: count(rows, :healthy),
      recovered: count(rows, :recovered),
      recoverable: count(rows, :recoverable),
      refused: Enum.count(rows, &(&1.state in [:missing_plaintext, :unparsable, :mismatch]))
    }
  end

  @doc """
  Path of the materialised CA key for a certificate row.

  Mirrors the derivation in `CertificateManager.activate_tenant_certificate/2`,
  whose helper is private. Note it deliberately does NOT reuse
  `build_tenant_cert_directory/2` from that module: that one appends a
  `domains` segment and addresses minted leaf certificates, not the CA.

  Honours the `:storage_paths` application env, so an instance that relocates
  SSL storage is looked up where its files actually are.
  """
  @spec ca_key_path(String.t(), String.t()) :: String.t()
  def ca_key_path(tenant_id, cert_id) do
    ssl_base_dir = Path.dirname(storage_paths()[:ca_cert_file] || "priv/ssl/ca-cert.pem")

    Path.join([
      ssl_base_dir,
      "tenants",
      tenant_id,
      "certificates",
      "cert-#{cert_id}",
      "ca-key.pem"
    ])
  end

  @doc """
  RSA modulus of a PEM-encoded private key. Raises on anything it cannot read,
  which callers turn into a refusal — fail closed, never "probably this key".
  """
  @spec modulus_from_key(binary()) :: integer()
  def modulus_from_key(pem) do
    [entry] = :public_key.pem_decode(pem)

    case :public_key.pem_entry_decode(entry) do
      {:RSAPrivateKey, _ver, modulus, _e, _d, _p, _q, _e1, _e2, _c, _other} -> modulus
      other -> raise "unsupported private key type: #{inspect(elem(other, 0))}"
    end
  end

  @doc """
  RSA modulus from the subject public key of a PEM-encoded certificate.
  """
  @spec modulus_from_cert(binary()) :: integer()
  def modulus_from_cert(pem) do
    [{:Certificate, der, _}] = :public_key.pem_decode(pem)

    # :otp decoding yields the public key as an #'RSAPublicKey'{} record
    # directly, so no second decode of the bit string is needed.
    {:OTPCertificate, tbs, _sig_alg, _sig} = :public_key.pkix_decode_cert(der, :otp)
    {:OTPSubjectPublicKeyInfo, _algo, public_key} = elem(tbs, 7)
    {:RSAPublicKey, modulus, _exponent} = public_key

    modulus
  end

  @doc """
  Cloak cipher tag of a stored value, for telling a vault ciphertext from the
  retired envelope at a glance.
  """
  @spec cipher_tag(binary()) :: String.t()
  def cipher_tag(ciphertext) when byte_size(ciphertext) >= 12 do
    ciphertext |> binary_part(0, 12) |> String.replace(<<1, 10>>, "")
  end

  def cipher_tag(_), do: "<too short>"

  defp fetch_rows do
    sql =
      "select id::text, tenant_id::text, name, active, ca_cert_pem, ca_key_pem_encrypted " <>
        "from tenant_certificates where ca_key_pem_encrypted is not null order by id"

    %{rows: rows} = SQL.query!(Repo, sql, [])
    rows
  end

  defp assess([id, tenant_id, name, active, cert_pem, blob]) do
    base = %{
      id: id,
      tenant_id: tenant_id,
      name: name,
      active: active,
      state: :healthy,
      modulus: nil,
      detail: nil
    }

    case CertificateHelper.decrypt_private_key(blob, tenant_id) do
      {:ok, _plaintext} -> {base, nil}
      {:error, reason} -> from_disk(base, cert_pem, reason)
    end
  end

  defp from_disk(base, cert_pem, reason) do
    path = ca_key_path(base.tenant_id, base.id)

    case File.read(path) do
      {:ok, disk_pem} ->
        verify(base, disk_pem, cert_pem, reason)

      {:error, posix} ->
        detail =
          "stored key #{inspect(reason)} and no plaintext at #{path} (#{inspect(posix)}) — " <>
            "unrecoverable without issuing a new CA"

        {%{base | state: :missing_plaintext, detail: detail}, nil}
    end
  end

  defp verify(base, disk_pem, cert_pem, reason) do
    key_modulus = modulus_from_key(disk_pem)
    cert_modulus = modulus_from_cert(cert_pem)

    if key_modulus == cert_modulus do
      {%{
         base
         | state: :recoverable,
           modulus: fingerprint(key_modulus),
           detail: "stored key #{inspect(reason)}; disk plaintext matches this row's certificate"
       }, disk_pem}
    else
      {%{
         base
         | state: :mismatch,
           detail: "on-disk key does not match this row's certificate; it belongs to another CA"
       }, nil}
    end
  rescue
    e ->
      {%{base | state: :unparsable, detail: "could not parse key or certificate: #{inspect(e)}"},
       nil}
  end

  defp persist!(row, plaintext) do
    ciphertext = Vault.encrypt!(plaintext)

    {:ok, ^plaintext} = Vault.safe_decrypt(ciphertext)
    "AES.GCM.V2" = cipher_tag(ciphertext)

    {:ok, %{num_rows: 1}} =
      SQL.query(
        Repo,
        "update tenant_certificates set ca_key_pem_encrypted = $1 where id::text = $2",
        [ciphertext, row.id]
      )

    Logger.info(
      "[TenantCaKeyMigration] recovered CA key for tenant #{row.tenant_id} " <>
        "cert #{row.id} from materialised plaintext"
    )

    %{row | state: :recovered}
  end

  # Short, non-secret identifier for a modulus.
  defp fingerprint(modulus) do
    :crypto.hash(:sha256, :binary.encode_unsigned(modulus))
    |> Base.encode16(case: :lower)
    |> String.slice(0, 16)
  end

  defp count(rows, state), do: Enum.count(rows, &(&1.state == state))

  defp storage_paths, do: Application.get_env(:alternera_proxy, :storage_paths, [])
end
