package cmd

import "testing"

// A restore overwrites the target's data, so HA members must be refused.
func TestIsProtectedContainer(t *testing.T) {
	for name, want := range map[string]bool{
		"pg-nexus-postgres":             true,
		"pg-nexus-ha-postgres-1":        true,
		"PG-Nexus-Postgres-Primary-1":   true,
		"two-member-postgres-standby-1": true,
		"pg-nexus-dev-postgres":         false,
	} {
		if got := isProtectedContainer(name); got != want {
			t.Errorf("isProtectedContainer(%q) = %v, want %v", name, got, want)
		}
	}
}

func TestShellQuote(t *testing.T) {
	for in, want := range map[string]string{
		"plain":      `'plain'`,
		"a b; rm -r": `'a b; rm -r'`,
		"it's":       `'it'\''s'`,
	} {
		if got := shellQuote(in); got != want {
			t.Errorf("shellQuote(%q) = %s, want %s", in, got, want)
		}
	}
}
