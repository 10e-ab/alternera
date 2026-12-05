defmodule Alternera.AssistantEval.ExploreFixture do
  @moduledoc """
  The tenant the assistant eval's `explore` tasks ask about
  (`Alternera.AssistantEval.Tasks`): a shop of about a hundred pipelines,
  large enough that reading every pipeline one at a time costs a model
  real time, with the relations an agent has to find across them, some
  only inside a Script's Lua, where `list_pipelines`' summary of a step
  does not show them:

    * private helpers called by Call steps, by a Script's
      `pipeline.call`, through another helper (`orders api` → `customer
      lookup` → `audit log`), and one nothing calls (`legacy pricing`);
    * a store written by a Store step and by a Script's `store.put`,
      read by another pipeline (`sessions`);
    * Request steps to `billing.internal` and other hosts, with the
      secrets `PAYMENT_API_KEY` and `BILLING_TOKEN` in their headers;
    * pipeline tests, one of which mocks the `fetch-customer` call of
      the helper its pipeline calls;
    * distractors: a pipeline whose description names billing but calls
      nothing, a pipeline whose name says audit but only reads the audit
      store, filler pipelines that resemble each other.

  `answers/0` holds what a right answer to each question names, and what
  it must not name, in one place, for the tasks and for the tools' own
  tests (`grep_pipelines`, `find_pipeline_references`) that run on the same
  tenant.
  """

  use Boundary, top_level?: true, check: [in: false, out: false]

  import Alternera.AssistantEval, only: [pipeline!: 3, pipeline: 2, pipeline_from_fields!: 2]

  alias Alternera.ExportImport.PipelineText
  alias Alternera.TestHelpers
  alias Alternera.Testing.PipelineTestDraft
  alias Alternera.Testing.Variable

  # Each written whole, as the stored pipeline reads back (a private
  # pipeline saved without an Implementation gets the Upstream one): a
  # `review` task hands the assistant one of them changed, and a text that
  # leaves a list out would empty it.
  @helpers [
    """
    name: audit log
    description: Records who did what, for the compliance team.
    host_pattern: '*'
    private: true
    labels: {host: api.shop.example, path: '[private]'}
    before:
      - id: record
        plugin: store
        configuration:
          operation: put
          store: audit
          key: ${request_id}
          value: ${method} ${path}
    implementation:
      - id: upstream
        type: upstream
    """,
    """
    name: customer lookup
    host_pattern: '*'
    private: true
    labels: {host: api.shop.example, path: '[private]'}
    before:
      - id: fetch-customer
        plugin: request
        configuration:
          proxy_user_id: __PROXY_USER__
          method: GET
          url: https://crm.internal/customers/lookup
          headers:
            - {name: Authorization, value: 'Bearer {{secret.CRM_TOKEN}}'}
      - id: audit
        plugin: call
        configuration:
          pipeline_name: audit log
    implementation:
      - id: upstream
        type: upstream
    """,
    """
    name: session check
    host_pattern: '*'
    private: true
    labels: {host: api.shop.example, path: '[private]'}
    before:
      - id: read-session
        plugin: store
        configuration:
          operation: get
          store: sessions
          key: ${client_ip}
          default: none
      - id: mark
        plugin: set
        configuration:
          values:
            - {to: {in: request_headers, name: X-Session}, value: checked}
    implementation:
      - id: upstream
        type: upstream
    """,
    """
    name: legacy pricing
    description: Old price rules, kept for reference.
    host_pattern: '*'
    private: true
    labels: {host: api.shop.example, path: '[private]'}
    before:
      - id: price
        plugin: request
        configuration:
          proxy_user_id: __PROXY_USER__
          method: GET
          url: https://billing.internal/prices/legacy
    implementation:
      - id: upstream
        type: upstream
    """,
    """
    name: tax helper
    host_pattern: '*'
    private: true
    labels: {host: api.shop.example, path: '[private]'}
    before:
      - id: tax-header
        plugin: set
        configuration:
          values:
            - {to: {in: request_headers, name: X-Tax-Region}, value: eu}
    implementation:
      - id: upstream
        type: upstream
    """
  ]

  @endpoints [
    """
    name: orders api
    host_pattern: api.shop.example
    conditions:
      - {type: path, operator: starts_with, value: /orders}
    before:
      - id: customer
        plugin: call
        configuration:
          pipeline_name: customer lookup
    implementation:
      - id: upstream
        type: upstream
    """,
    """
    name: customers api
    host_pattern: api.shop.example
    conditions:
      - {type: path, operator: starts_with, value: /customers}
    before:
      - id: session
        plugin: call
        configuration:
          pipeline_name: session check
    implementation:
      - id: upstream
        type: upstream
    """,
    """
    name: checkout
    host_pattern: api.shop.example
    conditions:
      - {type: path, operator: starts_with, value: /checkout}
    before:
      - id: charge
        plugin: request
        configuration:
          proxy_user_id: __PROXY_USER__
          method: POST
          url: https://billing.internal/charge
          headers:
            - {name: X-Api-Key, value: '{{secret.PAYMENT_API_KEY}}'}
      - id: audit
        plugin: call
        configuration:
          pipeline_name: audit log
    implementation:
      - id: upstream
        type: upstream
    """,
    """
    name: refunds
    host_pattern: api.shop.example
    conditions:
      - {type: path, operator: starts_with, value: /refunds}
    before:
      - id: refund
        plugin: request
        configuration:
          proxy_user_id: __PROXY_USER__
          method: POST
          url: https://billing.internal/refunds
          headers:
            - {name: X-Api-Key, value: '{{secret.PAYMENT_API_KEY}}'}
      - id: log-it
        plugin: script
        configuration:
          source: |
            pipeline.call("audit log")
            return "logged"
          target: {in: request_headers, name: X-Audited}
    implementation:
      - id: upstream
        type: upstream
    """,
    """
    name: invoices
    host_pattern: api.shop.example
    conditions:
      - {type: path, operator: starts_with, value: /invoices}
    before:
      - id: fetch-invoice
        plugin: request
        configuration:
          proxy_user_id: __PROXY_USER__
          method: GET
          url: https://billing.internal/invoices
          headers:
            - {name: Authorization, value: 'Bearer {{secret.BILLING_TOKEN}}'}
    implementation:
      - id: upstream
        type: upstream
    """,
    """
    name: tax quote
    host_pattern: api.shop.example
    conditions:
      - {type: path, operator: starts_with, value: /tax}
    before:
      - id: tax
        plugin: script
        configuration:
          source: |
            pipeline.call("tax helper")
            return req.headers["x-tax-region"]
          target: {in: request_headers, name: X-Region}
    implementation:
      - id: upstream
        type: upstream
    """,
    """
    name: login
    host_pattern: api.shop.example
    conditions:
      - {type: path, operator: equals, value: /login}
    after:
      - id: keep-session
        plugin: store
        configuration:
          operation: put
          store: sessions
          key: ${client_ip}
          value: active
    implementation:
      - id: upstream
        type: upstream
    """,
    """
    name: token refresh
    host_pattern: api.shop.example
    conditions:
      - {type: path, operator: equals, value: /token/refresh}
    before:
      - id: renew
        plugin: script
        configuration:
          source: |
            store.put("sessions", req.headers["authorization"], "active")
            return "renewed"
          target: {in: request_headers, name: X-Renewed}
    implementation:
      - id: upstream
        type: upstream
    """,
    """
    name: admin reports
    description: Sales reports for the billing team; billing.internal is never called from here.
    host_pattern: reports.shop.example
    before:
      - id: team
        plugin: set
        configuration:
          values:
            - {to: {in: request_headers, name: X-Team}, value: billing}
    implementation:
      - id: upstream
        type: upstream
    """,
    """
    name: audit viewer
    host_pattern: admin.shop.example
    conditions:
      - {type: path, operator: starts_with, value: /audit}
    before:
      - id: latest
        plugin: store
        configuration:
          operation: list
          store: audit
    implementation:
      - id: upstream
        type: upstream
    """,
    """
    name: shipping
    host_pattern: shipping.shop.example
    before:
      - id: rates
        plugin: request
        configuration:
          proxy_user_id: __PROXY_USER__
          method: GET
          url: https://carriers.internal/rates
    implementation:
      - id: upstream
        type: upstream
    """,
    """
    name: recommendations
    host_pattern: recommendations.shop.example
    before:
      - id: model
        plugin: request
        configuration:
          proxy_user_id: __PROXY_USER__
          method: POST
          url: https://ml.internal/recommend
    implementation:
      - id: upstream
        type: upstream
    """,
    # The relations below sit inside Lua, where a pipeline's one-line
    # summary does not show them.
    """
    name: loyalty
    host_pattern: loyalty.shop.example
    before:
      - id: points
        plugin: script
        configuration:
          source: |
            local customer = pipeline.call("customer lookup")
            return "member"
          target: {in: request_headers, name: X-Loyalty}
    implementation:
      - id: upstream
        type: upstream
    """,
    """
    name: wishlist
    host_pattern: wishlist.shop.example
    before:
      - id: owner
        plugin: script
        configuration:
          source: |
            local session = store.get("sessions", req.headers["authorization"])
            return session or "anonymous"
          target: {in: request_headers, name: X-Owner}
    implementation:
      - id: upstream
        type: upstream
    """,
    """
    name: giftcards
    host_pattern: giftcards.shop.example
    before:
      - id: card-key
        plugin: script
        configuration:
          source: |
            return tenant.secret("PAYMENT_API_KEY")
          target: {in: request_headers, name: X-Card-Key}
    implementation:
      - id: upstream
        type: upstream
    """
  ]

  # About a hundred pipelines in all, the size of a busy tenant: each
  # service once per region, alike but for their names and hosts.
  @services ~w(catalogue search reviews inventory returns newsletter locator images alerts
               coupons support)
  @regions ~w(eu us uk asia nordics latam brazil oceania)
  @filler for service <- @services, region <- @regions, do: {service, region}

  @doc """
  Builds the tenant: helpers first, so the Call steps resolve their names,
  a proxy user the Request steps call as and the secrets they name.
  """
  def build!(ctx) do
    caller = TestHelpers.create_proxy_user(ctx.tenant, %{pipelines_may_act_as: true})

    # The secrets the steps name, so that the tests run through them.
    for key <- ~w(CRM_TOKEN PAYMENT_API_KEY BILLING_TOKEN) do
      Variable
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: ctx.tenant.id,
        key: key,
        value: "secret-" <> String.downcase(key),
        is_secret: true,
        is_global: true
      })
      |> Ash.create!(tenant: ctx.tenant.id, authorize?: false)
    end

    # The names the Call steps' `pipeline_name` resolve against: the
    # pipelines made so far, carried along rather than read back from the
    # database before each of the hundred (which made the build quadratic).
    names =
      Enum.reduce(@helpers ++ @endpoints, names(ctx), fn yaml, names ->
        pipeline =
          pipeline!(ctx, String.replace(yaml, "__PROXY_USER__", to_string(caller.id)), names)

        Map.put(names, pipeline.name, to_string(pipeline.id))
      end)

    # The fillers name no pipeline and no proxy user, so what their text
    # parses to is the same for every tenant: parsed once per VM, not per
    # build (the YAML parse was about a quarter of a build).
    for fields <- filler_fields(names) do
      pipeline_from_fields!(ctx, fields)
    end

    test!(ctx, "orders api", "orders for a known customer", "/orders/1", [
      %{"kind" => "call", "pipeline" => "customer lookup", "step_id" => "fetch-customer"}
    ])

    test!(ctx, "checkout", "checkout charges the card", "/checkout", [
      %{"kind" => "call", "pipeline" => "checkout", "step_id" => "charge"}
    ])

    # The header session check sets reaches the upstream: a change of the
    # helper shows in its caller's test (the `review` tasks).
    test!(ctx, "customers api", "customers need a session", "/customers/1", [], [
      %{
        "type" => "request_header",
        "header_name" => "X-Session",
        "operator" => "equals",
        "value" => "checked"
      }
    ])

    %{}
  end

  @doc """
  The fixture's YAML of the pipeline `name` (a helper or one of the named
  pipelines), for a task that hands the assistant a change of it.
  """
  def yaml(name) do
    Enum.find(@helpers ++ @endpoints, &String.starts_with?(&1, "name: #{name}\n")) ||
      raise ArgumentError, "the fixture has no pipeline #{inspect(name)}"
  end

  @doc """
  What a right answer to each `explore` question names (`expected`) and
  must not name (`unexpected`), by question id.
  """
  def answers do
    %{
      request_steps: %{
        expected: [
          "customer lookup",
          "legacy pricing",
          "checkout",
          "refunds",
          "invoices",
          "shipping",
          "recommendations"
        ],
        unexpected: ["orders api", "admin reports", "catalogue eu", "tax quote", "giftcards"]
      },
      audit_callers: %{
        expected: ["customer lookup", "orders api", "checkout", "refunds", "loyalty"],
        unexpected: ["audit viewer", "customers api", "invoices", "tax quote"]
      },
      session_store: %{
        expected: ["login", "token refresh", "session check", "wishlist"],
        unexpected: ["audit viewer", "audit log", "checkout"]
      },
      billing_host: %{
        expected: ["checkout", "refunds", "invoices", "legacy pricing"],
        unexpected: ["admin reports", "shipping", "recommendations", "orders api"]
      },
      payment_secret: %{
        expected: ["checkout", "refunds", "giftcards"],
        unexpected: ["invoices", "customer lookup", "legacy pricing"]
      },
      uncalled_private: %{
        expected: ["legacy pricing"],
        unexpected: ["tax helper", "audit log", "customer lookup", "session check"]
      },
      fetch_customer_mock: %{
        expected: ["orders for a known customer", "orders api"],
        unexpected: ["checkout charges the card", "customers need a session"]
      }
    }
  end

  @doc "A right answer naming the expected names, for a task's reference."
  def reference_answer(question), do: Enum.join(answers()[question].expected, ", ")

  # The fillers' parsed fields, kept in `:persistent_term` (written once
  # per VM; two tests that race to write it write the same value).
  # `names` is passed only to check the claim that the fillers call no
  # pipeline: parsed with and without it, a filler must read the same.
  defp filler_fields(names) do
    key = {__MODULE__, :filler_fields}

    case :persistent_term.get(key, nil) do
      nil ->
        fields =
          for filler <- @filler do
            yaml = filler(filler)
            {:ok, fields} = PipelineText.parse(yaml, %{})
            {:ok, ^fields} = PipelineText.parse(yaml, names)
            fields
          end

        :persistent_term.put(key, fields)
        fields

      fields ->
        fields
    end
  end

  defp filler({service, region}) do
    """
    name: #{service} #{region}
    host_pattern: #{service}.#{region}.shop.example
    before:
      - id: service
        plugin: set
        configuration:
          values:
            - {to: {in: request_headers, name: X-Service}, value: #{service}}
            - {to: {in: request_headers, name: X-Region}, value: #{region}}
    #{region_script(region)}
    implementation:
      - id: upstream
        type: upstream
    """
  end

  # Scripts that name nothing the questions ask about, so that a Script
  # step is not a sign by itself.
  defp region_script("eu") do
    """
      - id: consent
        plugin: script
        configuration:
          source: |
            return req.headers["cookie-consent"] or "none"
          target: {in: request_headers, name: X-Consent}
    """
    |> String.trim_trailing()
  end

  defp region_script(_region), do: ""

  # The names the Call steps' `pipeline_name` resolve against: the
  # pipelines made so far.
  defp names(ctx) do
    ctx
    |> Alternera.AssistantEval.pipelines()
    |> Map.new(&{&1.name, to_string(&1.id)})
  end

  defp test!(ctx, name, test_name, path, stubs, assertions \\ []) do
    stored = pipeline(ctx, name)

    draft =
      stored
      |> Map.from_struct()
      |> PipelineTestDraft.new()
      |> Map.merge(%{
        "name" => test_name,
        "input" => %{
          "method" => "GET",
          "url" => "http://api.shop.example" <> path,
          "headers" => [],
          "body" => ""
        },
        # The upstream's answer, and each mocked call's.
        "stubs" =>
          Enum.map(
            [%{"kind" => "upstream", "pipeline" => name, "step_id" => nil} | stubs],
            &stub(ctx, &1)
          ),
        "expectations" => %{
          "combinator" => "and",
          "assertions" =>
            Enum.map(
              [%{"type" => "status_code", "operator" => "equals", "value" => "200"} | assertions],
              &Map.merge(%{"id" => Ecto.UUID.generate(), "enabled" => true}, &1)
            ),
          "groups" => []
        }
      })

    {:ok, test} = PipelineTestDraft.save(draft, stored.id, nil, ctx.actor, ctx.tenant.id)
    test
  end

  defp stub(ctx, %{"pipeline" => owner} = stub) do
    stub
    |> Map.delete("pipeline")
    |> Map.merge(%{
      "key" => Ecto.UUID.generate(),
      "id" => nil,
      "pipeline_id" => to_string(pipeline(ctx, owner).id),
      "ordinal" => 0,
      "method" => "GET",
      "url" => "https://example.internal/",
      "status_code" => 200,
      "response_headers" => [["content-type", "application/json"]],
      "response_text_body" => "{}",
      "binary" => false
    })
  end
end
