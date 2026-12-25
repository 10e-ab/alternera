# Reports, and optionally repairs, tenant CA private keys whose stored
# ciphertext can no longer be decrypted — rebuilding them from the plaintext
# copy the interception path materialised on disk and re-encrypting under the
# Cloak vault.
#
# All of the logic lives in `Alternera.SSL.TenantCaKeyMigration`, which is
# compiled into the application and therefore also reachable from a production
# release (see `Alternera.Release.recover_tenant_ca_keys/1`). This script is
# only the dev-instance driver: one implementation writes CA keys, not two.
#
# DRY RUN unless --apply is given.
#
# Run over RPC against the LIVE container — never via host `mix`, which writes
# the shared _build volume and takes the running server down:
#
#   elixir --name recover@127.0.0.1 --cookie alternera_secret --erl "-kernel inet_dist_use_interface {127,0,0,1}" \
#     scripts/recover_tenant_ca_keys.exs [--apply]
#
# On a production release there is no `scripts/` directory and no distribution
# under this node name; use instead:
#
#   bin/alternera_server rpc "Alternera.Release.recover_tenant_ca_keys()"
#   bin/alternera_server rpc "Alternera.Release.recover_tenant_ca_keys(apply: true)"

node = :"alternera@127.0.0.1"
apply? = "--apply" in System.argv()

IO.puts(if apply?, do: "=== APPLY MODE (writes) ===", else: "=== DRY RUN (no writes) ===")
IO.puts("node cwd: #{inspect(:rpc.call(node, File, :cwd, []))}\n")

summary =
  :rpc.call(node, Alternera.SSL.TenantCaKeyMigration, :recover, [[apply: apply?]])

case summary do
  %{rows: rows} ->
    Enum.each(rows, fn row ->
      state = row.state |> Atom.to_string() |> String.upcase() |> String.pad_trailing(17)
      name = "#{row.name}#{if row.active, do: "", else: " (inactive)"}"

      IO.puts("#{state} #{String.slice(row.id, 0, 8)} #{name}")
      if row.detail, do: IO.puts("                  #{row.detail}")
      if row.modulus, do: IO.puts("                  modulus #{row.modulus}")
    end)

    IO.puts(
      "\nhealthy=#{summary.healthy} recovered=#{summary.recovered} " <>
        "recoverable=#{summary.recoverable} refused=#{summary.refused}"
    )

    if summary.refused > 0 do
      IO.puts(
        "NOTE: #{summary.refused} row(s) could neither be decrypted nor recovered from disk. " <>
          "Those tenants intercept only while their materialised ca-key.pem survives; clearing " <>
          "the SSL storage path drops them to HTTPS passthrough permanently."
      )
    end

    if not apply? and summary.recoverable > 0 do
      IO.puts("\nRe-run with --apply to write the #{summary.recoverable} recoverable row(s).")
    end

  {:badrpc, reason} ->
    IO.puts("""
    Could not reach #{node}: #{inspect(reason)}

    The server must be running WITH a node name — scripts/start_server.sh passes
    --name alternera@127.0.0.1 --cookie alternera_secret. A bare
    `mix phx.server` has no node name and cannot be reached.
    """)

    System.halt(1)

  other ->
    IO.puts("Unexpected result: #{inspect(other)}")
    System.halt(1)
end
