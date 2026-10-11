defmodule ReactiveProxy.Pipelines.WireSecretsTest do
  @moduledoc """
  `Pipelines.WireSecrets`: secret references resolved where the request
  leaves the proxy, in the form each place takes; references the tenant
  does not own left as they are; a value a header cannot carry refused.
  """
  use ReactiveProxy.DataCase, async: true

  import ReactiveProxy.TenantVarFixtures
  import ReactiveProxy.TestHelpers, only: [create_tenant: 0]

  alias ReactiveProxy.Pipelines.TenantVars
  alias ReactiveProxy.Pipelines.WireSecrets

  setup do
    tenant = create_tenant()
    create_variable(tenant.id, "BASE", "https://partner.example.com")
    create_variable(tenant.id, "TOKEN", "s3cr3t-value", secret: true)
    create_variable(tenant.id, "ODD", "a b/c&d=e", secret: true)
    create_variable(tenant.id, "BROKEN", "line\r\nbreak", secret: true)
    %{tenant: tenant, scope: WireSecrets.scope(tenant.id)}
  end

  describe "references?/1 and references_target?/1" do
    test "see the written form, and the percent-encoded one in a target" do
      assert WireSecrets.references?("x {{secret.TOKEN}}")
      refute WireSecrets.references?("x {{TOKEN}} %7B%7Bsecret.TOKEN%7D%7D")
      assert WireSecrets.references_target?("/x?k=%7B%7Bsecret.TOKEN%7D%7D")
      assert WireSecrets.references_target?("/x?k=%7b%7bsecret.TOKEN%7d%7d")
      refute WireSecrets.references_target?("/x?k={{TOKEN}}")
      refute WireSecrets.references?(nil)
    end
  end

  describe "a header value" do
    test "takes the value as it is", %{scope: scope} do
      assert WireSecrets.resolve_header_value("Bearer {{secret.TOKEN}}", scope) ==
               {:ok, "Bearer s3cr3t-value"}
    end

    test "leaves a plain variable, an undefined name and other braces alone", %{scope: scope} do
      text = "{{BASE}} {{secret.NOPE}} {{secret.BASE}} {{ secret.TOKEN }} {{secret.token}}"
      assert WireSecrets.resolve_header_value(text, scope) == {:ok, text}
    end

    test "refuses a value with a line break or a NUL", %{scope: scope} do
      assert {:error, message} = WireSecrets.resolve_header_value("X {{secret.BROKEN}}", scope)
      assert message =~ "{{secret.BROKEN}}"
      assert message =~ "cannot be sent in a header"
      refute message =~ "break"
    end

    test "an undecryptable secret is an error that names the reference", %{tenant: tenant} do
      scope = %{WireSecrets.scope(tenant.id) | values: %{}}

      assert WireSecrets.resolve_header_value("{{secret.TOKEN}}", scope) ==
               {:error, "secret variable {{secret.TOKEN}} cannot be decrypted"}
    end
  end

  describe "a request target or URL" do
    test "resolves both forms of the reference with the value percent-encoded", %{scope: scope} do
      assert WireSecrets.resolve_target("/v1/{{secret.ODD}}/x?k=%7B%7Bsecret.ODD%7D%7D", scope) ==
               {:ok, "/v1/a%20b%2Fc%26d%3De/x?k=a%20b%2Fc%26d%3De"}
    end

    test "takes either case only in the escapes, as the precheck does", %{scope: scope} do
      target =
        "/{{secret.TOKEN}}?a=%7B%7bsecret.TOKEN%7d%7D&b=%7B%7BSECRET.TOKEN%7D%7D&c=%7B%7Bsecret.token%7D%7D"

      assert WireSecrets.resolve_target(target, scope) ==
               {:ok,
                "/s3cr3t-value?a=s3cr3t-value&b=%7B%7BSECRET.TOKEN%7D%7D&c=%7B%7Bsecret.token%7D%7D"}

      refute WireSecrets.references_target?("/x?b=%7B%7BSECRET.TOKEN%7D%7D")
      assert WireSecrets.references_target?("/x?a=%7b%7Bsecret.TOKEN%7D%7d")
    end

    test "resolve_url/2 reads the tenant's variables itself", %{tenant: tenant} do
      assert WireSecrets.resolve_url("https://h/x?k=%7b%7bsecret.TOKEN%7d%7d", tenant.id) ==
               {:ok, "https://h/x?k=s3cr3t-value"}

      assert WireSecrets.resolve_url("https://h/x?k={{TOKEN}}", tenant.id) ==
               {:ok, "https://h/x?k={{TOKEN}}"}
    end
  end

  describe "a body" do
    test "takes the value as it is, line breaks included", %{tenant: tenant} do
      assert WireSecrets.resolve_body(
               ~s({"t":"{{secret.TOKEN}}","b":"{{secret.BROKEN}}"}),
               tenant.id
             ) ==
               {:ok, ~s({"t":"s3cr3t-value","b":"line\r\nbreak"})}
    end

    test "comes back as it is without a reference", %{tenant: tenant} do
      assert WireSecrets.resolve_body("plain", tenant.id) == {:ok, "plain"}
    end
  end

  describe "a decoded header list" do
    test "resolves :path as a target and the rest as header values", %{tenant: tenant} do
      headers = [
        {":method", "GET"},
        {":path", "/x?k=%7B%7Bsecret.ODD%7D%7D"},
        {"authorization", "Bearer {{secret.TOKEN}}"},
        {"x-plain", "{{BASE}}"}
      ]

      assert WireSecrets.resolve_headers(headers, tenant.id) ==
               {:ok,
                [
                  {":method", "GET"},
                  {":path", "/x?k=a%20b%2Fc%26d%3De"},
                  {"authorization", "Bearer s3cr3t-value"},
                  {"x-plain", "{{BASE}}"}
                ]}
    end

    test "is the same list without a reference", %{tenant: tenant} do
      headers = [{":path", "/x"}, {"accept", "*/*"}]
      assert WireSecrets.resolve_headers(headers, tenant.id) == {:ok, headers}
    end

    test "fails on a value a header cannot carry", %{tenant: tenant} do
      assert {:error, _} = WireSecrets.resolve_headers([{"x", "{{secret.BROKEN}}"}], tenant.id)
    end
  end

  describe "an H1 head" do
    test "resolves the request line as a target and the block as header values", %{
      tenant: tenant
    } do
      line = "GET /x?k=%7B%7Bsecret.TOKEN%7D%7D HTTP/1.1\r\n"
      block = "Host: h\r\nAuthorization: Bearer {{secret.TOKEN}}\r\n\r\n"

      assert WireSecrets.resolve_head(line, block, tenant.id) ==
               {:ok, "GET /x?k=s3cr3t-value HTTP/1.1\r\n",
                "Host: h\r\nAuthorization: Bearer s3cr3t-value\r\n\r\n"}
    end

    test "hands the same binaries back without a reference", %{tenant: tenant} do
      line = "GET /x HTTP/1.1\r\n"
      block = "Host: h\r\n\r\n"
      assert WireSecrets.resolve_head(line, block, tenant.id) == {:ok, line, block}
    end

    test "without a tenant nothing resolves" do
      line = "GET /x HTTP/1.1\r\n"
      block = "X: {{secret.TOKEN}}\r\n\r\n"
      assert WireSecrets.resolve_head(line, block, nil) == {:ok, line, block}
    end
  end

  test "a step's resolution keeps the reference the wire resolves", %{scope: scope} do
    assert TenantVars.resolve("Bearer {{secret.TOKEN}}", scope) ==
             {:ok, "Bearer {{secret.TOKEN}}"}
  end
end
