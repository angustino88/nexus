package cmd

import (
	"pg-nexus-cli/internal/config"
	"fmt"
	"github.com/spf13/cobra"
)

var checkCmd = &cobra.Command{Use: "check", Short: "Validate the pgBackRest repository and archive", RunE: runCheck}

func runCheck(_ *cobra.Command, _ []string) error {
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
	reportPrintf("Checking pgBackRest stanza %q ...\n", cfg.PGBRStanza)
	if err := runPGBackRest(client, cfg, append(pgBackRestArgs(cfg), "check")...); err != nil {
		return fmt.Errorf("pgBackRest check: %w", err)
	}
	reportPrintf("pgBackRest check passed.\n")
	return nil
}
