package cmd

import (
	"encoding/json"
	"fmt"
	"strings"

	"github.com/spf13/cobra"
	"golang.org/x/crypto/ssh"
	"pg-nexus-cli/internal/config"
)

var backupType string

var backupCmd = &cobra.Command{
	Use: "backup", Short: "Create a pgBackRest backup",
	Long: "Runs pgBackRest on the configured remote PostgreSQL target.", RunE: runBackup,
}

func runBackup(_ *cobra.Command, _ []string) error {
	cfg, err := config.Load()
	if err != nil {
		return fmt.Errorf("config: %w", err)
	}

	if err := requirePGBackRestConfig(cfg); err != nil {
		return err
	}
	if backupType != "full" && backupType != "diff" && backupType != "incr" {
		return fmt.Errorf("invalid --type %q; use full, diff, or incr", backupType)
	}
	sshClient, err := newPGBackRestClient(cfg)
	if err != nil {
		return fmt.Errorf("connect to pgBackRest target: %w", err)
	}
	defer sshClient.Close()
	reportPrintf("Creating %s pgBackRest backup for stanza %q ...\n", backupType, cfg.PGBRStanza)
	args := append(pgBackRestArgs(cfg), "--type="+backupType, "backup")
	if err := runPGBackRest(sshClient, cfg, args...); err != nil {
		return fmt.Errorf("pgBackRest backup: %w", err)
	}
	if err := reportLatestBackup(sshClient, cfg); err != nil {
		return fmt.Errorf("read completed backup: %w", err)
	}
	return nil
}

type backupInfo struct {
	Name string `json:"name"`
	Repo []struct {
		Status struct {
			Code int `json:"code"`
		} `json:"status"`
	} `json:"repo"`
	Backup []struct {
		Label string `json:"label"`
	} `json:"backup"`
}

func reportLatestBackup(client *ssh.Client, cfg *config.Config) error {
	args := append(pgBackRestArgs(cfg), "info", "--output=json")
	out, err := runPGBackRestOutput(client, cfg, args...)
	if err != nil {
		return err
	}
	var stanzas []backupInfo
	if err := json.Unmarshal([]byte(out), &stanzas); err != nil {
		return fmt.Errorf("parse pgBackRest info: %w", err)
	}
	if len(stanzas) == 0 || len(stanzas[0].Backup) == 0 {
		return fmt.Errorf("stanza %q has no backup sets", cfg.PGBRStanza)
	}
	latest := stanzas[0].Backup[len(stanzas[0].Backup)-1].Label
	repository := strings.TrimRight(cfg.PGBRRepoPath, "/")
	if repository == "" {
		repository = "<configured repository>"
	}
	reportPrintf("Backup complete.\n")
	reportPrintf("Stanza: %s\n", cfg.PGBRStanza)
	reportPrintf("Backup set: %s\n", latest)
	reportPrintf("Repository: %s:%s\n", cfg.PGBRRepoHost, repository)
	reportPrintf("Backup location: %s/%s/backup/%s\n", repository, cfg.PGBRStanza, latest)
	return nil
}

func init() {
	backupCmd.Flags().StringVar(&backupType, "type", "incr", "backup type: full, diff, or incr")
}
