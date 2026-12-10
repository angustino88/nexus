package cmd

import (
	"pg-nexus-cli/internal/config"
	"fmt"
	"github.com/spf13/cobra"
)

var restoreSet string

var restoreCmd = &cobra.Command{
	Use: "restore [backup-set]", Short: "Restore a pgBackRest backup set",
	Long: "Performs an offline physical pgBackRest restore into the configured development PostgreSQL target.",
	Args: cobra.MaximumNArgs(1),
	RunE: func(_ *cobra.Command, args []string) error {
		backupSet := restoreSet
		if len(args) == 1 {
			if backupSet != "" {
				return fmt.Errorf("specify the backup set either as an argument or with --set, not both")
			}
			backupSet = args[0]
		}
		cfg, err := config.Load()
		if err != nil {
			return fmt.Errorf("config: %w", err)
		}
		return restoreDevPGBackRest(cfg, backupSet)
	},
}

func init() {
	restoreCmd.Flags().StringVar(&restoreSet, "set", "", "pgBackRest backup set to restore; defaults to the latest backup")
}
