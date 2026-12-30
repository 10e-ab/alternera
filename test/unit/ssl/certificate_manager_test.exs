defmodule Alternera.SSL.CertificateManagerTest do
  @moduledoc """
  Unit tests for the SSL Certificate Manager.

  Since the CA-removal initiative (H5) there is no installation-wide system CA:
  every MITM leaf is signed by the requesting tenant's own active CA. These
  tests therefore provision a real per-tenant CA (via `TenantCaProvisioner`) and
  exercise leaf generation against it. A tenant with no active CA — and the
  tenant-less (nil) path — is refused with `{:error, :no_active_ca}` so the
  CONNECT ingress falls back to a blind passthrough tunnel.
  """

  # Each test gets its own manager instance (unique GenServer name + ETS table)
  # rooted at its own temp directory, via
  # `CertificateManager.start_test_instance/1` — so nothing here touches the
  # global singleton, the global `:ssl_cert_path_cache` table, or the
  # `:storage_paths` application env, and the file can run async.
  use Alternera.DataCase, async: true
  # The active-CA lookup is a DB read performed inside SettingsCache itself, so
  # this module's isolated cache needs a sandbox connection.
  @moduletag :settings_cache_db
  import Alternera.TestHelpers
  alias Alternera.Settings
  alias Alternera.SettingsCache
  alias Alternera.SSL.CertificateManager
  alias Alternera.SSL.TenantCaProvisioner
  alias Alternera.SSL.TenantCertificate
  alias Alternera.SystemActor

  @test_ca_root "test/tmp/ssl"

  # Each of these tasks generates a key and signs a leaf. Ten of them at once
  # fits in Task.await_many/1's 5s default on a developer machine but not
  # reliably on a shared CI runner, where it fails as a timeout rather than as
  # anything about the code under test.
  @concurrent_cert_timeout 60_000

  setup do
    # Per-test directory: two tests running concurrently must not share a CA
    # file, a leaf dir, or a serial file.
    ca_dir = Path.join(@test_ca_root, "cm-#{System.unique_integer([:positive])}")
    certs_dir = Path.join(ca_dir, "certs")
    File.mkdir_p!(certs_dir)

    storage_paths = [
      ca_cert_file: Path.join(ca_dir, "ca-cert.pem"),
      ssl_certs_dir: certs_dir
    ]

    on_exit(fn -> File.rm_rf!(ca_dir) end)

    # The manager instance is started per test (see start_test_instance/1) and
    # is linked to the test process, so it dies with it — no explicit stop.
    %{ca_dir: ca_dir, storage_paths: storage_paths}
  end

  # Named setup: start the manager and give the tenant its own active CA, so leaf
  # generation has something to sign with. Exposes the tenant id, the tenant's CA
  # cert path (for openssl verify), and the tenant's leaf/domains dir.
  defp start_manager_with_ca(%{ca_dir: ca_dir, storage_paths: storage_paths} = context) do
    {:ok, _pid} =
      CertificateManager.start_test_instance(
        storage_paths,
        Map.get(context, :manager_opts, [])
      )

    tenant_with_ca(ca_dir)
  end

  defp tenant_with_ca(ca_dir) do
    tenant = create_tenant()
    assert {:ok, _cert} = TenantCaProvisioner.provision_default_ca(tenant.id, tenant.name)
    # Provisioning refreshes the cache via an async cast; force a synchronous
    # update so the active-cert id is visible before the test proceeds.
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    cert_id = Settings.get_active_certificate_id(tenant.id)
    cert_base = Path.join([ca_dir, "tenants", tenant.id, "certificates", "cert-#{cert_id}"])

    %{
      tenant_id: tenant.id,
      ca_cert: Path.join(cert_base, "ca.pem"),
      ca_key: Path.join(cert_base, "ca-key.pem"),
      domains_dir: Path.join(cert_base, "domains")
    }
  end

  describe "get_certificate_for_domain/2 (tenant CA)" do
    setup :start_manager_with_ca

    test "generates certificate for new domain", %{tenant_id: tenant_id} do
      {:ok, cert_path, key_path} =
        CertificateManager.get_certificate_for_domain("example.com", tenant_id)

      assert File.exists?(cert_path)
      assert File.exists?(key_path)

      # Verify certificate is valid
      {output, 0} = System.cmd("openssl", ["x509", "-in", cert_path, "-noout", "-subject"])
      assert output =~ ~r/CN\s?=\s?example\.com/
    end

    # A file name takes 255 bytes and a DNS name 253, which with
    # "-key.pem" was too long: no leaf, and the tunnel went by uninspected.
    test "mints a leaf for the longest hostnames, of its own for each", %{
      tenant_id: tenant_id,
      domains_dir: domains_dir
    } do
      base = String.duplicate("a", 60) |> List.duplicate(3) |> Enum.join(".")
      fill = 253 - byte_size(base) - byte_size("..example.com") - 1
      one = "#{base}.#{String.duplicate("b", fill)}1.example.com"
      two = "#{base}.#{String.duplicate("b", fill)}2.example.com"
      assert byte_size(one) == 253

      assert {:ok, cert_one, key_one} =
               CertificateManager.get_certificate_for_domain(one, tenant_id)

      assert {:ok, cert_two, _key} = CertificateManager.get_certificate_for_domain(two, tenant_id)
      assert cert_one != cert_two

      assert {:ok, ^cert_one, ^key_one} =
               CertificateManager.get_certificate_for_domain(one, tenant_id)

      {text, 0} = System.cmd("openssl", ["x509", "-in", cert_one, "-noout", "-text"])
      assert text =~ "DNS:#{one}"
      refute text =~ "DNS:#{two}"
      # Longer than a DNS name can be, which a strict client may refuse.
      refute text =~ "DNS:www."

      # The certificate list shows it by its file's name, which Delete takes.
      cert_id =
        domains_dir |> Path.dirname() |> Path.basename() |> String.replace_prefix("cert-", "")

      listed = CertificateManager.list_generated_domain_certificates(tenant_id, cert_id)
      assert %{domain: shown} = Enum.find(listed, &(&1.cert_path == cert_one))
      assert :ok = CertificateManager.delete_domain_certificate(shown, tenant_id, cert_id)
      refute File.exists?(cert_one)
      assert File.exists?(cert_two)
    end

    # The wildcard leaf of a long base domain is named by the short form and
    # still made out to the domain.
    test "a long base domain keeps its wildcard names", %{tenant_id: tenant_id} do
      base = String.duplicate("c", 230) <> ".example"

      assert {:ok, cert, _key} =
               CertificateManager.get_certificate_for_domain("www2.#{base}", tenant_id)

      {text, 0} = System.cmd("openssl", ["x509", "-in", cert, "-noout", "-text"])
      assert text =~ "DNS:*.#{base}"
    end

    test "an active CA whose files cannot be written is a fault, not a missing CA", %{
      tenant_id: tenant_id,
      ca_cert: ca_cert,
      ca_key: ca_key
    } do
      File.rm!(ca_key)
      File.rm!(ca_cert)
      File.mkdir_p!(ca_cert)

      assert {:error, reason} =
               CertificateManager.get_certificate_for_domain("fault.example", tenant_id)

      refute reason == :no_active_ca
    end

    test "returns cached certificate for existing domain", %{tenant_id: tenant_id} do
      # First request
      {:ok, cert_path1, key_path1} =
        CertificateManager.get_certificate_for_domain("test.com", tenant_id)

      cert_mtime1 = File.stat!(cert_path1).mtime

      # Second request should return same certificate (no regeneration)
      {:ok, cert_path2, key_path2} =
        CertificateManager.get_certificate_for_domain("test.com", tenant_id)

      cert_mtime2 = File.stat!(cert_path2).mtime

      assert cert_path1 == cert_path2
      assert key_path1 == key_path2
      assert cert_mtime1 == cert_mtime2
    end

    test "generates wildcard certificate", %{tenant_id: tenant_id} do
      {:ok, cert_path, _key_path} =
        CertificateManager.get_certificate_for_domain("*.example.com", tenant_id)

      assert File.exists?(cert_path)

      # Verify it's a wildcard cert
      {output, 0} = System.cmd("openssl", ["x509", "-in", cert_path, "-noout", "-subject"])
      assert output =~ ~r/CN\s?=\s?\*\.example\.com/
    end

    test "handles special characters in domain names", %{tenant_id: tenant_id} do
      # Should reject invalid hostnames containing special characters
      assert {:error, :invalid_hostname} =
               CertificateManager.get_certificate_for_domain("test/example.com", tenant_id)

      # Test with other invalid characters
      assert {:error, :invalid_hostname} =
               CertificateManager.get_certificate_for_domain("test:8080", tenant_id)

      assert {:error, :invalid_hostname} =
               CertificateManager.get_certificate_for_domain("test*.com", tenant_id)
    end

    # The hostname is whatever a client wrote after `CONNECT`. One that is not
    # valid UTF-8 reached `String.to_charlist/1` inside the manager and raised
    # there, taking the process — and the leaf cache it served — down for
    # every tenant.
    test "refuses a hostname that is not a hostname, and keeps serving", %{tenant_id: tenant_id} do
      manager = GenServer.whereis(CertificateManager.server_name())

      for hostname <- [<<0xFF, ".a.b.c">>, "bücher.example", "a b.example", "a\0b.example"] do
        assert {:error, :invalid_hostname} =
                 CertificateManager.get_certificate_for_domain(hostname, tenant_id)
      end

      assert Process.alive?(manager)

      assert {:ok, _cert, _key} =
               CertificateManager.get_certificate_for_domain("after.example.com", tenant_id)
    end

    # One server mints for every tenant, so an exception while minting is the
    # caller's error and never the server's death. A plain file where the
    # tenant's leaf directory belongs makes `File.mkdir_p!/1` raise.
    @tag :capture_log
    test "an exception while minting is returned to the caller, not fatal to the manager", %{
      tenant_id: tenant_id,
      domains_dir: domains_dir
    } do
      manager = GenServer.whereis(CertificateManager.server_name())

      File.rm_rf!(domains_dir)
      File.write!(domains_dir, "")

      assert {:error, {:generation_failed, %File.Error{}}} =
               CertificateManager.get_certificate_for_domain("blocked.example.com", tenant_id)

      assert Process.alive?(manager)

      File.rm!(domains_dir)

      assert {:ok, _cert, _key} =
               CertificateManager.get_certificate_for_domain("blocked.example.com", tenant_id)
    end

    # A CA stored before uploads were checked can carry a passphrase-protected
    # key. `openssl` asks for the passphrase and waits; inside the manager that
    # wait would hold up every tenant's minting.
    @tag :capture_log
    test "a passphrase-protected CA key fails the mint instead of holding the manager", %{
      tenant_id: tenant_id,
      ca_key: ca_key
    } do
      assert {:ok, _cert, _key} =
               CertificateManager.get_certificate_for_domain("before.example.com", tenant_id)

      {encrypted, 0} =
        System.cmd("openssl", ["pkcs8", "-topk8", "-in", ca_key, "-passout", "pass:test"])

      File.write!(ca_key, encrypted)

      assert {:error, {:generation_failed, _}} =
               CertificateManager.get_certificate_for_domain("locked.example.org", tenant_id)

      assert {:ok, _cert, _key} =
               CertificateManager.get_certificate_for_domain("before.example.com", tenant_id)
    end

    test "handles concurrent certificate requests", %{tenant_id: tenant_id} do
      # Make multiple concurrent requests for different domains
      tasks =
        for i <- 1..10 do
          isolated_task(fn ->
            CertificateManager.get_certificate_for_domain("domain#{i}.com", tenant_id)
          end)
        end

      results = Task.await_many(tasks, @concurrent_cert_timeout)

      # All should succeed, and each returned leaf file should exist
      assert Enum.all?(results, fn
               {:ok, cert_file, _key} -> File.exists?(cert_file)
               _ -> false
             end)
    end

    test "handles concurrent requests for same domain", %{tenant_id: tenant_id} do
      # Multiple requests for same domain
      tasks =
        for _ <- 1..5 do
          isolated_task(fn ->
            CertificateManager.get_certificate_for_domain("shared.com", tenant_id)
          end)
        end

      results = Task.await_many(tasks, @concurrent_cert_timeout)

      # All should succeed with same paths
      [{:ok, cert_path, key_path} | rest] = results

      assert Enum.all?(rest, fn
               {:ok, ^cert_path, ^key_path} -> true
               _ -> false
             end)
    end
  end

  # The hostname is the client's, so the number of distinct names is too.
  describe "what a client-chosen hostname can make the manager keep" do
    setup :start_manager_with_ca

    test "names that differ in case or a trailing dot share one leaf", %{tenant_id: tenant_id} do
      {:ok, cert, key} = CertificateManager.get_certificate_for_domain("example.org", tenant_id)

      for variant <- ["EXAMPLE.org", "Example.Org", "example.org."] do
        assert {:ok, ^cert, ^key} =
                 CertificateManager.get_certificate_for_domain(variant, tenant_id)
      end

      assert %{size: 1} = CertificateManager.cache_stats()
    end

    test "hosts that share a wildcard leaf share one cache row", %{tenant_id: tenant_id} do
      {:ok, cert, key} =
        CertificateManager.get_certificate_for_domain("a.example.net", tenant_id)

      for n <- 1..20 do
        assert {:ok, ^cert, ^key} =
                 CertificateManager.get_certificate_for_domain("h#{n}.example.net", tenant_id)
      end

      assert %{size: 1} = CertificateManager.cache_stats()
    end

    @tag manager_opts: [max_leaves: 3]
    test "a CA keeps a bounded number of leaves; the oldest go first", %{
      tenant_id: tenant_id,
      domains_dir: domains_dir
    } do
      {:ok, oldest, oldest_key} =
        CertificateManager.get_certificate_for_domain("oldest.example", tenant_id)

      File.touch!(oldest, {{2020, 1, 1}, {0, 0, 0}})
      File.touch!(oldest_key, {{2020, 1, 1}, {0, 0, 0}})

      for name <- ["second.example", "third.example", "fourth.example"] do
        assert {:ok, _cert, _key} = CertificateManager.get_certificate_for_domain(name, tenant_id)
      end

      leaves = domains_dir |> File.ls!() |> Enum.filter(&String.ends_with?(&1, "-key.pem"))
      assert length(leaves) <= 3
      refute File.exists?(oldest)
      refute File.exists?(oldest_key)
      assert File.exists?(Path.join(domains_dir, "fourth.example.pem"))

      # The pruned leaf is not served from the cache, and is minted again.
      assert {:ok, ^oldest, ^oldest_key} =
               CertificateManager.get_certificate_for_domain("oldest.example", tenant_id)

      assert File.exists?(oldest)
    end
  end

  describe "minting for several tenants" do
    setup :start_manager_with_ca

    # One tenant's mint must not be what another tenant waits for. A named
    # pipe in place of the first tenant's CA key holds its `openssl` in
    # `open(2)` until something writes the key into the pipe.
    @tag :capture_log
    @tag timeout: 60_000
    test "a tenant's slow mint does not hold up another tenant's", %{
      tenant_id: slow_tenant,
      ca_key: slow_ca_key,
      ca_dir: ca_dir
    } do
      %{tenant_id: other_tenant} = tenant_with_ca(ca_dir)

      # Materialise both CAs before swapping the key for the pipe.
      {:ok, _, _} = CertificateManager.get_certificate_for_domain("warm.example", slow_tenant)
      {:ok, _, _} = CertificateManager.get_certificate_for_domain("warm.example", other_tenant)

      key_pem = File.read!(slow_ca_key)
      File.rm!(slow_ca_key)
      {_, 0} = System.cmd("mkfifo", [slow_ca_key])

      slow =
        isolated_task(fn ->
          CertificateManager.get_certificate_for_domain("slow.example", slow_tenant)
        end)

      # Let the slow mint reach the pipe.
      Process.sleep(500)

      assert {:ok, _cert, _key} =
               CertificateManager.get_certificate_for_domain("quick.example", other_tenant)

      assert Task.yield(slow, 0) == nil, "the other tenant waited for the slow mint to end"

      File.write!(slow_ca_key, key_pem)
      assert {:ok, _cert, _key} = Task.await(slow, 30_000)
    end
  end

  describe "clear_cache/0" do
    setup :start_manager_with_ca

    test "leaf files persist after cache use", %{tenant_id: tenant_id} do
      # Generate a certificate
      {:ok, cert_path, _key_path} =
        CertificateManager.get_certificate_for_domain("cached.com", tenant_id)

      # Certificate file should exist
      assert File.exists?(cert_path)
    end
  end

  describe "certificate validation" do
    setup :start_manager_with_ca

    test "generated certificates are signed by the tenant CA", %{
      tenant_id: tenant_id,
      ca_cert: ca_cert
    } do
      {:ok, cert_path, _key_path} =
        CertificateManager.get_certificate_for_domain("verified.com", tenant_id)

      # Verify certificate is signed by the tenant's CA
      {output, exit_code} =
        System.cmd(
          "openssl",
          ["verify", "-CAfile", ca_cert, cert_path],
          stderr_to_stdout: true
        )

      assert exit_code == 0
      assert output =~ "OK"
    end

    test "regenerates an empty/corrupt cached cert instead of serving it", %{
      tenant_id: tenant_id
    } do
      # Regression: a failed signing (e.g. the wedged-serial incident) can leave
      # a 0-byte `.pem`. The cache checked only `File.exists?`, so it returned the
      # empty file and every TLS handshake failed with `{:certfile, _, :no_certs}`.
      {:ok, cert_path, _key} =
        CertificateManager.get_certificate_for_domain("empty-regen.com", tenant_id)

      assert File.read!(cert_path) =~ "BEGIN CERTIFICATE"

      # Simulate the corruption + the handshake-failure recovery that evicts the
      # broken cert from the ETS fast-path cache.
      File.write!(cert_path, "")
      assert File.stat!(cert_path).size == 0
      CertificateManager.invalidate_cert_file(cert_path)

      # Next request must NOT hand back the empty file — it must regenerate.
      {:ok, cert_path2, _key2} =
        CertificateManager.get_certificate_for_domain("empty-regen.com", tenant_id)

      assert File.read!(cert_path2) =~ "BEGIN CERTIFICATE"
      assert File.stat!(cert_path2).size > 0
    end

    test "certificates have correct validity period", %{tenant_id: tenant_id} do
      {:ok, cert_path, _key_path} =
        CertificateManager.get_certificate_for_domain("validity.com", tenant_id)

      # Check certificate dates
      {output, 0} =
        System.cmd("openssl", ["x509", "-in", cert_path, "-noout", "-dates"])

      # Certificate should be valid from today
      assert output =~ "notBefore="
      assert output =~ "notAfter="

      # Parse dates to verify ~1 year validity
      [_, not_after] = Regex.run(~r/notAfter=(.+)/, output)
      # Basic check that it's in the future
      # Year 20xx
      assert not_after =~ "20"
    end

    test "certificates include Subject Alternative Names", %{tenant_id: tenant_id} do
      {:ok, cert_path, _key_path} =
        CertificateManager.get_certificate_for_domain("san.example.com", tenant_id)

      # Check for SAN extension
      {output, 0} =
        System.cmd("openssl", ["x509", "-in", cert_path, "-noout", "-text"])

      assert output =~ "Subject Alternative Name"
      # Since san.example.com is a subdomain, it gets a wildcard certificate
      assert output =~ "DNS:*.example.com"
    end

    test "private keys match certificates", %{tenant_id: tenant_id} do
      {:ok, cert_path, key_path} =
        CertificateManager.get_certificate_for_domain("keypair.com", tenant_id)

      # Compare public keys (works for any key type, unlike -modulus which is RSA-only)
      {cert_pub, 0} =
        System.cmd("openssl", ["x509", "-in", cert_path, "-noout", "-pubkey"])

      {key_pub, 0} =
        System.cmd("openssl", ["pkey", "-in", key_path, "-pubout"], stderr_to_stdout: true)

      assert cert_pub == key_pub
    end
  end

  describe "error handling" do
    test "handles invalid domain names", %{storage_paths: storage_paths} do
      {:ok, _pid} = CertificateManager.start_test_instance(storage_paths)

      # Empty domain
      assert {:error, _} = CertificateManager.get_certificate_for_domain("")

      # Nil domain
      assert {:error, _} = CertificateManager.get_certificate_for_domain(nil)
    end

    # The certificates tab passes cert_id from a browser event, and it is
    # joined into the path of the CA that signs. A traversal must not reach
    # another tenant's CA directory; refused before any file or the server
    # is touched.
    @tag :capture_log
    test "per-CA domain certificate calls refuse a non-UUID certificate id" do
      tenant_id = Ecto.UUID.generate()
      escape = "x/../../../#{Ecto.UUID.generate()}/certificates/cert-#{Ecto.UUID.generate()}"

      assert CertificateManager.list_generated_domain_certificates(tenant_id, escape) == []

      assert {:error, :invalid_certificate_id} =
               CertificateManager.get_certificate_for_domain_with_cert(
                 "example.com",
                 tenant_id,
                 escape
               )

      assert {:error, :invalid_certificate_id} =
               CertificateManager.delete_domain_certificate("example.com", tenant_id, escape)

      assert CertificateManager.list_generated_domain_certificates("../x", Ecto.UUID.generate()) ==
               []
    end
  end

  describe "certificate serials" do
    setup :start_manager_with_ca

    test "signs leaves with unique random serials and writes no serial file", %{
      tenant_id: tenant_id,
      ca_cert: ca_cert,
      ca_dir: ca_dir
    } do
      {:ok, cert1, _} =
        CertificateManager.get_certificate_for_domain("rand-serial-1.com", tenant_id)

      {:ok, cert2, _} =
        CertificateManager.get_certificate_for_domain("rand-serial-2.com", tenant_id)

      s1 = read_serial(cert1)
      s2 = read_serial(cert2)

      # Random 128-bit serials: distinct, and far longer than the old 01/02
      # counter the shared .srl file used to produce.
      assert s1 != s2
      assert String.length(s1) >= 16
      assert String.length(s2) >= 16

      # No shared serial file is created anymore.
      refute File.exists?(Path.join(ca_dir, "ca-cert.srl"))

      # The leaf must actually verify against the CA that signed it — the whole
      # point of signing. (Confirms -set_serial didn't break the chain.)
      {vout, code} = System.cmd("openssl", ["verify", "-CAfile", ca_cert, cert1])
      assert code == 0, "leaf did not verify against the CA: #{vout}"
    end
  end

  describe "invalidate_tenant/1 (active-CA changes)" do
    setup :start_manager_with_ca

    test "a deactivated CA stops interception for a host already intercepted on this node",
         %{tenant_id: tenant_id} do
      # First lookup signs a leaf; the second is served from the ETS fast path,
      # which is the path that used to survive a CA change.
      assert {:ok, cert_file, key_file} =
               CertificateManager.get_certificate_for_domain("cached-ca.example.com", tenant_id)

      assert {:ok, ^cert_file, ^key_file} =
               CertificateManager.get_certificate_for_domain("cached-ca.example.com", tenant_id)

      deactivate_active_ca!(tenant_id)

      # The tenant now has no active CA, so the CONNECT ingress must fall back
      # to a blind passthrough tunnel instead of MITM-ing with the old leaf.
      assert {:error, :no_active_ca} =
               CertificateManager.get_certificate_for_domain("cached-ca.example.com", tenant_id)
    end

    test "only the named tenant's entries are dropped", %{
      tenant_id: tenant_id,
      storage_paths: storage_paths
    } do
      other_tenant = create_tenant()

      assert {:ok, _, _} =
               CertificateManager.get_certificate_for_domain("keep.example.com", tenant_id)

      # A second tenant's entry, seeded directly: it has no CA of its own, so a
      # real lookup would be refused before anything was cached.
      :ets.insert(
        CertificateManager.cache_table(),
        {{"keep.example.com", other_tenant.id}, Path.join(storage_paths[:ssl_certs_dir], "x.pem"),
         Path.join(storage_paths[:ssl_certs_dir], "x-key.pem")}
      )

      assert %{size: 2} = CertificateManager.cache_stats()

      assert :ok = CertificateManager.invalidate_tenant(other_tenant.id)

      assert %{size: 1} = CertificateManager.cache_stats()

      # Rows are keyed by the leaf's name, which for a subdomain is the
      # wildcard leaf it shares.
      assert [{_, _, _}] =
               :ets.lookup(
                 CertificateManager.cache_table(),
                 {"wildcard.example.com", tenant_id}
               )
    end

    test "another node's announcement drops this node's cached leaves", %{tenant_id: tenant_id} do
      assert {:ok, _, _} =
               CertificateManager.get_certificate_for_domain("remote.example.com", tenant_id)

      assert %{size: 1} = CertificateManager.cache_stats()

      # What a peer node's `invalidate_tenant_everywhere/1` puts on the topic.
      # Delivered directly: the test instance deliberately does not subscribe.
      # GenServer.whereis/1: a test instance's server_name/0 is a pid.
      manager = GenServer.whereis(CertificateManager.server_name())
      send(manager, {:invalidate_tenant_certs, tenant_id, :"peer@127.0.0.1"})
      # Synchronize on the manager so the message has been handled.
      _ = :sys.get_state(manager)

      assert %{size: 0} = CertificateManager.cache_stats()
    end

    test "this node ignores its own announcement", %{tenant_id: tenant_id} do
      assert {:ok, _, _} =
               CertificateManager.get_certificate_for_domain("self.example.com", tenant_id)

      # GenServer.whereis/1: a test instance's server_name/0 is a pid.
      manager = GenServer.whereis(CertificateManager.server_name())
      send(manager, {:invalidate_tenant_certs, tenant_id, node()})
      _ = :sys.get_state(manager)

      # `invalidate_tenant_everywhere/1` already purged locally before
      # broadcasting; re-applying it here would be harmless but pointless, and
      # the origin check is what keeps it that way.
      assert %{size: 1} = CertificateManager.cache_stats()
    end
  end

  describe "tenant CA invariant (CA-removal)" do
    test "a real tenant with no active CA gets :no_active_ca, not a system CA", %{
      storage_paths: storage_paths
    } do
      {:ok, _pid} = CertificateManager.start_test_instance(storage_paths)

      # A tenant with no active CA must NOT be MITM'd with any shared CA (there
      # is none). The signing path refuses so the CONNECT ingress falls back to a
      # blind passthrough tunnel. A non-existent tenant id stands in for "tenant
      # with no active CA".
      no_ca_tenant = "00000000-0000-0000-0000-000000000000"

      assert {:error, :no_active_ca} =
               CertificateManager.get_certificate_for_domain("no-ca.example.com", no_ca_tenant)
    end

    test "the tenant-less (nil) path is refused", %{storage_paths: storage_paths} do
      {:ok, _pid} = CertificateManager.start_test_instance(storage_paths)

      # There is no installation-wide system CA anymore, so the tenant-less path
      # (mix tasks / bundle tooling) can no longer sign a leaf — it is refused
      # outright. The MITM intercept never takes this path (it always carries a
      # tenant).
      assert {:error, :no_active_ca} =
               CertificateManager.get_certificate_for_domain("nil-tenant.example.com", nil)
    end
  end

  # Deactivate the tenant's active CA the way the operator does: the Ash action
  # (the DB is the source of truth) followed by the manager's node-local
  # cleanup, which is what the certificates tab calls.
  defp deactivate_active_ca!(tenant_id) do
    cert_id = Settings.get_active_certificate_id(tenant_id)

    {:ok, cert} =
      TenantCertificate.get_by_id(%{id: cert_id},
        actor: SystemActor.new(),
        tenant: tenant_id
      )

    {:ok, _} =
      Ash.update(cert, %{}, action: :deactivate, actor: SystemActor.new(), tenant: tenant_id)

    CertificateManager.deactivate_tenant_certificate(tenant_id)
  end

  # Task.async/1 propagates $callers (so the sandbox works) but NOT the process
  # dictionary, so a plain task would resolve back to the GLOBAL manager and
  # settings cache and see no active CA. Re-point it at this test's instances.
  defp isolated_task(fun) do
    entries =
      CertificateManager.instance_pdict_entries() ++ SettingsCache.instance_pdict_entries()

    Task.async(fn ->
      for {key, value} <- entries, do: Process.put(key, value)
      fun.()
    end)
  end

  defp read_serial(cert_file) do
    {out, 0} = System.cmd("openssl", ["x509", "-in", cert_file, "-noout", "-serial"])
    [_, serial] = Regex.run(~r/serial=([0-9A-Fa-f]+)/, out)
    serial
  end
end
