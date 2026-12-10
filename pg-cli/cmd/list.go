package cmd

import (
	"pg-nexus-cli/internal/config"
	"fmt"
	"github.com/spf13/cobra"
	"os"
)

var listCmd = &cobra.Command{
	Use:   "list",
	Short: "List pgBackRest backup sets",
	Long:  "Runs pgBackRest info on the configured remote target.",
	RunE:  runList,
}

func init() {
}

func runList(_ *cobra.Command, _ []string) error {
	cfg, err := config.Load()
	if err != nil {
		return fmt.Errorf("config: %w", err)
	}

	if err := requirePGBackRestConfig(cfg); err != nil {
		return err
	}
	sshClient, err := newPGBackRestClient(cfg)
	if err != nil {
		return fmt.Errorf("ssh: %w", err)
	}
	defer sshClient.Close()

	args := append(pgBackRestArgs(cfg), "info")
	out, err := runPGBackRestOutput(sshClient, cfg, args...)
	if err != nil {
		return fmt.Errorf("pgBackRest info: %w", err)
	}
	reportPrint(out)
	return nil
}

func sortNewestFirst(entries []os.FileInfo) {
	for i := 0; i < len(entries)-1; i++ {
		for j := i + 1; j < len(entries); j++ {
			if entries[j].ModTime().After(entries[i].ModTime()) {
				entries[i], entries[j] = entries[j], entries[i]
			}
		}
	}
}

func filterEntries(entries []os.FileInfo, keep func(os.FileInfo) bool) []os.FileInfo {
	out := entries[:0]
	for _, e := range entries {
		if keep(e) {
			out = append(out, e)
		}
	}
	return out
}
