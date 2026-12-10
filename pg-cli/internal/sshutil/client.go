package sshutil

import (
	"fmt"
	"net"

	"pg-nexus-cli/internal/config"

	"golang.org/x/crypto/ssh"
)

// NewSSHClient dials the remote server using password authentication.
// Both the plain-password and keyboard-interactive methods are offered
// so the client works regardless of the server's preferred auth method.
func NewSSHClient(cfg *config.Config) (*ssh.Client, error) {
	if cfg.Password == "" {
		return nil, fmt.Errorf("PASSWORD is not set in .env")
	}

	sshCfg := &ssh.ClientConfig{
		User: cfg.User,
		Auth: []ssh.AuthMethod{
			ssh.Password(cfg.Password),
			ssh.KeyboardInteractive(func(_, _ string, questions []string, _ []bool) ([]string, error) {
				answers := make([]string, len(questions))
				for i := range questions {
					answers[i] = cfg.Password
				}
				return answers, nil
			}),
		},
		HostKeyCallback: ssh.InsecureIgnoreHostKey(), //nolint:gosec
	}

	addr := net.JoinHostPort(cfg.Host, cfg.Port)
	client, err := ssh.Dial("tcp", addr, sshCfg)
	if err != nil {
		return nil, fmt.Errorf("SSH dial %s: %w", addr, err)
	}
	return client, nil
}
