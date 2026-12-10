package cmd

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"github.com/spf13/cobra"
	"golang.org/x/crypto/ssh"
	"pg-nexus-cli/internal/config"
)

var (
	downloadDatabase string
	downloadOutput   string
	downloadForce    bool
)

var downloadCmd = &cobra.Command{
	Use:   "download",
	Short: "Download a PostgreSQL database as a tar archive",
	Long: `Runs pg_dump on the configured PostgreSQL host and streams a logical
tar archive to the local machine. This is separate from the physical
pgBackRest backup workflow and does not include cluster-wide objects.`,
	RunE: runDownload,
}

func runDownload(_ *cobra.Command, _ []string) error {
	database := strings.TrimSpace(downloadDatabase)
	if database == "" {
		return fmt.Errorf("--database is required")
	}

	cfg, err := config.Load()
	if err != nil {
		return fmt.Errorf("config: %w", err)
	}
	output := strings.TrimSpace(downloadOutput)
	if output == "" {
		exportDir := strings.TrimSpace(os.Getenv("PG_EXPORT_DIR"))
		if exportDir == "" {
			exportDir = "exports"
		}
		output = filepath.Join(exportDir, database+".tar")
	}
	output, err = filepath.Abs(output)
	if err != nil {
		return fmt.Errorf("resolve output path: %w", err)
	}
	if err := os.MkdirAll(filepath.Dir(output), 0o755); err != nil {
		if os.IsPermission(err) {
			return fmt.Errorf("create output directory %q: permission denied; choose a writable path with --output or PG_EXPORT_DIR", filepath.Dir(output))
		}
		return fmt.Errorf("create output directory: %w", err)
	}
	if !downloadForce {
		if _, err := os.Stat(output); err == nil {
			return fmt.Errorf("create output archive %q: file exists (use --force to replace it)", output)
		} else if !os.IsNotExist(err) {
			return fmt.Errorf("check output archive %q: %w", output, err)
		}
	}
	archive, err := os.CreateTemp(filepath.Dir(output), ".pg-nexus-download-*.tar")
	if err != nil {
		return fmt.Errorf("create temporary output archive in %q: %w", filepath.Dir(output), err)
	}
	temporaryOutput := archive.Name()
	removeArchive := true
	defer func() {
		_ = archive.Close()
		if removeArchive {
			_ = os.Remove(temporaryOutput)
		}
	}()

	if err := validateDevPGConfig(cfg); err != nil {
		return err
	}
	if strings.TrimSpace(cfg.PrimaryPGContainer) == "" {
		return fmt.Errorf("PG_PRIMARY_CONTAINER_NAME is required for download; it must name the production primary container")
	}
	client, err := newPGBackRestClient(cfg)
	if err != nil {
		return fmt.Errorf("connect to PostgreSQL host: %w", err)
	}
	defer client.Close()
	primaryContainer, err := discoverPrimaryContainer(client, cfg)
	if err != nil {
		return err
	}
	primaryCfg := *cfg
	primaryCfg.DevPGContainer = primaryContainer

	reportPrintf("Downloading database %q from the primary to %s ...\n", database, output)
	if err := runPGStream(client, &primaryCfg, archive, "pg_dump", "--format=tar", "--dbname="+database); err != nil {
		return fmt.Errorf("download database: %w", err)
	}
	if err := archive.Close(); err != nil {
		return fmt.Errorf("close output archive: %w", err)
	}
	if !downloadForce {
		if _, err := os.Stat(output); err == nil {
			return fmt.Errorf("create output archive %q: file exists (use --force to replace it)", output)
		} else if !os.IsNotExist(err) {
			return fmt.Errorf("check output archive %q: %w", output, err)
		}
	}
	if downloadForce {
		if err := os.Remove(output); err != nil && !os.IsNotExist(err) {
			return fmt.Errorf("replace output archive %q: %w", output, err)
		}
	}
	if err := os.Rename(temporaryOutput, output); err != nil {
		return fmt.Errorf("create output archive %q: %w", output, err)
	}
	removeArchive = false
	reportPrintf("Database archive created: %s\n", output)
	return nil
}

func discoverPrimaryContainer(client *ssh.Client, cfg *config.Config) (string, error) {
	candidates := []string{cfg.PrimaryPGContainer}
	replicaContainer := strings.TrimSpace(os.Getenv("PG_REPLICA_CONTAINER_NAME"))
	if replicaContainer != "" && replicaContainer != cfg.PrimaryPGContainer {
		candidates = append(candidates, replicaContainer)
	}
	check := `import json,urllib.request; print(json.load(urllib.request.urlopen("http://127.0.0.1:8008/patroni",timeout=2)).get("role", ""))`
	for _, container := range candidates {
		output, err := remoteOutput(client, "", "", "docker", "exec", "--user", "postgres", container, "python3", "-c", check)
		if err == nil && strings.TrimSpace(output) == "primary" {
			return container, nil
		}
	}
	return "", fmt.Errorf("could not find a reachable production primary; checked PG_PRIMARY_CONTAINER_NAME and PG_REPLICA_CONTAINER_NAME")
}

func init() {
	downloadCmd.Flags().StringVar(&downloadDatabase, "database", "", "database to export")
	downloadCmd.Flags().StringVarP(&downloadOutput, "output", "o", "", "local tar archive path; defaults to ./exports/<database>.tar")
	downloadCmd.Flags().BoolVar(&downloadForce, "force", false, "replace an existing output archive")
}
