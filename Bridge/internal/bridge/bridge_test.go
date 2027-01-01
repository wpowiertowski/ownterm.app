package bridge

import "testing"

func TestAdd(t *testing.T) {
	if got := Add(40, 2); got != 42 {
		t.Fatalf("Add(40, 2) = %d, want 42", got)
	}
}

func TestVersionIsSet(t *testing.T) {
	if Version == "" || ABIVersion < 1 {
		t.Fatalf("Version %q, ABIVersion %d", Version, ABIVersion)
	}
}
