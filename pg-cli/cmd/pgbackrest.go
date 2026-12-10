package cmd

import (
	"bytes"
	"fmt"
	"io"
	"strings"

	"golang.org/x/crypto/ssh"
	"pg-nexus-cli/internal/config"
	"pg-nexus-cli/internal/sshutil"
)

func newPGBackRestClient(cfg *config.Config) (*ssh.Client, error) {
	if cfg.Host == "" || cfg.User == "" {
		return nil, fmt.Errorf("DEV_PG_SSH_HOST and DEV_PG_SSH_USER are required")
	}
	if cfg.Password == "" {
		return nil, fmt.Errorf("DEV_PG_SSH_PASSWORD is required")
	}
	return sshutil.NewSSHClient(cfg)
}

func pgBackRestArgs(cfg *config.Config) []string {
	args := []string{"--stanza=" + cfg.PGBRStanza}
	if cfg.PGBRRepoHost != "" {
		args = append(args,
			"--repo1-host="+cfg.PGBRRepoHost,
			"--repo1-host-user="+cfg.PGBRRepoHostUser,
			"--repo1-path="+cfg.PGBRRepoPath,
			"--repo1-host-port="+cfg.PGBRRepoHostPort,
		)
	}
	return args
}

func runPGBackRest(client *ssh.Client, cfg *config.Config, args ...string) error {
	return runPGCommand(client, cfg, "pgbackrest", args...)
}

func runPGCommand(client *ssh.Client, cfg *config.Config, name string, args ...string) error {
	if cfg.DevPGContainer == "" {
		return runRemoteCommand(client, cfg.RunAs, cfg.DevPGBinDir, name, args...)
	}
	parts := append([]string{"docker", "exec", "--user", "postgres", cfg.DevPGContainer, name}, args...)
	return runRemoteProcess(client, parts...)
}

func runPGOutput(client *ssh.Client, cfg *config.Config, name string, args ...string) (string, error) {
	if cfg.DevPGContainer == "" {
		return remoteOutput(client, cfg.RunAs, cfg.DevPGBinDir, name, args...)
	}
	parts := append([]string{"docker", "exec", "--user", "postgres", cfg.DevPGContainer, name}, args...)
	return remoteOutput(client, "", "", parts[0], parts[1:]...)
}

func runPGStream(client *ssh.Client, cfg *config.Config, writer io.Writer, name string, args ...string) error {
	var parts []string
	if cfg.DevPGContainer == "" {
		parts = append([]string{"sudo", "-n", "-u", cfg.RunAs, "--", "env", "PATH=" + cfg.DevPGBinDir + ":/usr/bin:/bin", name}, args...)
	} else {
		parts = append([]string{"docker", "exec", "--user", "postgres", cfg.DevPGContainer, name}, args...)
	}
	session, err := client.NewSession()
	if err != nil {
		return fmt.Errorf("open remote session: %w", err)
	}
	defer session.Close()
	session.Stdout = writer
	session.Stderr = reportErrorWriter()
	quoted := make([]string, len(parts))
	for i, part := range parts {
		quoted[i] = shellQuote(part)
	}
	if err := session.Run(strings.Join(quoted, " ")); err != nil {
		return fmt.Errorf("%s: %w", name, err)
	}
	return nil
}

func runDevOutput(client *ssh.Client, cfg *config.Config, name string, args ...string) (string, error) {
	if cfg.DevPGContainer == "" {
		return remoteQuietOutput(client, cfg.RunAs, cfg.DevPGBinDir, name, args...)
	}
	parts := append([]string{"docker", "exec", "--user", "postgres", cfg.DevPGContainer, name}, args...)
	return remoteQuietOutput(client, "", "", parts[0], parts[1:]...)
}

func runPGBackRestOutput(client *ssh.Client, cfg *config.Config, args ...string) (string, error) {
	if cfg.DevPGContainer == "" {
		return remoteOutput(client, cfg.RunAs, cfg.DevPGBinDir, "pgbackrest", args...)
	}
	parts := append([]string{"docker", "exec", "--user", "postgres", cfg.DevPGContainer, "pgbackrest"}, args...)
	return remoteOutput(client, "", "", parts[0], parts[1:]...)
}

func remoteOutput(client *ssh.Client, runAs, binDir, name string, args ...string) (string, error) {
	session, err := client.NewSession()
	if err != nil {
		return "", fmt.Errorf("open remote session: %w", err)
	}
	defer session.Close()
	var stdout bytes.Buffer
	session.Stdout = &stdout
	session.Stderr = reportErrorWriter()
	parts := []string{name}
	if runAs != "" {
		parts = append([]string{"sudo", "-n", "-u", runAs, "--", "env", "PATH=" + binDir + ":/usr/bin:/bin"}, parts...)
	}
	parts = append(parts, args...)
	quoted := make([]string, len(parts))
	for i, part := range parts {
		quoted[i] = shellQuote(part)
	}
	if err := session.Run(strings.Join(quoted, " ")); err != nil {
		return "", fmt.Errorf("%s: %w", name, err)
	}
	return stdout.String(), nil
}

func remoteQuietOutput(client *ssh.Client, runAs, binDir, name string, args ...string) (string, error) {
	session, err := client.NewSession()
	if err != nil {
		return "", fmt.Errorf("open remote session: %w", err)
	}
	defer session.Close()
	var output bytes.Buffer
	session.Stdout = &output
	session.Stderr = &output
	parts := []string{name}
	if runAs != "" {
		parts = append([]string{"sudo", "-n", "-u", runAs, "--", "env", "PATH=" + binDir + ":/usr/bin:/bin"}, parts...)
	}
	parts = append(parts, args...)
	quoted := make([]string, len(parts))
	for i, part := range parts {
		quoted[i] = shellQuote(part)
	}
	if err := session.Run(strings.Join(quoted, " ")); err != nil {
		return output.String(), fmt.Errorf("%s: %w", name, err)
	}
	return output.String(), nil
}

func requirePGBackRestConfig(cfg *config.Config) error {
	if cfg.PGBRStanza == "" {
		return fmt.Errorf("PGBACKREST_STANZA is required")
	}
	if cfg.DevPGContainer == "" && cfg.DevPGBinDir == "" {
		return fmt.Errorf("DEV_PG_BIN_DIR is required for native mode")
	}
	return nil
}
