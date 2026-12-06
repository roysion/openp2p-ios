package openp2p

import (
	"sync/atomic"
	"time"
)

// Byte counters for the two data paths the iOS client exposes.
//
// The tunnel counters are exact: every IP packet that crosses the
// PacketTunnelFlow boundary is counted once on the way in and once on the way
// out. The forward counters cover P2PApp (port forward) traffic, which never
// touches the tun device.
//
// Naming follows the operator's point of view:
//
//	tunRx = app -> core   (uplink into the P2P network)
//	tunTx = core -> app   (downlink back to the app)
var (
	tunRxBytes atomic.Int64
	tunTxBytes atomic.Int64
	fwdRxBytes atomic.Int64
	fwdTxBytes atomic.Int64
	statsSince = time.Now()
)

// CountTunRx records bytes read from the tunnel interface (application uplink).
func CountTunRx(n int) {
	if n > 0 {
		tunRxBytes.Add(int64(n))
	}
}

// CountTunTx records bytes written to the tunnel interface (download to app).
func CountTunTx(n int) {
	if n > 0 {
		tunTxBytes.Add(int64(n))
	}
}

// CountForwardRx records bytes read from a local port-forward listener.
func CountForwardRx(n int) {
	if n > 0 {
		fwdRxBytes.Add(int64(n))
	}
}

// CountForwardTx records bytes written back to a local port-forward connection.
func CountForwardTx(n int) {
	if n > 0 {
		fwdTxBytes.Add(int64(n))
	}
}

// BandwidthSnapshot is the counter set surfaced to the host UI.
type BandwidthSnapshot struct {
	TunRxBytes int64 `json:"tunRxBytes"`
	TunTxBytes int64 `json:"tunTxBytes"`
	FwdRxBytes int64 `json:"fwdRxBytes"`
	FwdTxBytes int64 `json:"fwdTxBytes"`
	UptimeMs   int64 `json:"uptimeMs"`
}

// Bandwidth returns the current totals plus process uptime, which lets the
// host compute rates without trusting its own clock.
func Bandwidth() BandwidthSnapshot {
	return BandwidthSnapshot{
		TunRxBytes: tunRxBytes.Load(),
		TunTxBytes: tunTxBytes.Load(),
		FwdRxBytes: fwdRxBytes.Load(),
		FwdTxBytes: fwdTxBytes.Load(),
		UptimeMs:   time.Since(statsSince).Milliseconds(),
	}
}

// ResetBandwidth zeroes the counters. Called when a new tunnel session starts
// so the UI never shows traffic from a previous profile.
func ResetBandwidth() {
	tunRxBytes.Store(0)
	tunTxBytes.Store(0)
	fwdRxBytes.Store(0)
	fwdTxBytes.Store(0)
	statsSince = time.Now()
}
