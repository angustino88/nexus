package config

import (
	"os"
	"path/filepath"

	"github.com/joho/godotenv"
)

// Config holds all connection and path settings for the CLI.
type Config struct {
	// Remote SSH host used to run pgBackRest and PostgreSQL commands.
	Host     string
	Port     string
	User     string
	Password string
	RunAs    string

	// Development PostgreSQL target.
	DevPGRole          string
	DevPGPassword      string
	DevPGDataDir       string
	DevPGBinDir        string
	DevPGContainer     string
	PrimaryPGContainer string

	// pgBackRest repository used by the development restore container
	PGBRStanza       string
	PGBRRepoHost     string
	PGBRRepoHostUser string
	PGBRRepoPath     string
	PGBRRepoHostPort string
}

// Load reads the CLI .env file from the current directory or repository root,
// then falls back to actual environment variables.
// Any env var takes precedence over the .env file values.
func Load() (*Config, error) {
	// Support both `cd pg-cli && ./pg-nexus-cli` and `./pg-cli/pg-nexus-cli`.
	// godotenv.Load does not overwrite variables already supplied by the shell.
	_ = godotenv.Load(".env", filepath.Join("pg-cli", ".env"))

	cfg := &Config{
		Host:     getEnv("DEV_PG_SSH_HOST", ""),
		Port:     getEnv("DEV_PG_SSH_PORT", "22"),
		User:     getEnv("DEV_PG_SSH_USER", ""),
		Password: getEnv("DEV_PG_SSH_PASSWORD", ""),
		RunAs:    getEnv("DEV_PG_RUN_AS_USER", "postgres"),

		DevPGRole:          getEnv("DEV_PG_ROLE", "postgres"),
		DevPGPassword:      getEnv("DEV_PG_ROLE_PASSWORD", ""),
		DevPGDataDir:       getEnv("DEV_PG_DATA_DIR", "/var/lib/postgresql/18/docker"),
		DevPGBinDir:        getEnv("DEV_PG_BIN_DIR", "/usr/lib/postgresql/18/bin"),
		DevPGContainer:     getEnv("DEV_PG_CONTAINER_NAME", ""),
		PrimaryPGContainer: getEnv("PG_PRIMARY_CONTAINER_NAME", ""),

		PGBRStanza:       getEnv("PGBACKREST_STANZA", "main"),
		PGBRRepoHost:     getEnv("PGBACKREST_REPO1_HOST", ""),
		PGBRRepoHostUser: getEnv("PGBACKREST_REPO1_HOST_USER", ""),
		PGBRRepoPath:     getEnv("PGBACKREST_REPO1_PATH", ""),
		PGBRRepoHostPort: getEnv("PGBACKREST_REPO1_HOST_PORT", "22"),
	}

	return cfg, nil
}

func getEnv(key, defaultVal string) string {
	if val := os.Getenv(key); val != "" {
		return val
	}
	return defaultVal
}
