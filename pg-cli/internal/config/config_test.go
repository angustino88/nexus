package config

import "testing"

func TestLoadReadsSSHSettings(t *testing.T) {
	t.Chdir(t.TempDir()) // no .env file here
	t.Setenv("DEV_PG_SSH_HOST", "db.example.test")
	t.Setenv("DEV_PG_SSH_PORT", "2222")
	t.Setenv("DEV_PG_SSH_USER", "deploy")
	t.Setenv("DEV_PG_SSH_PASSWORD", "secret")
	t.Setenv("DEV_PG_RUN_AS_USER", "")

	cfg, err := Load()
	if err != nil {
		t.Fatal(err)
	}
	if cfg.Host != "db.example.test" || cfg.Port != "2222" || cfg.User != "deploy" || cfg.Password != "secret" {
		t.Errorf("SSH settings not loaded: host=%q port=%q user=%q", cfg.Host, cfg.Port, cfg.User)
	}
	if cfg.RunAs != "postgres" {
		t.Errorf("RunAs = %q, want the default postgres", cfg.RunAs)
	}
}
