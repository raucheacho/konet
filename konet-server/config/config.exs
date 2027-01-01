import Config

config :konet, KonetWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [html: KonetWeb.ErrorHTML, json: KonetWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: Konet.PubSub,
  live_view: [signing_salt: "Xp4kR9mN"]

config :konet,
  # Overridden in every environment: runtime.exs raises in :prod, generates a
  # random one in :dev, and test.exs pins its own. Left here only so
  # Application.get_env has a key to find during compilation.
  jwt_secret: nil,
  secret_file: nil,
  anon_key: nil,
  service_key: nil,
  studio_password: nil,
  rate_limit_messages: 60,
  rate_limit_connections: 200,
  history_limit: 0,
  history_ttl_seconds: 900,
  allowed_origins: nil,
  trust_proxy_headers: false,
  log_broadcasts: true,
  webhook_url: nil,
  webhook_secret: nil,
  webhook_retries: 3

config :logger, :console,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id]

config :phoenix, :json_library, Jason

# The socket's connection parameters are logged, and the token is one of them.
config :phoenix, :filter_parameters, ["password", "token"]

config :esbuild,
  version: "0.21.5",
  konet: [
    args:
      ~w(js/app.js --bundle --target=es2017 --outdir=../priv/static/assets --external:/fonts/* --external:/images/*),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => Path.expand("../deps", __DIR__)}
  ]

import_config "#{config_env()}.exs"
