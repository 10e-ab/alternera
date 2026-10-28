This is an Elixir Phoenix web application that acts as an HTTP/HTTPS proxy with monitoring, recording, and routing capabilities.

## Key technologies
- Elixir 1.19 / OTP 28
- Phoenix 1.8 (LiveView)
- Ash Framework for resources
- Ecto with PostgreSQL
- Tailwind CSS

## Important guidelines
- Use `mix precommit` to validate changes (runs formatter, credo, and tests)
- Use `mix ash.codegen` for database migrations, never `mix ecto.gen.migration`
- Always log errors with `Logger.error/1` — never silently swallow errors
- Use LiveView streams for collections, never plain lists
- For high-frequency LiveView updates, use `AlterneraProxy.StreamBuffer`
- Phoenix 1.8: templates always start with `<Layouts.app flash={@flash} ...>`
- Avoid LiveComponents unless strictly necessary
- Keep commit messages short and descriptive

## Testing
- Unit tests: `mix test`
- System tests: `./system_test/run_system_test.sh`
- Load tests: `./load_test/run_load_test.sh`

## Project structure
- `lib/alternera_proxy/proxy/` — Core proxy server, HTTP/2 handler, connection pools
- `lib/alternera_proxy_web/live/` — Phoenix LiveView modules
- `lib/alternera_proxy/routing_rules/` — Ash resources for routing rules
- `lib/alternera_proxy/testing/` — Test execution engine
