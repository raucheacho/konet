package config

import (
	"crypto/rand"
	"encoding/hex"
	"fmt"
	"os"
	"path/filepath"
	"strconv"

	"github.com/BurntSushi/toml"
)

const ConfigFileName = "konet.config.toml"

// DefaultImage is the published server image. Overridable per project so a
// contributor can point the CLI at a locally built one — without that, the CLI
// could only ever exercise server code that had already shipped.
const DefaultImage = "ghcr.io/raucheacho/konet:latest"

type Config struct {
	Server   ServerConfig   `toml:"server"`
	Auth     AuthConfig     `toml:"auth"`
	Studio   StudioConfig   `toml:"studio"`
	Limits   LimitsConfig   `toml:"limits"`
	History  HistoryConfig  `toml:"history"`
	Webhooks WebhooksConfig `toml:"webhooks"`
}

type ServerConfig struct {
	Host string `toml:"host"`
	Port int    `toml:"port"`
	// Mode is "docker". The field is kept because existing config files carry
	// it, but it has one valid value: the CLI's whole job is running the
	// published container. It used to advertise "native" too, which was never
	// implemented — to run the server without Docker, run it from source with
	// `mix phx.server`.
	Mode string `toml:"mode"`
	// Image the container is started from. Empty means DefaultImage.
	Image string `toml:"image"`
	// AllowedOrigins is the WebSocket origin check: "*" (or empty) accepts any
	// origin, otherwise a comma-separated list.
	AllowedOrigins string `toml:"allowed_origins"`
	// TrustProxyHeaders makes the per-IP limits read X-Forwarded-For. Only for
	// a server behind a reverse proxy, which a local container is not.
	TrustProxyHeaders bool `toml:"trust_proxy_headers,omitempty"`
	// TrustedProxyHops is how many proxies append to X-Forwarded-For. 0 keeps
	// the server default (1).
	TrustedProxyHops int `toml:"trusted_proxy_hops,omitempty"`
	// LogBroadcasts turns the per-broadcast entry of the Studio's Logs page on
	// or off. Unset keeps the server default (on).
	LogBroadcasts *bool `toml:"log_broadcasts,omitempty"`
	// DataVolume, when set, is a Docker volume mounted at /data, where the
	// server keeps a secret rotated from the Studio (KONET_SECRET_FILE). The
	// rotation then survives a restart, and the file wins over jwt_secret
	// above: copy the new keys from the Studio into [auth]. Empty (the default)
	// keeps this file the only source of the secret, and a rotation lasts until
	// the next `konet start`.
	DataVolume string `toml:"data_volume,omitempty"`
}

type AuthConfig struct {
	AnonKey       string `toml:"anon_key"`
	ServiceKey    string `toml:"service_key"`
	JWTSecret     string `toml:"jwt_secret"`
	SecretKeyBase string `toml:"secret_key_base"`
}

// The Studio is served by the Konet server itself on the server port — it has
// no separate listener, so there is deliberately no port field here.
type StudioConfig struct {
	Password string `toml:"password"` // optional; empty disables the Studio login (fine for local dev)
}

// LimitsConfig mirrors the server's rate limits. Zero means "leave the server's
// own default alone" rather than "no limit".
type LimitsConfig struct {
	MessagesPerSecond    int `toml:"messages_per_second"`
	ConnectionsPerMinute int `toml:"connections_per_minute"`
	BinaryPerSecond      int `toml:"binary_per_second"`
	// MaxMessageBytes is the largest message, JSON or binary, a member may send.
	MaxMessageBytes int `toml:"max_message_bytes,omitempty"`
	// LoginsPerMinute bounds Studio sign-in attempts per IP.
	LoginsPerMinute int `toml:"logins_per_minute,omitempty"`
	// FloorMaxHoldMs is how long a floor may be held before the server frees it.
	FloorMaxHoldMs int `toml:"floor_max_hold_ms,omitempty"`
	// MultiplexMaxMembers caps the members of a multiplex topic. A pointer
	// because 0 means something to the server (no ceiling): unset keeps its
	// default (16), 0 is passed through.
	MultiplexMaxMembers *int `toml:"multiplex_max_members,omitempty"`
}

// HistoryConfig controls the replay buffer. Limit 0 disables it, which is also
// the server's default.
type HistoryConfig struct {
	Limit      int `toml:"limit"`
	TTLSeconds int `toml:"ttl_seconds"`
}

type WebhooksConfig struct {
	URL    string `toml:"url"`
	Secret string `toml:"secret"`
	// Retries is the total number of attempts per event (1 disables retrying).
	Retries int `toml:"retries,omitempty"`
	// Concurrency caps deliveries in flight; beyond it events are dropped.
	Concurrency int `toml:"concurrency,omitempty"`
}

// SecretFile is where the server keeps a rotated secret when DataVolume is set.
const SecretFile = "/data/jwt_secret"

func Default() *Config {
	return &Config{
		Server: ServerConfig{
			Host:           "localhost",
			Port:           4000,
			Mode:           "docker",
			Image:          DefaultImage,
			AllowedOrigins: "*",
		},
		Auth: AuthConfig{
			// Left empty rather than filled with a kt_anon_xxx placeholder: that
			// placeholder is not a JWT, so a server started before
			// `konet keys generate` got a token it could only reject, and the
			// failure surfaced as an unexplained "unauthorized" at connect time.
			AnonKey:       "",
			ServiceKey:    "",
			JWTSecret:     GenerateSecret(64),
			SecretKeyBase: GenerateSecret(64),
		},
		Studio:   StudioConfig{},
		Limits:   LimitsConfig{},
		History:  HistoryConfig{},
		Webhooks: WebhooksConfig{},
	}
}

func Load(dir string) (*Config, error) {
	path := filepath.Join(dir, ConfigFileName)
	var cfg Config
	if _, err := toml.DecodeFile(path, &cfg); err != nil {
		return nil, fmt.Errorf("cannot read %s: %w", path, err)
	}
	return &cfg, nil
}

func LoadFromCWD() (*Config, error) {
	cwd, err := os.Getwd()
	if err != nil {
		return nil, err
	}
	return Load(cwd)
}

func Save(cfg *Config, dir string) error {
	path := filepath.Join(dir, ConfigFileName)
	f, err := os.Create(path)
	if err != nil {
		return err
	}
	defer f.Close()

	enc := toml.NewEncoder(f)
	return enc.Encode(cfg)
}

func (c *Config) ServerBaseURL() string {
	return fmt.Sprintf("http://%s:%d", c.Server.Host, c.Server.Port)
}

func (c *Config) StudioURL() string {
	return fmt.Sprintf("http://%s:%d/studio", c.Server.Host, c.Server.Port)
}

// Image returns the image to run, falling back to the published one.
func (c *Config) Image() string {
	if c.Server.Image == "" {
		return DefaultImage
	}
	return c.Server.Image
}

// ServerEnv builds the container environment.
//
// Every variable the server reads is representable here; config_test.go holds
// the list and fails when the server gains one this does not pass. It used to
// be a hardcoded list of eight, then fell behind again as the server grew: the
// floor, multiplex, proxy, logging and webhook settings could not be
// reproduced locally.
func (c *Config) ServerEnv() []string {
	env := []string{
		"MIX_ENV=prod",
		"PHX_SERVER=true",
		fmt.Sprintf("KONET_HOST=%s", c.Server.Host),
		fmt.Sprintf("KONET_PORT=%d", c.Server.Port),
		fmt.Sprintf("KONET_JWT_SECRET=%s", c.Auth.JWTSecret),
		fmt.Sprintf("SECRET_KEY_BASE=%s", c.Auth.SecretKeyBase),
		fmt.Sprintf("KONET_ANON_KEY=%s", c.Auth.AnonKey),
		fmt.Sprintf("KONET_SERVICE_KEY=%s", c.Auth.ServiceKey),
		fmt.Sprintf("KONET_STUDIO_PASSWORD=%s", c.Studio.Password),
	}

	if c.Server.AllowedOrigins != "" {
		env = append(env, "KONET_ALLOWED_ORIGINS="+c.Server.AllowedOrigins)
	}

	// Zero values are left out so the server keeps its own defaults, rather than
	// the CLI silently pinning every knob to 0.
	env = appendIfSet(env, "KONET_RATE_LIMIT", c.Limits.MessagesPerSecond)
	env = appendIfSet(env, "KONET_CONN_RATE_LIMIT", c.Limits.ConnectionsPerMinute)
	env = appendIfSet(env, "KONET_RATE_LIMIT_BINARY", c.Limits.BinaryPerSecond)
	env = appendIfSet(env, "KONET_MAX_MESSAGE_BYTES", c.Limits.MaxMessageBytes)
	env = appendIfSet(env, "KONET_HISTORY_TTL", c.History.TTLSeconds)
	env = appendIfSet(env, "KONET_LOGIN_RATE_LIMIT", c.Limits.LoginsPerMinute)
	env = appendIfSet(env, "KONET_FLOOR_MAX_HOLD_MS", c.Limits.FloorMaxHoldMs)
	env = appendIfSet(env, "KONET_TRUSTED_PROXY_HOPS", c.Server.TrustedProxyHops)
	env = appendIfSet(env, "KONET_WEBHOOK_RETRIES", c.Webhooks.Retries)
	env = appendIfSet(env, "KONET_WEBHOOK_CONCURRENCY", c.Webhooks.Concurrency)

	if c.Limits.MultiplexMaxMembers != nil && *c.Limits.MultiplexMaxMembers >= 0 {
		env = append(env, "KONET_MULTIPLEX_MAX_MEMBERS="+strconv.Itoa(*c.Limits.MultiplexMaxMembers))
	}
	if c.Server.TrustProxyHeaders {
		env = append(env, "KONET_TRUST_PROXY_HEADERS=true")
	}
	if c.Server.LogBroadcasts != nil {
		env = append(env, "KONET_LOG_BROADCASTS="+strconv.FormatBool(*c.Server.LogBroadcasts))
	}
	if c.Server.DataVolume != "" {
		env = append(env, "KONET_SECRET_FILE="+SecretFile)
	}

	// History is the exception: 0 is a meaningful value (disabled) and also the
	// server default, so passing it explicitly costs nothing and makes the
	// running container match the file.
	env = append(env, fmt.Sprintf("KONET_HISTORY_LIMIT=%d", c.History.Limit))

	if c.Webhooks.URL != "" {
		env = append(env, "KONET_WEBHOOK_URL="+c.Webhooks.URL)
	}
	if c.Webhooks.Secret != "" {
		env = append(env, "KONET_WEBHOOK_SECRET="+c.Webhooks.Secret)
	}

	return env
}

func appendIfSet(env []string, key string, value int) []string {
	if value <= 0 {
		return env
	}
	return append(env, key+"="+strconv.Itoa(value))
}

// GenerateSecret returns a random hex string of length n (n/2 random bytes).
func GenerateSecret(n int) string {
	b := make([]byte, n/2)
	if _, err := rand.Read(b); err != nil {
		// crypto/rand failing is not something a config file can recover from:
		// every secret this package produces would be predictable.
		panic("konet: cannot read from the system CSPRNG: " + err.Error())
	}
	return hex.EncodeToString(b)
}
