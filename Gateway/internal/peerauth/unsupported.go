//go:build !darwin || !cgo

package peerauth

// A build without macOS code-signing services cannot authenticate peers.
func verify(uintptr) uint32 { return 0 }

func isConsole(uint32) bool { return false }
