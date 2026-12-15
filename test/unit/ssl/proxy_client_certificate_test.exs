defmodule Alternera.SSL.ProxyClientCertificateTest do
  @moduledoc """
  T007 — resource/validation contract for
  `Alternera.SSL.ProxyClientCertificate`
  (specs/029-secure-forward-proxy/data-model.md §1, research.md R3).

  Inbound mirror of 028's `UpstreamClientCertificate` minus all key
  handling — public certificate only, nothing to encrypt. Distinct 029
  wrinkles pinned here:

    * fingerprint identity is GLOBAL, not per tenant (one cert ⇒ exactly
      one client — unambiguous handshake resolution)
    * `belongs_to :client` must resolve within the SAME tenant
      (`client_not_found` otherwise — no cross-tenant probing)
    * a PEM with multiple certificates is refused (`invalid_pem`) —
      pinning wants only the leaf, chains are meaningless here
    * certificate material immutable after create (rotation is
      create-new + delete-old, preserving fingerprint↔material binding)
    * `:create` does NOT accept `:tenant_id` (028 gotcha: accepting it
      makes it a REQUIRED JSON:API body attribute)

  Written TDD-first (RED): fails with UndefinedFunctionError until the
  029 resource, its create-change, and the migration land.
  """
  use Alternera.DataCase, async: true

  alias Alternera.Licensing
  alias Alternera.SSL.ProxyClientCertificate
  alias Alternera.SSL.X509
  alias Alternera.Test.MtlsFixtures
  alias Alternera.TestHelpers
  alias Ash.Resource.Info

  alias Alternera.SSL.Errors.{
    CertificateExpired,
    ClientNotFound,
    InvalidPem,
    PemRequired
  }

  setup do
    # Writes are gated on the :secure_ingress license feature. The override is
    # scoped to this test process (and anything it spawns), so async stays safe.
    global = Application.get_env(:alternera, :features, %{})
    Licensing.put_test_override(:features, Map.put(global, :secure_ingress, true))

    fx = MtlsFixtures.fixtures()
    tenant = TestHelpers.create_tenant()
    client = TestHelpers.create_client(tenant)

    # create_user(current_tenant_id:) already creates a tenant_admin
    # membership (TestHelpers.maybe_set_current_tenant/2).
    admin = TestHelpers.create_user(%{current_tenant_id: tenant.id})

    {:ok, fx: fx, tenant: tenant, client: client, admin: admin}
  end

  defp valid_params(ctx, overrides \\ %{}) do
    Map.merge(
      %{
        name: "laptop-cert",
        cert_pem: ctx.fx.client.cert_pem,
        client_id: ctx.client.id
      },
      overrides
    )
  end

  defp create_cert(params, %{tenant: tenant, admin: admin}) do
    ProxyClientCertificate
    |> Ash.Changeset.for_create(:create, params,
      actor: admin,
      tenant: tenant.id,
      authorize?: true
    )
    |> Ash.create()
  end

  defp create_cert!(params, ctx) do
    {:ok, cert} = create_cert(params, ctx)
    cert
  end

  defp generate_cert(params, %{tenant: tenant, admin: admin}) do
    ProxyClientCertificate
    |> Ash.Changeset.for_create(:generate, params,
      actor: admin,
      tenant: tenant.id,
      authorize?: true
    )
    |> Ash.create()
  end

  defp generate_cert!(params, ctx) do
    {:ok, cert} = generate_cert(params, ctx)
    cert
  end

  defp otp_cert_and_der(cert_pem) do
    [der] = X509.certificate_ders(cert_pem)
    {:ok, otp_cert} = X509.decode_otp_certificate(der)
    {otp_cert, der}
  end

  defp assert_error({:error, error}, error_module) do
    errors =
      case error do
        %{errors: errors} -> errors
        other -> [other]
      end

    assert Enum.any?(errors, &is_struct(&1, error_module)),
           "expected #{inspect(error_module)} in #{inspect(errors, limit: 5)}"
  end

  defp assert_error(other, error_module) do
    flunk("expected {:error, #{inspect(error_module)}}, got: #{inspect(other, limit: 5)}")
  end

  describe "create — derivation" do
    test "derives subject, serial, fingerprint, validity from cert_pem", ctx do
      cert = create_cert!(valid_params(ctx), ctx)

      assert cert.name == "laptop-cert"
      assert cert.subject =~ "client Peer cert"
      assert is_binary(cert.serial_number)

      # X509.fingerprint/1 canonical form: SHA-256 of the DER, lowercase
      # hex, NO separators — never the uppercase colon-chunked display form.
      assert cert.fingerprint_sha256 == ctx.fx.client.fingerprint_sha256
      assert cert.fingerprint_sha256 =~ ~r/^[0-9a-f]{64}$/
      refute cert.fingerprint_sha256 =~ ":"

      assert %DateTime{} = cert.valid_from
      assert %DateTime{} = cert.valid_until
      assert DateTime.compare(cert.valid_from, cert.valid_until) == :lt
      assert DateTime.compare(cert.valid_until, DateTime.utc_now()) == :gt

      assert cert.active == true
      assert cert.client_id == ctx.client.id
      # Multitenancy fills tenant_id — never the caller.
      assert cert.tenant_id == ctx.tenant.id
    end
  end

  describe "create — cert_pem is re-encoded, never stored verbatim" do
    test "a private key bundled alongside the certificate is stripped, not persisted", ctx do
      # cert_pem is PUBLIC (any tenant reader can fetch it over JSON:API) and
      # this resource is defined as holding no key material. Validation only
      # asserts "exactly one CERTIFICATE block", so a key concatenated onto
      # the upload would sail past it and be stored as submitted.
      key_pem =
        :public_key.pem_encode([
          :public_key.pem_entry_encode(
            :RSAPrivateKey,
            :public_key.generate_key({:rsa, 1024, 65_537})
          )
        ])

      assert key_pem =~ "PRIVATE KEY", "precondition: the smuggled block is a real key"

      cert = create_cert!(valid_params(ctx, %{cert_pem: ctx.fx.client.cert_pem <> key_pem}), ctx)

      refute cert.cert_pem =~ "PRIVATE KEY",
             "a private key must never survive into the public cert_pem column"

      assert cert.cert_pem =~ "BEGIN CERTIFICATE"

      # Still the same certificate — re-encoding must not change identity.
      assert cert.fingerprint_sha256 == ctx.fx.client.fingerprint_sha256
      assert [_single] = X509.certificate_ders(cert.cert_pem)
    end

    test "an ordinary single-certificate upload round-trips to the same DER", ctx do
      cert = create_cert!(valid_params(ctx), ctx)

      assert X509.certificate_ders(cert.cert_pem) ==
               X509.certificate_ders(ctx.fx.client.cert_pem)
    end
  end

  describe "create — PEM validation" do
    test "a PEM containing multiple certificates → invalid_pem", ctx do
      # Leaf + intermediate concatenated — what a user pastes when they grab
      # a fullchain file. Pinning needs only the leaf; refuse, don't guess.
      multi_pem = ctx.fx.client.cert_pem <> ctx.fx.client.chain_pem

      valid_params(ctx, %{cert_pem: multi_pem})
      |> create_cert(ctx)
      |> assert_error(InvalidPem)
    end

    test "garbage input → invalid_pem", ctx do
      valid_params(ctx, %{cert_pem: "not a certificate"})
      |> create_cert(ctx)
      |> assert_error(InvalidPem)
    end

    test "missing cert_pem → Ash Required; non-armored blob → pem_required", ctx do
      # An ABSENT required attribute is Ash's own Required error (the same
      # split as the JSON:API layer, 028 precedent) …
      assert {:error, %Ash.Error.Invalid{errors: errors}} =
               valid_params(ctx)
               |> Map.delete(:cert_pem)
               |> create_cert(ctx)

      assert Enum.any?(errors, &match?(%Ash.Error.Changes.Required{field: :cert_pem}, &1))

      # … while pem_required means PRESENT but not PEM-armored input.
      valid_params(ctx, %{cert_pem: Base.encode64(:crypto.strong_rand_bytes(48))})
      |> create_cert(ctx)
      |> assert_error(PemRequired)
    end

    test "expired certificate → certificate_expired", ctx do
      expired = MtlsFixtures.expired_client()

      valid_params(ctx, %{cert_pem: expired.cert_pem})
      |> create_cert(ctx)
      |> assert_error(CertificateExpired)
    end
  end

  describe "create — global fingerprint uniqueness" do
    test "the same cert cannot be registered twice, even in another tenant", ctx do
      _first = create_cert!(valid_params(ctx), ctx)

      other_tenant = TestHelpers.create_tenant()
      other_admin = TestHelpers.create_user(%{current_tenant_id: other_tenant.id})
      other_client = TestHelpers.create_client(other_tenant)

      result =
        create_cert(
          valid_params(ctx, %{client_id: other_client.id}),
          %{tenant: other_tenant, admin: other_admin}
        )

      # One cert ⇒ exactly one client, globally: a second registration
      # anywhere is rejected. In ANOTHER tenant the refusal is the opaque
      # CertificateNotRegistrable (it must not confirm the certificate exists).
      assert_error(result, Alternera.SSL.Errors.CertificateNotRegistrable)
    end

    test "duplicate registration in the SAME tenant is also rejected", ctx do
      _first = create_cert!(valid_params(ctx), ctx)

      assert {:error, error} = create_cert(valid_params(ctx, %{name: "again"}), ctx)
      assert inspect(error, limit: :infinity) =~ ~r/fingerprint/i
    end
  end

  describe "create — client binding" do
    test "client belonging to a different tenant → client_not_found", ctx do
      other_tenant = TestHelpers.create_tenant()
      foreign_client = TestHelpers.create_client(other_tenant)

      valid_params(ctx, %{client_id: foreign_client.id})
      |> create_cert(ctx)
      |> assert_error(ClientNotFound)
    end

    test "nonexistent client id → client_not_found", ctx do
      valid_params(ctx, %{client_id: Ecto.UUID.generate()})
      |> create_cert(ctx)
      |> assert_error(ClientNotFound)
    end
  end

  describe "create — tenant_id is not an accepted attribute (028 gotcha)" do
    test ":create does not accept :tenant_id" do
      # Accepting it would make it a REQUIRED JSON:API body attribute and
      # let callers spoof it; multitenancy fills it instead.
      accepts = Info.action(ProxyClientCertificate, :create).accept
      refute :tenant_id in accepts
    end

    test "a tenant_id in the attrs map cannot override multitenancy", ctx do
      other_tenant = TestHelpers.create_tenant()

      case create_cert(valid_params(ctx, %{tenant_id: other_tenant.id}), ctx) do
        # Refusing the unknown input outright is fine …
        {:error, _} ->
          :ok

        # … and so is ignoring it — but it must never win.
        {:ok, cert} ->
          assert cert.tenant_id == ctx.tenant.id
      end
    end
  end

  describe ":generate — server-side certificate generation" do
    # The RSA key pair is generated after authorization: building the
    # changeset (which runs the action's changes) generates nothing, and a
    # caller the policies refuse gets 403 with no key made for it.
    test "the key pair is generated only after authorization", ctx do
      other_admin =
        TestHelpers.create_user(%{current_tenant_id: TestHelpers.create_tenant().id})

      changeset =
        Ash.Changeset.for_create(
          ProxyClientCertificate,
          :generate,
          %{name: "refused-laptop"},
          actor: other_admin,
          tenant: ctx.tenant.id,
          authorize?: true
        )

      assert Ash.Changeset.get_attribute(changeset, :cert_pem) == nil
      assert changeset.context[:generated_private_key_pem] == nil
      assert {:error, %Ash.Error.Forbidden{}} = Ash.create(changeset)
    end

    test "happy path: derives subject/serial/fingerprint/validity from the generated cert, and returns the private key exactly once",
         ctx do
      cert =
        generate_cert!(
          %{
            name: "generated-laptop",
            client_id: ctx.client.id,
            validity_days: 30
          },
          ctx
        )

      # Same derived-field contract as an uploaded certificate: the values
      # come from re-parsing the (now generated) cert_pem via
      # ValidateProxyClientCertificate, so they must be self-consistent.
      {otp_cert, der} = otp_cert_and_der(cert.cert_pem)

      assert cert.subject == X509.subject_string(otp_cert)
      assert cert.subject =~ "CN=generated-laptop"
      assert cert.fingerprint_sha256 == X509.fingerprint(der)
      assert cert.fingerprint_sha256 =~ ~r/^[0-9a-f]{64}$/
      assert is_binary(cert.serial_number)

      assert cert.active == true
      assert cert.client_id == ctx.client.id
      assert cert.tenant_id == ctx.tenant.id

      # validity_until ≈ now + validity_days (exact — no backdating on
      # notAfter); valid_from is backdated a few minutes for clock-skew
      # tolerance, so only assert it is not in the future.
      now = DateTime.utc_now()
      expected_until = DateTime.add(now, 30, :day)

      assert DateTime.compare(cert.valid_from, now) in [:lt, :eq]
      assert abs(DateTime.diff(cert.valid_until, expected_until, :second)) < 60

      # The private key is handed back exactly once, in metadata — never as
      # a persisted attribute (the resource has no key column at all).
      private_key_pem = cert.__metadata__[:private_key_pem]
      assert is_binary(private_key_pem)
      assert private_key_pem =~ "PRIVATE KEY"

      {:ok, private_key} = X509.decode_private_key(private_key_pem)
      assert X509.keys_match?(otp_cert, private_key)
    end

    test "validity_days defaults to 365 when omitted", ctx do
      cert = generate_cert!(%{name: "default-validity", client_id: ctx.client.id}, ctx)

      expected_until = DateTime.add(DateTime.utc_now(), 365, :day)
      assert abs(DateTime.diff(cert.valid_until, expected_until, :second)) < 60
    end

    test "validity_days below the 1-day minimum is rejected", ctx do
      assert {:error, %Ash.Error.Invalid{}} =
               generate_cert(
                 %{name: "too-short", client_id: ctx.client.id, validity_days: 0},
                 ctx
               )
    end

    test "validity_days above the 1095-day maximum is rejected", ctx do
      assert {:error, %Ash.Error.Invalid{}} =
               generate_cert(
                 %{name: "too-long", client_id: ctx.client.id, validity_days: 1096},
                 ctx
               )
    end

    test ":generate does not accept :cert_pem — a caller-supplied cert is refused, not silently ignored",
         ctx do
      accepts = Info.action(ProxyClientCertificate, :generate).accept
      refute :cert_pem in accepts

      assert {:error, _} =
               generate_cert(
                 %{
                   name: "smuggled-cert",
                   client_id: ctx.client.id,
                   cert_pem: ctx.fx.client.cert_pem
                 },
                 ctx
               )
    end

    test "the private key is never persisted: reloading the record has no key metadata", ctx do
      cert = generate_cert!(%{name: "reload-me", client_id: ctx.client.id}, ctx)
      assert cert.__metadata__[:private_key_pem]

      {:ok, reloaded} =
        ProxyClientCertificate
        |> Ash.get(cert.id, tenant: ctx.tenant.id, authorize?: false)

      refute reloaded.__metadata__[:private_key_pem]
    end

    test "generated cert's client must belong to the same tenant → client_not_found",
         ctx do
      other_tenant = TestHelpers.create_tenant()
      foreign_client = TestHelpers.create_client(other_tenant)

      %{name: "cross-tenant", client_id: foreign_client.id}
      |> generate_cert(ctx)
      |> assert_error(ClientNotFound)
    end
  end

  describe "update / lifecycle" do
    test "update changes name and description only", ctx do
      cert = create_cert!(valid_params(ctx), ctx)

      {:ok, updated} =
        cert
        |> Ash.Changeset.for_update(:update, %{name: "renamed", description: "work laptop"},
          actor: ctx.admin,
          tenant: ctx.tenant.id,
          authorize?: true
        )
        |> Ash.update()

      assert updated.name == "renamed"
      assert updated.description == "work laptop"
      # Material untouched.
      assert updated.fingerprint_sha256 == cert.fingerprint_sha256
      assert updated.cert_pem == cert.cert_pem
    end

    test "update refuses certificate material (immutable — rotation is create+delete)", ctx do
      cert = create_cert!(valid_params(ctx), ctx)
      stranger = MtlsFixtures.stranger_client()

      assert {:error, _} =
               cert
               |> Ash.Changeset.for_update(:update, %{cert_pem: stranger.cert_pem},
                 actor: ctx.admin,
                 tenant: ctx.tenant.id,
                 authorize?: true
               )
               |> Ash.update()
    end

    test "deactivate and activate flip the active flag", ctx do
      cert = create_cert!(valid_params(ctx), ctx)
      assert cert.active

      {:ok, cert} =
        cert
        |> Ash.Changeset.for_update(:deactivate, %{},
          actor: ctx.admin,
          tenant: ctx.tenant.id,
          authorize?: true
        )
        |> Ash.update()

      refute cert.active

      {:ok, cert} =
        cert
        |> Ash.Changeset.for_update(:activate, %{},
          actor: ctx.admin,
          tenant: ctx.tenant.id,
          authorize?: true
        )
        |> Ash.update()

      assert cert.active
    end
  end
end
