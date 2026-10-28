defmodule AlterneraProxy.Pipelines.PipelineFromExchangeTest do
  @moduledoc """
  The pipeline a recorded exchange suggests matches requests like it (host,
  method, path, never the query) and starts with the default Implementation
  for the door its host comes in by (Upstream on the forward proxy,
  Continue on a reverse site with an upstream);
  the seed is a pipeline the resource accepts as it is.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.HostPattern
  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Pipelines.{Matcher, PipelineFromExchange}

  @tenant "00000000-0000-0000-0000-000000000000"

  defp exchange(attrs),
    do:
      Map.merge(
        %{
          id: "019a0000-0000-7000-8000-000000000042",
          method: "POST",
          url: "https://API.Example.com:8443/orders/42?debug=1"
        },
        attrs
      )

  test "matches the recorded request's host, method and path" do
    {:ok, pipeline} = PipelineFromExchange.seed(exchange(%{}), @tenant)

    assert pipeline.host_pattern == "api.example.com"
    assert pipeline.name == "POST api.example.com/orders/42"

    # The Host field takes no port: the non-default port is a Port condition.
    assert pipeline.conditions == [
             %{"type" => "method", "value" => "POST"},
             %{"type" => "path", "pattern" => "/orders/42", "operator" => "equals"},
             %{"type" => "port", "operator" => "equals", "value" => 8443}
           ]

    # No reverse site matches the host, so the exchange came in by the
    # forward proxy: the default Implementation is Upstream there, not the
    # single Continue a pipeline started with before the sections.
    assert pipeline.before == []
    assert [%{"plugin" => "upstream"}] = pipeline.implementation
    assert pipeline.after == []
    assert pipeline.source_exchange_id == "019a0000-0000-7000-8000-000000000042"
    assert pipeline.enabled

    request = %{
      method: "POST",
      host: "api.example.com",
      port: 8443,
      path: "/orders/42",
      headers: %{},
      query_string: "debug=1"
    }

    match = %{host_pattern: pipeline.host_pattern, conditions: pipeline.conditions}
    assert Matcher.matches?(match, request)
    refute Matcher.matches?(match, %{request | method: "GET"})
    refute Matcher.matches?(match, %{request | path: "/orders/43"})
    refute Matcher.matches?(match, %{request | port: 443})
  end

  test "an exchange a pipeline rewrote seeds from the request the client sent" do
    # The recorded url/method are the head as forwarded; original_request is
    # the client's, kept because a pipeline changed it.
    {:ok, pipeline} =
      PipelineFromExchange.seed(
        exchange(%{
          method: "PUT",
          url: "https://backend.internal:9000/v2/orders/42",
          original_request: %{
            "method" => "post",
            "url" => "https://API.Example.com:8443/orders/42?debug=1",
            "headers" => %{"host" => "API.Example.com:8443"}
          }
        }),
        @tenant
      )

    assert pipeline.host_pattern == "api.example.com"
    assert pipeline.name == "POST api.example.com/orders/42"

    # The Host field takes no port: the non-default port is a Port condition.
    assert pipeline.conditions == [
             %{"type" => "method", "value" => "POST"},
             %{"type" => "path", "pattern" => "/orders/42", "operator" => "equals"},
             %{"type" => "port", "operator" => "equals", "value" => 8443}
           ]
  end

  test "a port that is not the scheme's default becomes a Port condition" do
    for {url, host, port} <- [
          {"https://api.example.com/x", "api.example.com", nil},
          {"https://api.example.com:443/x", "api.example.com", nil},
          {"http://api.example.com:80/x", "api.example.com", nil},
          {"http://api.example.com:443/x", "api.example.com", 443},
          {"http://localhost:8082/x", "localhost", 8082},
          {"http://[::1]:8080/x", "::1", 8080}
        ] do
      {:ok, pipeline} = PipelineFromExchange.seed(exchange(%{url: url}), @tenant)
      assert pipeline.host_pattern == host, url
      assert HostPattern.validate_match_host(pipeline.host_pattern) == :ok, url

      port_conditions = Enum.filter(pipeline.conditions, &(&1["type"] == "port"))

      expected =
        if port, do: [%{"type" => "port", "operator" => "equals", "value" => port}], else: []

      assert port_conditions == expected, url

      # It matches the request it was made from.
      %URI{host: request_host, port: request_port} = URI.parse(url)
      assert HostPattern.match?(pipeline.host_pattern, request_host, request_port), url
    end
  end

  test "without an original request the recorded url and method are the seed" do
    for original <- [nil, %{}] do
      {:ok, pipeline} =
        PipelineFromExchange.seed(exchange(%{original_request: original}), @tenant)

      assert pipeline.host_pattern == "api.example.com"
      assert pipeline.name == "POST api.example.com/orders/42"
    end
  end

  test "an original request without a host falls back to the recorded url" do
    {:ok, pipeline} =
      PipelineFromExchange.seed(
        exchange(%{original_request: %{"method" => "GET", "url" => "/orders/42"}}),
        @tenant
      )

    assert pipeline.host_pattern == "api.example.com"
    assert pipeline.name == "POST api.example.com/orders/42"
  end

  test "an exchange without a response is a source too" do
    assert {:ok, _} =
             PipelineFromExchange.seed(
               exchange(%{status_code: nil, termination: "aborted"}),
               @tenant
             )
  end

  test "a bare host gets the root path; a missing URL is refused" do
    {:ok, pipeline} = PipelineFromExchange.seed(exchange(%{url: "http://example.com"}), @tenant)
    assert [_method, %{"pattern" => "/"}] = pipeline.conditions

    assert {:error, message} = PipelineFromExchange.seed(exchange(%{url: nil}), @tenant)
    assert message =~ "no URL"
  end

  test "the seed saves as it is" do
    tenant = AlterneraProxy.TestHelpers.create_tenant()
    {:ok, seed} = PipelineFromExchange.seed(exchange(%{}), tenant.id)

    attrs =
      seed
      |> Map.take([
        :tenant_id,
        :name,
        :host_pattern,
        :priority,
        :enabled,
        :conditions,
        :before,
        :implementation,
        :after
      ])

    assert {:ok, saved} =
             Pipelines.Pipeline
             |> Ash.Changeset.for_create(:create, attrs)
             |> Ash.create(authorize?: false, tenant: tenant.id)

    assert saved.before == seed.before
    assert saved.implementation == seed.implementation
    assert saved.after == seed.after
    assert saved.on_error == []
  end
end
