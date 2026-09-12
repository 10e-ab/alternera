# Promotes Cloak AES.GCM.V1 ciphertexts to AES.GCM.V2 by decrypting and
# re-encrypting each value through the vault, so rows written under a retired
# key move onto the current one.
#
# DRY RUN unless --apply is given.
#
# Run over RPC against the LIVE container — never via host `mix`, which writes
# the shared _build volume and takes the running server down:
#
#   elixir --name mig@127.0.0.1 --cookie reactive_proxy_secret \
#     scripts/reencrypt_vault_rows.exs [--apply]
#
# Scope note: `tenant_certificates.ca_key_pem_encrypted` is deliberately NOT
# listed. Those rows are not Cloak ciphertexts — they use the separate
# `sha256("#{secret_key_base}:#{tenant_id}")` envelope in
# `ReactiveProxy.SSL.CertificateHelper`, and migrating them onto the vault is
# separate work.

node = :"reactive_proxy@127.0.0.1"
apply? = "--apply" in System.argv()

IO.puts(if apply?, do: "=== APPLY MODE (writes) ===", else: "=== DRY RUN (no writes) ===")

targets = [
  {"endpoint_certificates", "key_pem_encrypted"},
  {"observatory_targets", "encrypted_system_api_key"},
  {"observatory_targets", "encrypted_load_api_key"}
]

cipher_tag = fn ciphertext ->
  ciphertext |> binary_part(0, 12) |> String.replace(<<1, 10>>, "")
end

{migrated, skipped, failed} =
  Enum.reduce(targets, {0, 0, 0}, fn {table, col}, acc ->
    query = "select id::text, #{col} from #{table} where #{col} is not null order by id"

    {:ok, %{rows: rows}} =
      :rpc.call(node, Ecto.Adapters.SQL, :query, [ReactiveProxy.Repo, query, []])

    Enum.reduce(rows, acc, fn [id, ciphertext], {migrated, skipped, failed} ->
      short = String.slice(id, 0, 8)

      if cipher_tag.(ciphertext) == "AES.GCM.V2" do
        IO.puts("SKIP     #{table}.#{col} #{short} — already V2")
        {migrated, skipped + 1, failed}
      else
        # Read BEFORE writing. A row that cannot be decrypted is reported and
        # left untouched — never overwritten with the result of a failed
        # decrypt (see ReactiveProxy.Vault.safe_decrypt/1 for why that matters).
        case :rpc.call(node, ReactiveProxy.Vault, :safe_decrypt, [ciphertext]) do
          {:ok, plaintext} ->
            new_ciphertext = :rpc.call(node, ReactiveProxy.Vault, :encrypt!, [plaintext])

            # Prove the replacement reads back identically and really is V2
            # before it goes anywhere near the database. Both of these are
            # assertions on purpose: a mismatch must abort, not warn.
            {:ok, ^plaintext} =
              :rpc.call(node, ReactiveProxy.Vault, :safe_decrypt, [new_ciphertext])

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
                  ReactiveProxy.Repo,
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

IO.puts("\nmigrated=#{migrated} skipped=#{skipped} failed=#{failed}")

if failed > 0 do
  IO.puts("NOTE: #{failed} row(s) could not be read and were not modified.")
end
