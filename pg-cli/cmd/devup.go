package cmd

import (
	"fmt"
	"os"
	"strings"
	"time"

	"github.com/spf13/cobra"
	"golang.org/x/crypto/ssh"
	"pg-nexus-cli/internal/config"
	"pg-nexus-cli/internal/sshutil"
)

var (
	devUpSet      string
	devUpDatabase string
)

var devUpCmd = &cobra.Command{
	Use:   "dev-up [backup-set]",
	Short: "Clone a full PostgreSQL instance or one database into development",
	Long: `Restores a physical pgBackRest backup into the configured Linux
	development PostgreSQL data directory over SSH. When --database is supplied,
	the backup is restored into a temporary PostgreSQL instance, the selected
	database is copied into the running development database, and the temporary
	instance is removed. The target must not be a Patroni production member.

	Configure DEV_PG_SSH_HOST, DEV_PG_SSH_PORT, DEV_PG_SSH_USER, DEV_PG_SSH_PASSWORD, and DEV_PG_DATA_DIR in .env. pgBackRest and pg_ctl must be
installed on the remote Linux restore host. The CLI machine needs only network
access to that host.

Examples:
	pg-nexus-cli dev-up                         # restore the latest backup
	pg-nexus-cli dev-up --set 20260827-180638F  # restore a specific backup set
	pg-nexus-cli dev-up 20260827-180638F        # positional form
	pg-nexus-cli dev-up --set 20260827-180638F --database appdb`,
	Args: cobra.MaximumNArgs(1),
	RunE: runDevUp,
}

func runDevUp(_ *cobra.Command, args []string) error {
	cfg, err := config.Load()
	if err != nil {
		return fmt.Errorf("config: %w", err)
	}
	backupSet := devUpSet
	if len(args) == 1 {
		if backupSet != "" {
			return fmt.Errorf("specify the backup set either as an argument or with --set, not both")
		}
		backupSet = args[0]
	}
	if devUpDatabase != "" {
		return cloneDevDatabase(cfg, backupSet, devUpDatabase)
	}
	return restoreDevPGBackRest(cfg, backupSet)
}

func cloneDevDatabase(cfg *config.Config, backupSet, sourceDatabase string) error {
	if strings.TrimSpace(cfg.DevPGDataDir) == "" {
		return fmt.Errorf("DEV_PG_DATA_DIR is required with database clone mode")
	}
	if strings.TrimSpace(sourceDatabase) == "" {
		return fmt.Errorf("--database must not be empty")
	}
	destinationDatabase := databaseEnv("DEV_PG_DATABASE", sourceDatabase)
	if err := validateDevPGConfig(cfg); err != nil {
		return err
	}
	if cfg.DevPGContainer == "" && strings.HasPrefix(cfg.DevPGDataDir, "/var/lib/postgresql/") {
		return fmt.Errorf("DEV_PG_CONTAINER_NAME is required when DEV_PG_DATA_DIR=%q is a container path", cfg.DevPGDataDir)
	}

	sshClient, err := sshutil.NewSSHClient(cfg)
	if err != nil {
		return fmt.Errorf("connect to Linux restore host: %w", err)
	}
	defer sshClient.Close()

	temporaryDataDir := "/tmp/pg-nexus-database-clone"
	temporaryArchive := temporaryDataDir + ".dump"
	temporaryPort := "55432"
	temporaryServerRunning := false
	cleanup := func() {
		if temporaryServerRunning {
			_ = runDevCommand(sshClient, cfg, "pg_ctl", "-D", temporaryDataDir, "stop", "-m", "immediate", "-w")
		}
		_ = removeDevPath(sshClient, cfg, temporaryDataDir)
		_ = removeDevPath(sshClient, cfg, temporaryArchive)
	}
	defer cleanup()
	if err := waitForDevPostgreSQL(sshClient, cfg); err != nil {
		return fmt.Errorf("wait for development PostgreSQL: %w", err)
	}
	if err := ensureDevDatabase(sshClient, cfg, destinationDatabase); err != nil {
		return fmt.Errorf("create development database: %w", err)
	}
	if err := removeDevPath(sshClient, cfg, temporaryDataDir); err != nil {
		return fmt.Errorf("remove previous temporary database clone: %w", err)
	}

	infoArgs := append([]string{}, pgBackRestArgs(cfg)...)
	if backupSet != "" {
		infoArgs = append(infoArgs, "--set="+backupSet)
	}
	infoArgs = append(infoArgs, "info")
	if err := runDevCommand(sshClient, cfg, "pgbackrest", infoArgs...); err != nil {
		return fmt.Errorf("check pgBackRest backup set %q: %w", backupSet, err)
	}

	restoreArgs := append(pgBackRestArgs(cfg), "--pg1-path="+temporaryDataDir)
	if backupSet != "" {
		restoreArgs = append(restoreArgs, "--set="+backupSet)
	}
	restoreArgs = append(restoreArgs, "restore")
	reportPrintf("Restoring backup into temporary PostgreSQL for database %q ...\n", sourceDatabase)
	if err := runDevCommand(sshClient, cfg, "pgbackrest", restoreArgs...); err != nil {
		return fmt.Errorf("restore temporary PostgreSQL: %w", err)
	}
	if err := verifyTemporaryDataDir(sshClient, cfg, temporaryDataDir); err != nil {
		return fmt.Errorf("temporary PostgreSQL restore did not produce a valid data directory: %w", err)
	}
	if err := runDevCommand(sshClient, cfg, "pg_ctl", "-D", temporaryDataDir, "-o", "-p "+temporaryPort, "start", "-W"); err != nil {
		return fmt.Errorf("start temporary PostgreSQL: %w%s", err, temporaryPostgreSQLLog(sshClient, cfg, temporaryDataDir))
	}
	temporaryServerRunning = true
	if err := waitForPostgreSQLWritable(sshClient, cfg, temporaryPort); err != nil {
		return fmt.Errorf("wait for temporary PostgreSQL recovery: %w%s", err, temporaryPostgreSQLLog(sshClient, cfg, temporaryDataDir))
	}

	reportPrintf("Copying database %q into development database %q ...\n", sourceDatabase, destinationDatabase)
	dumpArgs := []string{
		"--format=custom",
		"--compress=zstd:3",
		"--file=" + temporaryArchive,
		"--dbname=" + sourceDatabase,
		"--port=" + temporaryPort,
	}
	if err := runDevCommand(sshClient, cfg, "pg_dump", dumpArgs...); err != nil {
		return fmt.Errorf("dump database from temporary PostgreSQL: %w", err)
	}
	if err := runDevCommand(sshClient, cfg, "pg_ctl", "-D", temporaryDataDir, "stop", "-m", "fast", "-w"); err != nil {
		return fmt.Errorf("stop temporary PostgreSQL: %w", err)
	}
	temporaryServerRunning = false

	restoreDatabaseArgs := []string{
		"--dbname=" + destinationDatabase,
		"--clean",
		"--if-exists",
		"--no-owner",
		"--exit-on-error",
		temporaryArchive,
	}
	if err := runDevCommand(sshClient, cfg, "pg_restore", restoreDatabaseArgs...); err != nil {
		return fmt.Errorf("restore database into development PostgreSQL: %w", err)
	}
	reportPrintf("Database %q restored into development database %q.\n", sourceDatabase, destinationDatabase)
	return nil
}

func databaseEnv(name, fallback string) string {
	if value := strings.TrimSpace(os.Getenv(name)); value != "" {
		return value
	}
	return fallback
}

func removeDevPath(client *ssh.Client, cfg *config.Config, path string) error {
	if cfg.DevPGContainer != "" {
		return runRemoteProcess(client, "docker", "exec", "--user", "postgres", cfg.DevPGContainer, "rm", "-rf", path)
	}
	return runRemoteCommand(client, cfg.DevPGSSHRunAs, cfg.DevPGBinDir, "rm", "-rf", path)
}

func temporaryPostgreSQLLog(client *ssh.Client, cfg *config.Config, dataDir string) string {
	output, err := runDevOutput(client, cfg, "sh", "-c", "find "+shellQuote(dataDir)+"/log -type f -name '*.log' -exec cat {} + 2>/dev/null")
	if err != nil || strings.TrimSpace(output) == "" {
		return ""
	}
	return "\nTemporary PostgreSQL log:\n" + output
}

func waitForDevPostgreSQL(client *ssh.Client, cfg *config.Config) error {
	return waitForPostgreSQLWritable(client, cfg, "")
}

func waitForPostgreSQLWritable(client *ssh.Client, cfg *config.Config, port string) error {
	const attempts = 180
	for attempt := 0; attempt < attempts; attempt++ {
		readyArgs := []string{"-d", "postgres"}
		if port != "" {
			readyArgs = append(readyArgs, "-p", port)
		}
		if _, err := runDevOutput(client, cfg, "pg_isready", readyArgs...); err == nil {
			queryArgs := []string{"-d", "postgres", "-tAc", "SELECT NOT pg_is_in_recovery();"}
			if port != "" {
				queryArgs = append([]string{"-p", port}, queryArgs...)
			}
			output, queryErr := runPGOutput(client, cfg, "psql", queryArgs...)
			if queryErr == nil && strings.TrimSpace(output) == "t" {
				return nil
			}
		}
		time.Sleep(time.Second)
	}
	return fmt.Errorf("PostgreSQL did not become writable within %s", attempts*time.Second)
}

func ensureDevDatabase(client *ssh.Client, cfg *config.Config, database string) error {
	databaseLiteral := strings.ReplaceAll(database, "'", "''")
	query := "SELECT 1 FROM pg_database WHERE datname = '" + databaseLiteral + "';"
	output, err := runPGOutput(client, cfg, "psql", "-d", "postgres", "-tAc", query)
	if err != nil {
		return fmt.Errorf("check database: %w", err)
	}
	if strings.TrimSpace(output) == "1" {
		return nil
	}
	databaseIdentifier := strings.ReplaceAll(database, `"`, `""`)
	return runDevCommand(client, cfg, "psql", "-d", "postgres", "-v", "ON_ERROR_STOP=1", "-c", `CREATE DATABASE "`+databaseIdentifier+`";`)
}

func verifyTemporaryDataDir(client *ssh.Client, cfg *config.Config, dataDir string) error {
	command := "test -f " + shellQuote(dataDir+"/PG_VERSION") + " && printf ready"
	output, err := runDevOutput(client, cfg, "sh", "-c", command)
	if err != nil || strings.TrimSpace(output) != "ready" {
		return fmt.Errorf("PG_VERSION is missing under %s", dataDir)
	}
	return nil
}

func validateDevPGConfig(cfg *config.Config) error {
	if cfg.DevPGSSHHost == "" || cfg.DevPGSSHUser == "" {
		return fmt.Errorf("DEV_PG_SSH_HOST and DEV_PG_SSH_USER are required")
	}
	if cfg.DevPGSSHPassword == "" {
		return fmt.Errorf("DEV_PG_SSH_PASSWORD is required")
	}
	if cfg.DevPGSSHRunAs == "" {
		return fmt.Errorf("DEV_PG_RUN_AS_USER must not be empty")
	}
	if cfg.DevPGContainer == "" && cfg.DevPGBinDir == "" {
		return fmt.Errorf("DEV_PG_BIN_DIR must not be empty")
	}
	return nil
}

func restoreDevPGBackRest(cfg *config.Config, backupSet string) error {
	if cfg.DevPGDataDir == "" {
		return fmt.Errorf("DEV_PG_DATA_DIR is required")
	}
	if err := validateDevPGConfig(cfg); err != nil {
		return err
	}
	if cfg.DevPGContainer == "" && strings.HasPrefix(cfg.DevPGDataDir, "/var/lib/postgresql/") {
		return fmt.Errorf("DEV_PG_CONTAINER_NAME is required when DEV_PG_DATA_DIR=%q is a container path", cfg.DevPGDataDir)
	}
	if cfg.DevPGContainer != "" && isProtectedContainer(cfg.DevPGContainer) {
		return fmt.Errorf("DEV_PG_CONTAINER_NAME %q looks like a Patroni or HA member; configure a dedicated development container", cfg.DevPGContainer)
	}

	sshClient, err := sshutil.NewSSHClient(cfg)
	if err != nil {
		return fmt.Errorf("connect to Linux restore host: %w", err)
	}
	defer sshClient.Close()

	pgBackRestArgs := []string{
		"--stanza=" + cfg.PGBRStanza,
	}
	if cfg.PGBRRepoHost != "" {
		pgBackRestArgs = append(pgBackRestArgs,
			"--repo1-host="+cfg.PGBRRepoHost,
			"--repo1-host-user="+cfg.PGBRRepoHostUser,
			"--repo1-path="+cfg.PGBRRepoPath,
			"--repo1-host-port="+cfg.PGBRRepoHostPort,
		)
	}
	infoArgs := append([]string{}, pgBackRestArgs...)
	if backupSet != "" {
		infoArgs = append(infoArgs, "--set="+backupSet)
	}
	infoArgs = append(infoArgs, "info")
	if err := runDevCommand(sshClient, cfg, "pgbackrest", infoArgs...); err != nil {
		return fmt.Errorf("check pgBackRest repository: %w", err)
	}

	reportPrintf("Stopping PostgreSQL on %s ...\n", cfg.DevPGSSHHost)
	if err := stopDevPostgreSQL(sshClient, cfg); err != nil {
		return fmt.Errorf("stop dev PostgreSQL: %w", err)
	}

	restoreArgs := append(append([]string{}, pgBackRestArgs...), "--pg1-path="+cfg.DevPGDataDir, "--delta")
	if backupSet != "" {
		restoreArgs = append(restoreArgs, "--set="+backupSet)
	}
	restoreArgs = append(restoreArgs, "restore")
	reportPrintf("Restoring pgBackRest backup into %s ...\n", cfg.DevPGDataDir)
	if err := runDevCommand(sshClient, cfg, "pgbackrest", restoreArgs...); err != nil {
		return fmt.Errorf("restore dev PostgreSQL: %w", err)
	}

	if err := runDevCommand(sshClient, cfg, "pg_ctl", "-D", cfg.DevPGDataDir, "start"); err != nil {
		return fmt.Errorf("start dev PostgreSQL: %w", err)
	}
	if err := waitForDevPostgreSQL(sshClient, cfg); err != nil {
		return fmt.Errorf("wait for writable dev PostgreSQL: %w", err)
	}
	if cfg.DevPGPassword != "" {
		if err := setDevPGPassword(sshClient, cfg); err != nil {
			return fmt.Errorf("set dev PostgreSQL password: %w", err)
		}
	}
	reportPrintf("Dev PostgreSQL is ready.\n")
	return nil
}

func setDevPGPassword(client *ssh.Client, cfg *config.Config) error {
	passwordLiteral := strings.ReplaceAll(cfg.DevPGPassword, "'", "''")
	roleIdentifier := strings.ReplaceAll(cfg.DevPGRole, `"`, `""`)
	sql := `ALTER ROLE "` + roleIdentifier + `" PASSWORD '` + passwordLiteral + `';`
	return runDevCommand(client, cfg, "psql", "-d", "postgres", "-c", sql)
}

func stopDevPostgreSQL(client *ssh.Client, cfg *config.Config) error {
	if err := runDevCommand(client, cfg, "pg_ctl", "-D", cfg.DevPGDataDir, "status"); err != nil {
		reportPrintf("PostgreSQL is already stopped.\n")
		return nil
	}
	return runDevCommand(client, cfg, "pg_ctl", "-D", cfg.DevPGDataDir, "stop", "-m", "fast", "-w")
}

func runDevCommand(client *ssh.Client, cfg *config.Config, name string, args ...string) error {
	if cfg.DevPGContainer != "" {
		containerArgs := append([]string{"exec", "--user", "postgres", cfg.DevPGContainer, name}, args...)
		return runRemoteProcess(client, append([]string{"docker"}, containerArgs...)...)
	}
	return runRemoteCommand(client, cfg.DevPGSSHRunAs, cfg.DevPGBinDir, name, args...)
}

func isProtectedContainer(name string) bool {
	name = strings.ToLower(name)
	if name == "pg-nexus-postgres" {
		return true
	}
	for _, marker := range []string{"patroni", "primary", "standby", "witness", "ha"} {
		if strings.Contains(name, marker) {
			return true
		}
	}
	return false
}

func runRemoteProcess(client *ssh.Client, parts ...string) error {
	session, err := client.NewSession()
	if err != nil {
		return fmt.Errorf("open remote session: %w", err)
	}
	defer session.Close()
	session.Stdout = reportOutputWriter()
	session.Stderr = reportErrorWriter()
	quoted := make([]string, len(parts))
	for i, part := range parts {
		quoted[i] = shellQuote(part)
	}
	if err := session.Run(strings.Join(quoted, " ")); err != nil {
		return fmt.Errorf("%s: %w", parts[0], err)
	}
	return nil
}

func runRemoteCommand(client *ssh.Client, runAs, binDir, name string, args ...string) error {
	session, err := client.NewSession()
	if err != nil {
		return fmt.Errorf("open remote session: %w", err)
	}
	defer session.Close()
	session.Stdout = reportOutputWriter()
	session.Stderr = reportErrorWriter()
	parts := append([]string{"sudo", "-n", "-u", runAs, "--", "env", "PATH=" + binDir + ":/usr/bin:/bin", name}, args...)
	quoted := make([]string, len(parts))
	for i, part := range parts {
		quoted[i] = shellQuote(part)
	}
	if err := session.Run(strings.Join(quoted, " ")); err != nil {
		return fmt.Errorf("%s: %w", name, err)
	}
	return nil
}

func shellQuote(value string) string {
	return "'" + strings.ReplaceAll(value, "'", "'\\''") + "'"
}

func init() {
	devUpCmd.Flags().StringVar(&devUpSet, "set", "", "pgBackRest backup set to restore; defaults to the latest backup")
	devUpCmd.Flags().StringVar(&devUpDatabase, "database", "", "source database to clone; enables database clone mode")
}
