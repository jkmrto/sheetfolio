import Config

# The test environment starts no services, so it has no secrets to look up.
if config_env() != :test do
  credentials =
    case System.get_env("GOOGLE_CREDENTIALS_JSON") do
      nil ->
        path =
          System.get_env("GOOGLE_APPLICATION_CREDENTIALS") ||
            raise "Missing GOOGLE_CREDENTIALS_JSON or GOOGLE_APPLICATION_CREDENTIALS"

        path |> File.read!() |> Jason.decode!()

      json ->
        Jason.decode!(json)
    end

  config :sheetfolio, google_credentials: credentials

  # An empty password would let anyone in, so production refuses to boot without one.
  app_password =
    case {config_env(), System.get_env("APP_PASSWORD", "")} do
      {:prod, ""} -> raise "Missing APP_PASSWORD environment variable"
      {_env, password} -> password
    end

  config :sheetfolio, app_password: app_password

  # Where the second login step sends its code. Without it a password alone would
  # be enough, so production refuses to boot; elsewhere the step is skipped.
  telegram =
    case {config_env(), System.get_env("TELEGRAM_BOT_TOKEN", ""),
          System.get_env("TELEGRAM_CHAT_ID", "")} do
      {_env, token, chat_id} when token != "" and chat_id != "" ->
        %{token: token, chat_id: chat_id}

      {:prod, _token, _chat_id} ->
        raise "Missing TELEGRAM_BOT_TOKEN or TELEGRAM_CHAT_ID environment variable"

      _unset ->
        nil
    end

  config :sheetfolio, telegram: telegram

  # Bearer token for /mcp; unset leaves the MCP endpoint refusing everything.
  config :sheetfolio, mcp_token: System.get_env("MCP_TOKEN")

  spreadsheet_id =
    System.get_env("SPREADSHEET_ID") ||
      raise "Missing SPREADSHEET_ID environment variable"

  config :sheetfolio, spreadsheet_id: spreadsheet_id

  mongodb_uri =
    System.get_env("MONGODB_URI") ||
      raise "Missing MONGODB_URI environment variable"

  config :sheetfolio, mongodb_uri: mongodb_uri
end

if config_env() == :prod do
  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise "Missing SECRET_KEY_BASE environment variable"

  port = String.to_integer(System.get_env("PORT") || "4000")
  host = System.get_env("PHX_HOST") || "sheetfolio.fly.dev"

  config :sheetfolio, SheetfolioWeb.Endpoint,
    server: true,
    url: [host: host, port: 443, scheme: "https"],
    http: [ip: {0, 0, 0, 0}, port: port],
    secret_key_base: secret_key_base
end
