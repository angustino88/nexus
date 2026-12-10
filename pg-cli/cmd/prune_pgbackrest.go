package cmd

import (
	"pg-nexus-cli/internal/config"
	"fmt"
	"github.com/spf13/cobra"
)

var pruneDryRun bool

var pruneCmd = &cobra.Command{Use: "prune", Short: "Expire old pgBackRest backups", RunE: runPrune}

func init() {
	pruneCmd.Flags().BoolVar(&pruneDryRun, "dry-run", false, "show expiration decisions without deleting")
}

func runPrune(_ *cobra.Command, _ []string) error {
	cfg, err := config.Load()
	if err != nil {
		return fmt.Errorf("config: %w", err)
	}
	if err := requirePGBackRestConfig(cfg); err != nil {
		return err
	}
	client, err := newPGBackRestClient(cfg)
	if err != nil {
		return fmt.Errorf("connect to pgBackRest target: %w", err)
	}
	defer client.Close()
	args := pgBackRestArgs(cfg)
	if pruneDryRun {
		args = append(args, "--dry-run")
	}
	args = append(args, "expire")
	if err := runPGBackRest(client, cfg, args...); err != nil {
		return fmt.Errorf("pgBackRest expire: %w", err)
	}
	return nil
}
