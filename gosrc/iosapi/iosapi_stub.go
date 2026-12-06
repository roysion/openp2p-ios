//go:build !ios
// +build !ios

// Package iosapi is stubbed on non-iOS platforms so the repository still
// builds, vets and tests on a developer workstation (Windows/Linux/macOS)
// where no network extension exists.
package iosapi

// Call always reports the stub on non-iOS builds.
func Call(request string) string {
	return `{"ok":false,"error":"iosapi is only available in the iOS build"}`
}

// ReadPacket never yields data off-device.
func ReadPacket(timeoutMs int) []byte { return nil }

// WritePacket is a no-op off-device.
func WritePacket(data []byte) bool { return false }
