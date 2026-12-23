package cmd

import (
	"fmt"
	"github.com/spf13/cobra"
	"pg-nexus-cli/internal/config"
)

var statusCmd = &cobra.Command{Use: "status", Short: "Show pgBackRest repository status", RunE: runStatus}

func runStatus(_ *cobra.Command, _ []string) error {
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
	out, err := runPGBackRestOutput(client, cfg, append(pgBackRestArgs(cfg), "info")...)
	if err != nil {
		return fmt.Errorf("pgBackRest status: %w", err)
	}
	reportPrint(out)
	return nil
}
