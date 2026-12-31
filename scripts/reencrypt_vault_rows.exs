# Promotes Cloak AES.GCM.V1 ciphertexts to AES.GCM.V2 by decrypting and
# re-encrypting each value through the vault, so rows written under a retired
# key move onto the current one.
#
# DRY RUN unless --apply is given.
#
# Run over RPC against the LIVE container — never via host `mix`, which writes
# the shared _build volume and takes the running server down:
#
#   elixir --name mig@127.0.0.1 --cookie alternera_secret --erl "-kernel inet_dist_use_interface {127,0,0,1}" \
#     scripts/reencrypt_vault_rows.exs [--apply]
#
# Scope note: `tenant_certificates.ca_key_pem_encrypted` IS now covered, by a
# second pass at the bottom of this script. Those rows may carry either format
# — the retired `sha256("#{secret_key_base}:#{tenant_id}")` envelope from
# `Alternera.SSL.CertificateHelper`, or a Cloak ciphertext — so they go
# through `CertificateHelper.decrypt_private_key/2`, which reads both, rather
# than through `Vault.safe_decrypt/1` directly.

node = :"alternera@127.0.0.1"
apply? = "--apply" in System.argv()

IO.puts(if apply?, do: "=== APPLY MODE (writes) ===", else: "=== DRY RUN (no writes) ===")

# EVERY plain-Cloak column in the schema. The stopping condition in the runbook
# ("only once every row reports AES.GCM.V2") and runtime.exs's "drop the retired
# entry once nothing decrypts as V1" are only true if this list is complete —
# a column missing here is a column that silently keeps V1 ciphertexts and
# becomes unreadable the moment the retired cipher is removed. Cross-check with:
#
#   select table_name, column_name from information_schema.columns
#   where column_name like 'encrypted%' or column_name like '%_encrypted';
#
# `tenant_certificates.ca_key_pem_encrypted` is deliberately absent: it may hold
# the legacy envelope and gets its own pass at the bottom of this script.
targets = [
  {"auth_profiles", "encrypted_client_secret"},
  {"auth_profiles", "encrypted_password"},
  {"auth_profiles", "encrypted_refresh_token"},
  {"auth_profiles", "encrypted_static_token"},
  {"client_api_keys", "digest_encrypted"},
  {"client_api_keys_removed", "digest_encrypted"},
  {"endpoint_certificates", "key_pem_encrypted"},
  {"observatory_targets", "encrypted_load_api_key"},
  {"observatory_targets", "encrypted_system_api_key"},
  {"observatory_targets", "encrypted_system_api_key_2"},
  {"server_certificates", "key_pem_encrypted"},
  {"upstream_client_certificates", "key_pem_encrypted"},
  {"variables", "encrypted_value"}
]

cipher_tag = fn ciphertext ->
  ciphertext |> binary_part(0, 12) |> String.replace(<<1, 10>>, "")
end

{migrated, skipped, failed} =
  Enum.reduce(targets, {0, 0, 0}, fn {table, col}, acc ->
    query = "select id::text, #{col} from #{table} where #{col} is not null order by id"

    {:ok, %{rows: rows}} =
      :rpc.call(node, Ecto.Adapters.SQL, :query, [Alternera.Repo, query, []])

    Enum.reduce(rows, acc, fn [id, ciphertext], {migrated, skipped, failed} ->
      short = String.slice(id, 0, 8)

      if cipher_tag.(ciphertext) == "AES.GCM.V2" do
        IO.puts("SKIP     #{table}.#{col} #{short} — already V2")
        {migrated, skipped + 1, failed}
      else
        # Read BEFORE writing. A row that cannot be decrypted is reported and
        # left untouched — never overwritten with the result of a failed
        # decrypt (see Alternera.Vault.safe_decrypt/1 for why that matters).
        case :rpc.call(node, Alternera.Vault, :safe_decrypt, [ciphertext]) do
          {:ok, plaintext} ->
            new_ciphertext = :rpc.call(node, Alternera.Vault, :encrypt!, [plaintext])

            # Prove the replacement reads back identically and really is V2
            # before it goes anywhere near the database. Both of these are
            # assertions on purpose: a mismatch must abort, not warn.
            {:ok, ^plaintext} =
              :rpc.call(node, Alternera.Vault, :safe_decrypt, [new_ciphertext])

            "AES.GCM.V2" = cipher_tag.(new_ciphertext)

            if apply? do
              # `id::text = $2`, NOT `id = $2::uuid`: Postgrex binds the
              # parameter before any cast in the SQL is applied, so a `uuid`
              # column demands the 16-byte binary form and a 36-char string
              # fails with DBConnection.EncodeError. Casting the column to text
              # keeps the parameter a plain string, matching the `id::text` in
              # the select above.
              {:ok, %{num_rows: 1}} =
                :rpc.call(node, Ecto.Adapters.SQL, :query, [
                  Alternera.Repo,
                  "update #{table} set #{col} = $1 where id::text = $2",
                  [new_ciphertext, id]
                ])

              IO.puts("MIGRATED #{table}.#{col} #{short} (#{byte_size(plaintext)}B plaintext)")
            else
              IO.puts("WOULD    #{table}.#{col} #{short} (#{byte_size(plaintext)}B plaintext)")
            end

            {migrated + 1, skipped, failed}

          other ->
            IO.puts("FAIL     #{table}.#{col} #{short} — #{inspect(other)} — LEFT UNTOUCHED")
            {migrated, skipped, failed + 1}
        end
      end
    end)
  end)

# --- tenant CA keys -------------------------------------------------------
#
# A separate pass, because these rows may carry EITHER envelope and the legacy
# one is keyed on the row's own tenant_id. Every row therefore goes through
# CertificateHelper.decrypt_private_key/2, which dispatches on the Cloak tag
# header and falls back to the retired secret_key_base envelope.

ca_query =
  "select id::text, tenant_id::text, ca_key_pem_encrypted from tenant_certificates " <>
    "where ca_key_pem_encrypted is not null order by id"

{:ok, %{rows: ca_rows}} =
  :rpc.call(node, Ecto.Adapters.SQL, :query, [Alternera.Repo, ca_query, []])

{ca_migrated, ca_skipped, ca_failed} =
  Enum.reduce(ca_rows, {0, 0, 0}, fn [id, tenant_id, ciphertext], {m, s, f} ->
    short = String.slice(id, 0, 8)
    label = "tenant_certificates.ca_key_pem_encrypted #{short}"

    # binary_part/3 raises on a blob shorter than the tag header, which a
    # truncated row really can be — check the size before reading the tag.
    already_v2? = byte_size(ciphertext) >= 12 and cipher_tag.(ciphertext) == "AES.GCM.V2"

    if already_v2? do
      IO.puts("SKIP     #{label} — already V2")
      {m, s + 1, f}
    else
      case :rpc.call(node, Alternera.SSL.CertificateHelper, :decrypt_private_key, [
             ciphertext,
             tenant_id
           ]) do
        {:ok, plaintext} ->
          # A wrong key fails AEAD authentication rather than yielding garbage,
          # so this is belt-and-braces — but the cost of writing a "successfully
          # decrypted" non-key back over a CA key is total, so assert the shape.
          true = String.contains?(plaintext, "PRIVATE KEY")

          new_ciphertext = :rpc.call(node, Alternera.Vault, :encrypt!, [plaintext])

          {:ok, ^plaintext} =
            :rpc.call(node, Alternera.Vault, :safe_decrypt, [new_ciphertext])

          "AES.GCM.V2" = cipher_tag.(new_ciphertext)

          if apply? do
            {:ok, %{num_rows: 1}} =
              :rpc.call(node, Ecto.Adapters.SQL, :query, [
                Alternera.Repo,
                "update tenant_certificates set ca_key_pem_encrypted = $1 where id::text = $2",
                [new_ciphertext, id]
              ])

            IO.puts("MIGRATED #{label} (#{byte_size(plaintext)}B plaintext)")
          else
            IO.puts("WOULD    #{label} (#{byte_size(plaintext)}B plaintext)")
          end

          {m + 1, s, f}

        other ->
          IO.puts("FAIL     #{label} — #{inspect(other)} — LEFT UNTOUCHED")
          {m, s, f + 1}
      end
    end
  end)

total_migrated = migrated + ca_migrated
total_skipped = skipped + ca_skipped
total_failed = failed + ca_failed

IO.puts("\nmigrated=#{total_migrated} skipped=#{total_skipped} failed=#{total_failed}")

if total_failed > 0 do
  IO.puts("NOTE: #{total_failed} row(s) could not be read and were not modified.")
  IO.puts("A tenant CA row that cannot be read leaves that tenant on HTTPS passthrough.")
end
