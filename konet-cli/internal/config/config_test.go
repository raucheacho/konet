package config

import (
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
)

func TestDefaultGeneratesSecretKeyBase(t *testing.T) {
	cfg := Default()
	if len(cfg.Auth.SecretKeyBase) != 64 {
		t.Fatalf("expected a 64-char secret_key_base, got %d chars", len(cfg.Auth.SecretKeyBase))
	}
	if cfg.Auth.SecretKeyBase == Default().Auth.SecretKeyBase {
		t.Fatal("expected each Default() call to generate a distinct secret")
	}
}

func TestSaveLoadRoundtrip(t *testing.T) {
	dir := t.TempDir()

	cfg := Default()
	cfg.Auth.JWTSecret = "roundtrip-secret"
	cfg.Studio.Password = "studio-pass"

	if err := Save(cfg, dir); err != nil {
		t.Fatalf("save: %v", err)
	}

	loaded, err := Load(dir)
	if err != nil {
		t.Fatalf("load: %v", err)
	}

	if loaded.Auth.JWTSecret != "roundtrip-secret" {
		t.Errorf("jwt_secret not preserved: %q", loaded.Auth.JWTSecret)
	}
	if loaded.Auth.SecretKeyBase != cfg.Auth.SecretKeyBase {
		t.Error("secret_key_base not preserved across save/load")
	}
	if loaded.Studio.Password != "studio-pass" {
		t.Errorf("studio password not preserved: %q", loaded.Studio.Password)
	}
}

func TestStudioURLUsesServerPort(t *testing.T) {
	cfg := Default()
	if got, want := cfg.StudioURL(), "http://localhost:4000/studio"; got != want {
		t.Errorf("StudioURL() = %q, want %q", got, want)
	}
}

// Every KONET_* variable the server reads must be reachable from the CLI. The
// list is read from the server's runtime.exs rather than written here, so a
// variable added to the server fails this test until ServerEnv passes it.
func TestServerEnvCoversEveryServerVariable(t *testing.T) {
	runtime, err := os.ReadFile(filepath.Join("..", "..", "..", "konet-server", "config", "runtime.exs"))
	if err != nil {
		t.Skipf("server sources not available: %v", err)
	}
	read := map[string]bool{}
	for _, m := range regexp.MustCompile(`"(KONET_[A-Z_]+|SECRET_KEY_BASE)"`).FindAllStringSubmatch(string(runtime), -1) {
		read[m[1]] = true
	}
	if len(read) < 10 {
		t.Fatalf("found only %d variables in runtime.exs: the pattern no longer matches", len(read))
	}

	members := 4
	logBroadcasts := false
	cfg := Default()
	cfg.Server.TrustProxyHeaders = true
	cfg.Server.TrustedProxyHops = 2
	cfg.Server.LogBroadcasts = &logBroadcasts
	cfg.Server.DataVolume = "konet-data"
	cfg.Limits = LimitsConfig{1, 2, 3, 4, 5, 6, &members}
	cfg.History = HistoryConfig{Limit: 6, TTLSeconds: 7}
	cfg.Webhooks = WebhooksConfig{URL: "https://example.test/hook", Secret: "s", Retries: 8, Concurrency: 9}

	passed := map[string]bool{}
	for _, kv := range cfg.ServerEnv() {
		passed[strings.SplitN(kv, "=", 2)[0]] = true
	}
	for name := range read {
		if !passed[name] {
			t.Errorf("the server reads %s but konet.config.toml cannot set it", name)
		}
	}
}

func TestMultiplexCeilingZeroIsPassedThrough(t *testing.T) {
	cfg := Default()
	if hasEnv(cfg.ServerEnv(), "KONET_MULTIPLEX_MAX_MEMBERS") {
		t.Fatal("unset should leave the server default alone")
	}
	zero := 0
	cfg.Limits.MultiplexMaxMembers = &zero
	if !hasEnv(cfg.ServerEnv(), "KONET_MULTIPLEX_MAX_MEMBERS=0") {
		t.Fatal("0 means no ceiling to the server and must be passed")
	}
}

func hasEnv(env []string, prefix string) bool {
	for _, kv := range env {
		if strings.HasPrefix(kv, prefix) {
			return true
		}
	}
	return false
}
