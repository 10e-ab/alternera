defmodule AlterneraProxy.Pipelines.WireSecretsTest do
  @moduledoc """
  `Pipelines.WireSecrets`: secret references stamped with the exchange's
  token resolved where the request leaves the proxy, in the form each place
  takes; a reference without that token, or one the tenant does not own,
  left as it is; a value a header cannot carry refused; the token taken off
  again wherever the proxy keeps or shows the text.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TenantVarFixtures
  import AlterneraProxy.TestHelpers, only: [create_tenant: 0]

  alias AlterneraProxy.Pipelines.TenantVars
  alias AlterneraProxy.Pipelines.WireSecrets

  setup do
    tenant = create_tenant()
    create_variable(tenant.id, "BASE", "https://partner.example.com")
    create_variable(tenant.id, "TOKEN", "s3cr3t-value", secret: true)
    create_variable(tenant.id, "ODD", "a b/c&d=e", secret: true)
    create_variable(tenant.id, "BROKEN", "line\r\nbreak", secret: true)
    token = WireSecrets.new_token()
    %{tenant: tenant, scope: WireSecrets.scope(tenant.id), token: token}
  end

  # The reference a step writes, stamped with `token`, as written and
  # percent-encoded the way a path or query builder encodes it.
  defp ref(name, token), do: WireSecrets.stamp(name, token)
  defp encoded(name, token), do: "%7B%7Bsecret.#{name}.#{token}%7D%7D"

  describe "the token" do
    test "is 22 base64url characters, fresh each time" do
      token = WireSecrets.new_token()
      assert token =~ ~r/\A[A-Za-z0-9_-]{22}\z/
      refute token == WireSecrets.new_token()
    end

    test "stamps a reference, and nothing without one" do
      assert WireSecrets.stamp("TOKEN", "abc") == "{{secret.TOKEN.abc}}"
      assert WireSecrets.stamp("TOKEN", nil) == "{{secret.TOKEN}}"
    end

    test "a step's resolution writes the reference stamped with the scope's token", %{
      scope: scope,
      token: token
    } do
      assert TenantVars.resolve("Bearer {{secret.TOKEN}}", TenantVars.with_token(scope, token)) ==
               {:ok, "Bearer {{secret.TOKEN.#{token}}}"}

      assert TenantVars.resolve("Bearer {{secret.TOKEN}}", scope) ==
               {:ok, "Bearer {{secret.TOKEN}}"}
    end
  end

  describe "unstamp/1 and unstamp_term/1" do
    test "put both forms back as the setting writes them", %{token: token} do
      text =
        "#{ref("TOKEN", token)} /x?k=#{encoded("ODD", token)}&j=%7b%7bsecret.A.#{token}%7d%7d"

      assert WireSecrets.unstamp(text) ==
               "{{secret.TOKEN}} /x?k=%7B%7Bsecret.ODD%7D%7D&j=%7b%7bsecret.A%7d%7d"
    end

    test "leave text without a stamp, and a term without one, as it is", %{token: token} do
      plain = "{{secret.TOKEN}} {{BASE}} plain"
      assert WireSecrets.unstamp(plain) == plain

      term = %{headers: [{"a", "b"}], at: ~U[2026-10-11 10:00:00Z], n: 1}
      assert WireSecrets.unstamp_term(term) === term

      stamped = %{headers: [{"authorization", "Bearer #{ref("TOKEN", token)}"}], body: {:ok, "x"}}

      assert WireSecrets.unstamp_term(stamped) ==
               %{headers: [{"authorization", "Bearer {{secret.TOKEN}}"}], body: {:ok, "x"}}
    end

    test "unstamp_request/1 touches the fields a step writes", %{token: token} do
      request = %{
        url: "https://h/x?k=#{encoded("TOKEN", token)}",
        headers: %{"authorization" => "Bearer #{ref("TOKEN", token)}"},
        body: ref("TOKEN", token),
        secret_token: token
      }

      assert WireSecrets.unstamp_request(request) == %{
               url: "https://h/x?k=%7B%7Bsecret.TOKEN%7D%7D",
               headers: %{"authorization" => "Bearer {{secret.TOKEN}}"},
               body: "{{secret.TOKEN}}",
               secret_token: token
             }
    end

    test "unstamp_response/1 touches the headers only", %{token: token} do
      response = %{
        status: 200,
        headers: [{"X-Tok", "Bearer #{ref("TOKEN", token)}"}],
        body: ref("TOKEN", token)
      }

      assert WireSecrets.unstamp_response(response) == %{
               response
               | headers: [{"X-Tok", "Bearer {{secret.TOKEN}}"}]
             }

      assert WireSecrets.unstamp_response(%{status: 502}) == %{status: 502}
    end
  end

  describe "references?/1 and references_target?/1" do
    test "see the written form, and the percent-encoded one in a target", %{token: token} do
      assert WireSecrets.references?("x #{ref("TOKEN", token)}")
      refute WireSecrets.references?("x {{TOKEN}} #{encoded("TOKEN", token)}")
      assert WireSecrets.references_target?("/x?k=#{encoded("TOKEN", token)}")
      assert WireSecrets.references_target?("/x?k=%7b%7bsecret.TOKEN.#{token}%7d%7d")
      refute WireSecrets.references_target?("/x?k={{TOKEN}}")
      refute WireSecrets.references?(nil)
    end
  end

  describe "a header value" do
    test "takes the value as it is", %{scope: scope, token: token} do
      assert WireSecrets.resolve_header_value("Bearer #{ref("TOKEN", token)}", scope, token) ==
               {:ok, "Bearer s3cr3t-value"}
    end

    test "leaves a plain variable, an undefined name and other braces alone", %{
      scope: scope,
      token: token
    } do
      text =
        "{{BASE}} #{ref("NOPE", token)} #{ref("BASE", token)} {{ secret.TOKEN }} " <>
          "{{secret.token.#{token}}}"

      assert WireSecrets.resolve_header_value(text, scope, token) == {:ok, text}
    end

    test "leaves a reference without the exchange's token alone", %{scope: scope, token: token} do
      other = WireSecrets.new_token()
      text = "{{secret.TOKEN}} #{ref("TOKEN", other)} {{secret.TOKEN.short}}"

      assert WireSecrets.resolve_header_value(text, scope, token) == {:ok, text}

      assert WireSecrets.resolve_header_value(
               "#{ref("TOKEN", token)}|{{secret.TOKEN}}",
               scope,
               token
             ) ==
               {:ok, "s3cr3t-value|{{secret.TOKEN}}"}

      assert WireSecrets.resolve_header_value(ref("TOKEN", token), scope, nil) ==
               {:ok, ref("TOKEN", token)}
    end

    test "refuses a value with a line break or a NUL", %{scope: scope, token: token} do
      assert {:error, message} =
               WireSecrets.resolve_header_value("X #{ref("BROKEN", token)}", scope, token)

      assert message =~ "{{secret.BROKEN}}"
      assert message =~ "cannot be sent in a header"
      refute message =~ "break"
      refute message =~ token
    end

    test "an undecryptable secret is an error that names the reference", %{
      tenant: tenant,
      token: token
    } do
      scope = %{WireSecrets.scope(tenant.id) | values: %{}}

      assert WireSecrets.resolve_header_value(ref("TOKEN", token), scope, token) ==
               {:error, "secret variable {{secret.TOKEN}} cannot be decrypted"}
    end
  end

  describe "a request target or URL" do
    test "resolves both forms of the reference with the value percent-encoded", %{
      scope: scope,
      token: token
    } do
      target = "/v1/#{ref("ODD", token)}/x?k=#{encoded("ODD", token)}"

      assert WireSecrets.resolve_target(target, scope, token) ==
               {:ok, "/v1/a%20b%2Fc%26d%3De/x?k=a%20b%2Fc%26d%3De"}
    end

    test "takes either case only in the escapes, as the precheck does", %{
      scope: scope,
      token: token
    } do
      target =
        "/#{ref("TOKEN", token)}?a=%7B%7bsecret.TOKEN.#{token}%7d%7D" <>
          "&b=%7B%7BSECRET.TOKEN.#{token}%7D%7D&c=%7B%7Bsecret.token.#{token}%7D%7D"

      assert WireSecrets.resolve_target(target, scope, token) ==
               {:ok,
                "/s3cr3t-value?a=s3cr3t-value" <>
                  "&b=%7B%7BSECRET.TOKEN.#{token}%7D%7D&c=%7B%7Bsecret.token.#{token}%7D%7D"}

      refute WireSecrets.references_target?("/x?b=%7B%7BSECRET.TOKEN.#{token}%7D%7D")
      assert WireSecrets.references_target?("/x?a=%7b%7Bsecret.TOKEN.#{token}%7D%7d")
    end

    test "resolve_url/3 reads the tenant's variables itself", %{tenant: tenant, token: token} do
      assert WireSecrets.resolve_url(
               "https://h/x?k=%7b%7bsecret.TOKEN.#{token}%7d%7d",
               tenant.id,
               token
             ) == {:ok, "https://h/x?k=s3cr3t-value"}

      assert WireSecrets.resolve_url("https://h/x?k={{TOKEN}}", tenant.id, token) ==
               {:ok, "https://h/x?k={{TOKEN}}"}

      # A client's own reference, as written or with a guessed token.
      for url <- ["https://h/x?k=%7B%7Bsecret.TOKEN%7D%7D", "https://h/#{ref("TOKEN", "x")}"] do
        assert WireSecrets.resolve_url(url, tenant.id, token) == {:ok, url}
      end
    end
  end

  describe "a body" do
    test "takes the value as it is, line breaks included", %{tenant: tenant, token: token} do
      body = ~s({"t":"#{ref("TOKEN", token)}","b":"#{ref("BROKEN", token)}"})

      assert WireSecrets.resolve_body(body, tenant.id, token) ==
               {:ok, ~s({"t":"s3cr3t-value","b":"line\r\nbreak"})}
    end

    test "comes back as it is without a reference, or without the token", %{
      tenant: tenant,
      token: token
    } do
      assert WireSecrets.resolve_body("plain", tenant.id, token) == {:ok, "plain"}

      client = ~s({"t":"{{secret.TOKEN}}"})
      assert WireSecrets.resolve_body(client, tenant.id, token) == {:ok, client}
    end
  end

  describe "a decoded header list" do
    test "resolves :path as a target and the rest as header values", %{
      tenant: tenant,
      token: token
    } do
      headers = [
        {":method", "GET"},
        {":path", "/x?k=#{encoded("ODD", token)}"},
        {"authorization", "Bearer #{ref("TOKEN", token)}"},
        {"x-plain", "{{BASE}}"}
      ]

      assert WireSecrets.resolve_headers(headers, tenant.id, token) ==
               {:ok,
                [
                  {":method", "GET"},
                  {":path", "/x?k=a%20b%2Fc%26d%3De"},
                  {"authorization", "Bearer s3cr3t-value"},
                  {"x-plain", "{{BASE}}"}
                ]}
    end

    test "is the same list without a reference", %{tenant: tenant, token: token} do
      headers = [{":path", "/x"}, {"accept", "*/*"}]
      assert WireSecrets.resolve_headers(headers, tenant.id, token) == {:ok, headers}
    end

    test "fails on a value a header cannot carry", %{tenant: tenant, token: token} do
      assert {:error, _} =
               WireSecrets.resolve_headers([{"x", ref("BROKEN", token)}], tenant.id, token)
    end
  end

  describe "an H1 head" do
    test "resolves the request line as a target and the block as header values", %{
      tenant: tenant,
      token: token
    } do
      line = "GET /x?k=#{encoded("TOKEN", token)} HTTP/1.1\r\n"
      block = "Host: h\r\nAuthorization: Bearer #{ref("TOKEN", token)}\r\n\r\n"

      assert WireSecrets.resolve_head(line, block, tenant.id, token) ==
               {:ok, "GET /x?k=s3cr3t-value HTTP/1.1\r\n",
                "Host: h\r\nAuthorization: Bearer s3cr3t-value\r\n\r\n"}
    end

    test "hands the same binaries back without a reference", %{tenant: tenant, token: token} do
      line = "GET /x HTTP/1.1\r\n"
      block = "Host: h\r\n\r\n"
      assert WireSecrets.resolve_head(line, block, tenant.id, token) == {:ok, line, block}
    end

    test "without a tenant, or without a token, nothing resolves", %{
      tenant: tenant,
      token: token
    } do
      line = "GET /x HTTP/1.1\r\n"
      block = "X: #{ref("TOKEN", token)}\r\n\r\n"
      assert WireSecrets.resolve_head(line, block, nil, token) == {:ok, line, block}
      assert WireSecrets.resolve_head(line, block, tenant.id, nil) == {:ok, line, block}
    end
  end

  describe "an exchange that says which parts hold a stamp" do
    setup %{token: token} do
      stamped = WireSecrets.stamp("TOKEN", token)
      %{stamped: stamped}
    end

    test "a request whose parts are none comes back as it is, unsearched", %{stamped: stamped} do
      # Holding a stamp anyway shows nothing searched it: the request says
      # none is there, and the producer is the one who would know.
      request = %{url: "http://x/a", headers: %{"x" => stamped}, secrets: []}
      assert WireSecrets.unstamp_request(request) === request
    end

    test "a request with a part, or that does not say, is searched whole", %{stamped: stamped} do
      for request <- [
            %{url: "http://x/a", headers: %{"x" => stamped}, secrets: [:url]},
            %{url: "http://x/a", headers: %{"x" => stamped}}
          ] do
        assert WireSecrets.unstamp_request(request).headers == %{"x" => "{{secret.TOKEN}}"}
      end
    end

    test "a recorded exchange whose metadata names no part is not searched", %{stamped: stamped} do
      prepared = %{url: "http://x/a", headers: %{"x" => stamped}, metadata: %{}}
      response = %{headers: %{"y" => stamped}}

      assert WireSecrets.unstamp_exchange(prepared, response) == {prepared, response}
    end

    test "a recorded exchange whose metadata names a part, or that has none, is unstamped whole",
         %{stamped: stamped} do
      response = %{headers: %{"y" => stamped}}

      for prepared <- [
            %{
              headers: %{"x" => "a"},
              body: stamped,
              metadata: %{"secrets" => ["request_headers"]}
            },
            %{headers: %{"x" => "a"}, body: stamped}
          ] do
        {request, response} = WireSecrets.unstamp_exchange(prepared, response)
        assert request.body == "{{secret.TOKEN}}"
        assert response.headers == %{"y" => "{{secret.TOKEN}}"}
      end
    end
  end
end
