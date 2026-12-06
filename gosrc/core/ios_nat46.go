package openp2p

import (
	"encoding/binary"
	"errors"
	"net"
	"strings"
	"sync"
)

// NAT46: stateless IPv6 -> IPv4 translation for the iOS tunnel.
//
// openp2p's SDWAN membership carries IPv4 addresses only (SDWANInfo has no v6
// field) and the core's routing table (IPTree) is uint32 based, so a plain IPv6
// packet handed to the core would simply be dropped. The iOS client therefore
// assigns each node a ULA address whose interface identifier *is* the node's
// virtual IPv4 (see TunnelNetworking.ULA in Swift):
//
//	fdXX:XXXX:XXXX::a02:305  == 10.2.3.5
//
// That makes translation stateless: the destination IPv4 can be read straight
// out of the destination ULA, so no session table is needed and a restart cannot
// leave stale mappings behind.
//
// Translated packets are handed to the core as ordinary IPv4, and replies are
// translated back before being written into the tunnel.
//
// Not translated (dropped instead, by design):
//   - ICMPv6 (ping over v6 will not work; ICMPv4 messages have no v6 equivalent
//     without stateful code and are not worth the surface)
//   - fragmented IPv4 (no v6 fragment header support; DF is set on the way down)
//   - anything that is not TCP or UDP
const (
	ipProtoTCP = 6
	ipProtoUDP = 17

	ipv6HeaderLen = 40
	ipv4MinHeader = 20
)

var (
	errNAT46Disabled = errors.New("nat46 disabled")
	errNAT46Packet   = errors.New("nat46: unsupported packet")
)

// nat46Config is the stateless configuration of the translator.
type nat46Config struct {
	enabled bool
	prefix  [8]byte // /64 prefix, e.g. fd12:3456:789a
	local   [4]byte // this node's virtual IPv4
}

func newNAT46(prefix, localIPv4 string, enabled bool) (nat46Config, error) {
	cfg := nat46Config{enabled: enabled}
	if !enabled {
		return cfg, nil
	}
	p, err := parseULA64(prefix)
	if err != nil {
		return cfg, err
	}
	cfg.prefix = p

	ip := net.ParseIP(localIPv4).To4()
	if ip == nil {
		return cfg, errors.New("nat46: local IPv4 invalid: " + localIPv4)
	}
	copy(cfg.local[:], ip)
	return cfg, nil
}

// parseULA64 accepts the prefix written as "fd12:3456:789a::/64" (what iOS
// sends) and tolerates longer forms by taking the first 64 bits.
func parseULA64(text string) ([8]byte, error) {
	var out [8]byte
	host := strings.TrimSpace(text)
	if i := strings.IndexByte(host, '/'); i >= 0 {
		host = host[:i]
	}
	if host == "" {
		return out, errors.New("nat46: empty prefix")
	}
	groups := strings.Split(host, ":")
	filled := 0
	for _, g := range groups {
		if g == "" {
			continue
		}
		if filled >= 4 {
			break
		}
		var v uint16
		if _, err := fmtSscanHex(g, &v); err != nil {
			return out, errors.New("nat46: bad prefix group: " + g)
		}
		out[filled*2] = byte(v >> 8)
		out[filled*2+1] = byte(v)
		filled++
	}
	if filled == 0 {
		return out, errors.New("nat46: no prefix groups")
	}
	return out, nil
}

// fmtSscanHex is a tiny hex parser so the package keeps no extra dependencies.
func fmtSscanHex(s string, out *uint16) (int, error) {
	if len(s) == 0 || len(s) > 4 {
		return 0, errors.New("bad hex")
	}
	var v uint32
	for i := 0; i < len(s); i++ {
		c := s[i]
		var d uint32
		switch {
		case c >= '0' && c <= '9':
			d = uint32(c - '0')
		case c >= 'a' && c <= 'f':
			d = uint32(c-'a') + 10
		case c >= 'A' && c <= 'F':
			d = uint32(c-'A') + 10
		default:
			return 0, errors.New("bad hex")
		}
		v = v<<4 | d
	}
	*out = uint16(v)
	return len(s), nil
}

// v6ToV4 rewrites one IPv6 packet into the IPv4 buffer `out`.
// Returns the IPv4 packet length, or ok=false when the packet must be dropped.
func (c *nat46Config) v6ToV4(pkt, out []byte) (int, bool) {
	if !c.enabled || len(pkt) < ipv6HeaderLen || pkt[0]>>4 != 6 {
		return 0, false
	}
	// Snapshot the IPv6 header: `out` may be the same slice as `pkt` (the
	// packet path translates in place to avoid a per-packet allocation).
	var h6 [ipv6HeaderLen]byte
	copy(h6[:], pkt[:ipv6HeaderLen])

	// Destination must live inside our ULA prefix.
	for i := 0; i < 8; i++ {
		if h6[24+i] != c.prefix[i] {
			return 0, false
		}
	}
	nextHeader := h6[6]
	if nextHeader != ipProtoTCP && nextHeader != ipProtoUDP {
		return 0, false
	}
	payloadLen := int(binary.BigEndian.Uint16(pkt[4:6]))
	if payloadLen <= 0 || ipv6HeaderLen+payloadLen > len(pkt) {
		return 0, false
	}
	payload := pkt[ipv6HeaderLen : ipv6HeaderLen+payloadLen]
	total := ipv4MinHeader + len(payload)
	if cap(out) < total {
		return 0, false
	}

	header := out[:total]
	header[0] = 0x45 // IPv4, no options
	header[1] = 0
	binary.BigEndian.PutUint16(header[2:4], uint16(total))
	binary.BigEndian.PutUint16(header[4:6], 0)      // identification
	binary.BigEndian.PutUint16(header[6:8], 0x4000) // DF
	header[8] = h6[7]                               // hop limit -> TTL
	header[9] = nextHeader
	copy(header[12:16], c.local[:])
	copy(header[16:20], h6[36:40]) // interface id == virtual IPv4
	binary.BigEndian.PutUint16(header[10:12], 0)
	binary.BigEndian.PutUint16(header[10:12], ^fold16(sum16(header[:ipv4MinHeader])))
	copy(header[ipv4MinHeader:], payload)

	csumOffset, ok := transportChecksumOffset(nextHeader, payload)
	if !ok {
		return 0, false
	}

	var oldPseudo [40]byte            // IPv6 pseudo header
	copy(oldPseudo[0:16], h6[8:24])   // src
	copy(oldPseudo[16:32], h6[24:40]) // dst
	binary.BigEndian.PutUint32(oldPseudo[32:36], uint32(len(payload)))
	oldPseudo[39] = nextHeader

	var newPseudo [12]byte // IPv4 pseudo header
	copy(newPseudo[0:4], header[12:16])
	copy(newPseudo[4:8], header[16:20])
	newPseudo[9] = nextHeader
	binary.BigEndian.PutUint16(newPseudo[10:12], uint16(len(payload)))

	at := ipv4MinHeader + csumOffset
	csum := binary.BigEndian.Uint16(header[at : at+2])
	binary.BigEndian.PutUint16(header[at:at+2], adjustChecksum(csum, oldPseudo[:], newPseudo[:]))
	return total, true
}

// v4ToV6 rewrites one reply packet back into IPv6 for the tunnel.
func (c *nat46Config) v4ToV6(pkt, out []byte) (int, bool) {
	if !c.enabled || len(pkt) < ipv4MinHeader || pkt[0]>>4 != 4 {
		return 0, false
	}
	// Snapshot the fixed header for the same in-place reason as v6ToV4.
	var h4 [ipv4MinHeader]byte
	copy(h4[:], pkt[:ipv4MinHeader])

	ihl := int(h4[0]&0x0f) * 4
	if ihl < ipv4MinHeader || ihl > len(pkt) {
		return 0, false
	}
	nextHeader := h4[9]
	if nextHeader != ipProtoTCP && nextHeader != ipProtoUDP {
		return 0, false
	}
	// Fragments cannot be represented without state; drop them.
	flagsFrag := binary.BigEndian.Uint16(h4[6:8])
	if flagsFrag&0x3fff != 0 { // MF or fragment offset set
		return 0, false
	}
	// Only packets addressed to us are translated.
	if h4[16] != c.local[0] || h4[17] != c.local[1] || h4[18] != c.local[2] || h4[19] != c.local[3] {
		return 0, false
	}
	totalLen := int(binary.BigEndian.Uint16(h4[2:4]))
	if totalLen < ihl || totalLen > len(pkt) {
		return 0, false
	}
	payload := pkt[ihl:totalLen]
	total := ipv6HeaderLen + len(payload)
	if cap(out) < total {
		return 0, false
	}

	header := out[:total]
	header[0] = 0x60
	header[1], header[2], header[3] = 0, 0, 0
	binary.BigEndian.PutUint16(header[4:6], uint16(len(payload)))
	header[6] = nextHeader
	header[7] = h4[8] // TTL -> hop limit
	// source = prefix + peer IPv4, destination = prefix + our IPv4
	copy(header[8:16], c.prefix[:])
	copy(header[20:24], h4[12:16])
	copy(header[24:32], c.prefix[:])
	copy(header[36:40], c.local[:])
	copy(header[ipv6HeaderLen:], payload)

	csumOffset, ok := transportChecksumOffset(nextHeader, payload)
	if !ok {
		return 0, false
	}

	var oldPseudo [12]byte // IPv4 pseudo header
	copy(oldPseudo[0:4], h4[12:16])
	copy(oldPseudo[4:8], h4[16:20])
	oldPseudo[9] = nextHeader
	binary.BigEndian.PutUint16(oldPseudo[10:12], uint16(len(payload)))

	var newPseudo [40]byte // IPv6 pseudo header
	copy(newPseudo[0:16], header[8:24])
	copy(newPseudo[16:32], header[24:40])
	binary.BigEndian.PutUint32(newPseudo[32:36], uint32(len(payload)))
	newPseudo[39] = nextHeader

	at := ipv6HeaderLen + csumOffset
	csum := binary.BigEndian.Uint16(header[at : at+2])
	binary.BigEndian.PutUint16(header[at:at+2], adjustChecksum(csum, oldPseudo[:], newPseudo[:]))
	return total, true
}

// transportChecksumOffset returns where the TCP/UDP checksum sits in the
// transport header, or ok=false when the header is too short.
func transportChecksumOffset(nextHeader byte, payload []byte) (int, bool) {
	switch nextHeader {
	case ipProtoTCP:
		if len(payload) < 18 {
			return 0, false
		}
		return 16, true
	case ipProtoUDP:
		if len(payload) < 8 {
			return 0, false
		}
		return 6, true
	}
	return 0, false
}

// sum16 is the one's-complement sum of 16-bit big-endian words.
func sum16(b []byte) uint32 {
	var sum uint32
	for i := 0; i+1 < len(b); i += 2 {
		sum += uint32(b[i])<<8 | uint32(b[i+1])
	}
	if len(b)%2 == 1 {
		sum += uint32(b[len(b)-1]) << 8
	}
	return sum
}

func fold16(sum uint32) uint16 {
	for sum>>16 != 0 {
		sum = (sum & 0xffff) + (sum >> 16)
	}
	return uint16(sum)
}

// adjustChecksum applies the RFC 1624 incremental update: the checksum was
// computed over `oldWords`, and now must cover `newWords` instead.
//
//	HC' = ~(~HC + ~S + N)
func adjustChecksum(csum uint16, oldWords, newWords []byte) uint16 {
	// Replace the old field with the new one: subtract S (add ~S) and add N.
	sum := uint32(^csum)
	sum += uint32(^fold16(sum16(oldWords)))
	sum += uint32(fold16(sum16(newWords)))
	return ^fold16(sum)
}

// ---- runtime configuration ----------------------------------------------

var (
	nat46Mtx sync.RWMutex
	nat46Cur nat46Config
)

// SetNAT46 installs the translator configuration. Passing enabled=false (or an
// empty prefix) disables translation entirely, which is the default: v6 packets
// are then simply dropped by the core.
func SetNAT46(prefix, localIPv4 string, enabled bool) error {
	cfg, err := newNAT46(prefix, localIPv4, enabled)
	if err != nil {
		return err
	}
	nat46Mtx.Lock()
	nat46Cur = cfg
	nat46Mtx.Unlock()
	if enabled {
		gLog.i("nat46 enabled: %s -> %s", prefix, localIPv4)
	} else {
		gLog.i("nat46 disabled")
	}
	return nil
}

// currentNAT46 snapshots the configuration once per packet.
func currentNAT46() nat46Config {
	nat46Mtx.RLock()
	defer nat46Mtx.RUnlock()
	return nat46Cur
}
