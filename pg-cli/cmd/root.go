package cmd

import (
	"fmt"
	"io"
	"net"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/spf13/cobra"
	"pg-nexus-cli/internal/config"
	"pg-nexus-cli/internal/sshutil"
)

// Version is set at build time via -ldflags "-X pg-nexus-cli/cmd.Version=v1.2.3"
var Version = "dev"

var activeReport *commandReport

var rootCmd = &cobra.Command{
	Use:     "pg-nexus-cli",
	Short:   "Internal DB management CLI",
	Long:    "Manage pgBackRest backups and development restores over SSH and Docker.",
	Version: Version,
	// Don't print usage on RunE errors — only print it for flag/arg parsing errors.
	SilenceUsage: true,
}

// Execute is the entry point called from main.
func Execute() {
	report := newCommandReport(os.Args[1:])
	activeReport = report
	err := rootCmd.Execute()
	if err != nil && report != nil {
		fmt.Fprintf(report.file, "Error : %s\n", err)
	}
	if report != nil {
		report.finish(err)
	}
	if err != nil {
		fmt.Fprintln(reportErrorWriter(), err)
		os.Exit(1)
	}
	activeReport = nil
}

type commandReport struct {
	file    *os.File
	logPath string
	dsn     string
	showDSN bool
}

func newCommandReport(args []string) *commandReport {
	if len(args) == 0 || containsArg(args, "--help") {
		return nil
	}
	cfg, _ := config.Load()
	database := "cluster"
	command := "command"
	for _, arg := range args {
		if !strings.HasPrefix(arg, "-") {
			command = sanitizeReportPart(arg)
			break
		}
	}
	if command == "dev-up" {
		for index, arg := range args {
			if arg == "--database" && index+1 < len(args) {
				database = args[index+1]
			}
		}
	}
	logDir := "logs"
	if configuredLogDir := strings.TrimSpace(os.Getenv("PG_LOG_DIR")); configuredLogDir != "" {
		logDir = configuredLogDir
	}
	if err := os.MkdirAll(logDir, 0o755); err != nil {
		return nil
	}
	timestamp := time.Now().Format("20060102_150405")
	logPath := filepath.Join(logDir, command+"_"+sanitizeReportPart(database)+"_"+timestamp+".log")
	file, err := os.Create(logPath)
	if err != nil {
		return nil
	}
	showDSN := command == "dev-up"
	role := "postgres"
	password := ""
	host := ""
	port := ""
	if cfg != nil {
		role = cfg.DevPGRole
		password = cfg.DevPGPassword
		if cfg.DevPGContainer != "" {
			host = cfg.DevPGSSHHost
			if containerPort, ok := discoverContainerPort(cfg); ok {
				port = containerPort
			}
		}
		if host == "" {
			host = cfg.DevPGSSHHost
		}
	}
	userInfo := url.User(role)
	if password != "" {
		userInfo = url.UserPassword(role, password)
	}
	endpoint := host
	if host != "" && port != "" {
		endpoint = net.JoinHostPort(host, port)
	}
	dsn := "postgresql://" + userInfo.String() + "@" + endpoint
	if database != "cluster" {
		dsn += "/" + url.PathEscape(database)
	}
	if showDSN {
		fmt.Fprintf(file, "DSN : %s\n", dsn)
	}
	fmt.Fprintf(file, "Operation : %s\nArguments : %q\nDatabase : %s\nStarted : %s\n", command, args, database, time.Now().Format(time.RFC3339))
	return &commandReport{file: file, logPath: logPath, dsn: dsn, showDSN: showDSN}
}

func discoverContainerPort(cfg *config.Config) (string, bool) {
	devCfg := *cfg
	devCfg.Host = cfg.DevPGSSHHost
	devCfg.Port = cfg.DevPGSSHPort
	devCfg.User = cfg.DevPGSSHUser
	devCfg.Password = cfg.DevPGSSHPassword
	client, err := sshutil.NewSSHClient(&devCfg)
	if err != nil {
		return "", false
	}
	defer client.Close()
	output, err := remoteOutput(client, "", "", "docker", "inspect", "--format={{(index (index .HostConfig.PortBindings \"5432/tcp\") 0).HostPort}}", cfg.DevPGContainer)
	if err != nil {
		return "", false
	}
	port := strings.TrimSpace(output)
	if port == "" || strings.Contains(port, "<no value>") {
		return "", false
	}
	return port, true
}

func (report *commandReport) finish(err error) {
	status := "success"
	if err != nil {
		status = "failed: " + err.Error()
	}
	fmt.Fprintf(report.file, "Status : %s\nFinished : %s\n", status, time.Now().Format(time.RFC3339))
	_ = report.file.Close()
	if report.showDSN {
		fmt.Printf("DSN : %s\n", report.dsn)
	}
	fmt.Printf("Log : %s\n", filepath.ToSlash(report.logPath))
	activeReport = nil
}

func reportOutputWriter() io.Writer {
	if activeReport == nil {
		return os.Stdout
	}
	return io.MultiWriter(os.Stdout, activeReport.file)
}

func reportErrorWriter() io.Writer {
	if activeReport == nil {
		return os.Stderr
	}
	return io.MultiWriter(os.Stderr, activeReport.file)
}

func reportPrintf(format string, args ...any) {
	fmt.Fprintf(reportOutputWriter(), format, args...)
}

func reportPrint(value string) {
	fmt.Fprint(reportOutputWriter(), value)
}

func containsArg(args []string, wanted string) bool {
	for _, arg := range args {
		if arg == wanted {
			return true
		}
	}
	return false
}

func sanitizeReportPart(value string) string {
	value = strings.TrimSpace(value)
	if value == "" {
		return "unknown"
	}
	var builder strings.Builder
	for _, char := range value {
		if (char >= 'a' && char <= 'z') || (char >= 'A' && char <= 'Z') || (char >= '0' && char <= '9') || char == '-' || char == '_' {
			builder.WriteRune(char)
		} else {
			builder.WriteByte('_')
		}
	}
	return builder.String()
}

func init() {
	rootCmd.AddCommand(listCmd)
	rootCmd.AddCommand(backupCmd)
	rootCmd.AddCommand(downloadCmd)
	rootCmd.AddCommand(devUpCmd)
	rootCmd.AddCommand(restoreCmd)
	rootCmd.AddCommand(removeCmd)
	rootCmd.AddCommand(pruneCmd)
	rootCmd.AddCommand(statusCmd)
	rootCmd.AddCommand(checkCmd)
}
