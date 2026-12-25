//go:build ios
// +build ios

package openp2p

import (
	"errors"
	"time"
)

// iOS network-extension transport.
//
// A NEPacketTunnelProvider cannot open a utun device itself: the system owns
// the interface and hands the extension a file descriptor through
// NEPacketTunnelFlow. So the SDWAN data path is bridged with two Go channels:
//
//	packetFlow.readPackets -> IOSRead  -> IOSReadTun  -> sdwan.readTunLoop
//	sdwan.readNodeLoop     -> IOSWrite -> IOSWriteTun -> packetFlow.writePackets
//
// The Swift side drives both directions from PacketTunnelProvider.
const (
	tunIfaceName    = "optun"
	PIHeaderSize    = 0
	ReadTunBuffSize = 2048
	ReadTunBuffNum  = 16
)

// The two packet channels are the only unbounded-ish queue in the data path: if
// the core stalls, one whole IP packet is retained per slot. At 1024 slots each
// direction that is a 3MB high-water mark for a queue that normally holds a
// handful of packets, on a process the system kills for footprint. 256 is still
// far more than the flow keeps in flight and gives the pumps back to the GC.
const tunChanDepth = 256

var (
	// IOSReadTun carries packets coming from the tunnel interface into the core.
	IOSReadTun chan []byte
	// IOSWriteTun carries packets the core wants written to the tunnel interface.
	IOSWriteTun chan []byte
	// IOSStopTun closes to unblock a pending Read/Write during shutdown.
	IOSStopTun chan struct{}
)

func init() {
	IOSReadTun = make(chan []byte, tunChanDepth)
	IOSWriteTun = make(chan []byte, tunChanDepth)
	IOSStopTun = make(chan struct{})
}

// ResetIOSTun recreates the channel set. Called once per provider start so a
// restarted tunnel never inherits stale packets from a previous session.
func ResetIOSTun() {
	IOSReadTun = make(chan []byte, tunChanDepth)
	IOSWriteTun = make(chan []byte, tunChanDepth)
	IOSStopTun = make(chan struct{})
}

// StopIOSTun releases anyone blocked in Read/Write.
func StopIOSTun() {
	select {
	case <-IOSStopTun:
	default:
		close(IOSStopTun)
	}
}

func (t *optun) Start(localAddr string, detail *SDWANInfo) error {
	// The interface is created by the system; nothing to open here.
	if iosTunIsDisabled() {
		// Forward-only mode: the host (the app process) has no packet tunnel,
		// so refuse to pretend we own one. sdwan.init logs this and stays off.
		return errors.New("tun unavailable: forward-only mode")
	}
	t.tunName = tunIfaceName
	return nil
}

func (t *optun) Read(bufs [][]byte, sizes []int, offset int) (n int, err error) {
	for {
		select {
		case pkt := <-IOSReadTun:
			// Optional NAT46: IPv6 packets addressed into our ULA are rewritten
			// into IPv4 for the core, in place (the IPv4 header is smaller).
			// Anything we cannot translate is dropped, never handed to the
			// core half-formed.
			if cfg := currentNAT46(); cfg.enabled && len(pkt) >= 40 && pkt[0]>>4 == 6 {
				l, ok := cfg.v6ToV4(pkt, pkt)
				if !ok {
					continue
				}
				pkt = pkt[:l]
			}
			if len(pkt) > cap(bufs[0])-offset {
				return 0, errors.New("read tun overflow")
			}
			copy(bufs[0][offset:], pkt)
			sizes[0] = len(pkt)
			CountTunRx(len(pkt))
			return 1, nil
		case <-IOSStopTun:
			return 0, errors.New("tun stopped")
		}
	}
}

func (t *optun) Write(bufs [][]byte, offset int) (int, error) {
	// +40 leaves room for the IPv6 header when NAT46 rewrites a reply.
	pkt := make([]byte, len(bufs[0])-offset+40)
	n := copy(pkt, bufs[0][offset:])
	pkt = pkt[:n]

	if cfg := currentNAT46(); cfg.enabled && n >= 20 && pkt[0]>>4 == 4 {
		if l, ok := cfg.v4ToV6(pkt, pkt[:n+20]); ok {
			pkt = pkt[:l]
		}
	}

	select {
	case IOSWriteTun <- pkt:
		CountTunTx(len(pkt))
		return len(pkt), nil
	case <-IOSStopTun:
		return 0, errors.New("tun stopped")
	}
}

// IOSRead feeds one IP packet read from the tunnel file descriptor into the
// core. Returns false when the tunnel is shutting down.
func IOSRead(data []byte, n int) bool {
	if n <= 0 || n > len(data) {
		return false
	}
	buf := make([]byte, n)
	copy(buf, data[:n])
	select {
	case IOSReadTun <- buf:
		return true
	case <-IOSStopTun:
		return false
	}
}

// IOSWrite blocks up to timeoutMs for a packet the core wants to emit.
// Returns the packet length, or 0 on timeout / shutdown.
func IOSWrite(buf []byte, timeoutMs int) int {
	timer := time.NewTimer(time.Duration(timeoutMs) * time.Millisecond)
	defer timer.Stop()
	select {
	case p := <-IOSWriteTun:
		if len(p) > len(buf) {
			gLog.e("IOSWrite packet too large %d > %d", len(p), len(buf))
			return 0
		}
		copy(buf, p)
		return len(p)
	case <-timer.C:
		return 0
	case <-IOSStopTun:
		return 0
	}
}

// IOSSDWANConfig exposes the pending SDWAN configuration push as a blocking
// read, mirroring the Android VpnService handshake.
func IOSSDWANConfig(buf []byte, timeoutMs int) int {
	timer := time.NewTimer(time.Duration(timeoutMs) * time.Millisecond)
	defer timer.Stop()
	select {
	case p := <-AndroidSDWANConfig:
		if len(p) > len(buf) {
			gLog.e("IOSSDWANConfig too large %d > %d", len(p), len(buf))
			return 0
		}
		copy(buf, p)
		return len(p)
	case <-timer.C:
		return 0
	case <-IOSStopTun:
		return 0
	}
}

// The system configures addressing and routing; these are no-ops on iOS.
func setTunAddr(ifname, localAddr, remoteAddr string, wintun interface{}) error { return nil }
func addRoute(dst, gw, ifname string) error                                     { return nil }
func delRoute(dst, gw string) error                                             { return nil }
func delRoutesByGateway(gateway string) error                                   { return nil }
func addTunAddr(localAddr, remoteAddr string) error                             { return nil }
func delTunAddr(localAddr, remoteAddr string) error                             { return nil }
