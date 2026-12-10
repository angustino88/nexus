package cmd

import (
	"fmt"
	"github.com/spf13/cobra"
)

var removeCmd = &cobra.Command{
	Use: "remove", Short: "Remove a backup (unsupported for pgBackRest)", RunE: func(_ *cobra.Command, _ []string) error {
		return fmt.Errorf("individual backup removal is not supported; use 'prune' to run pgBackRest expire")
	},
}
