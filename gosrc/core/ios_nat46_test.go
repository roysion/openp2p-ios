package openp2p

import (
	"bytes"
	"encoding/binary"
	"net"
	"testing"
)

const (
	testULAPrefix = "fd12:3456:789a::/64"
	testLocalV4   = "10.2.3.9"
	testPeerV4    = "10.2.3.5"
)

func mustNAT46(t *testing.T) nat46Config {
	t.Helper()
	cfg, err := newNAT46(testULAPrefix, testLocalV4, true)
	if err != nil {
		t.Fatalf("newNAT46: %v", err)
	}
	return cfg
}

func ulaAddr(prefix [8]byte, v4 string) [16]byte {
	var out [16]byte
	copy(out[0:8], prefix[:])
	copy(out[12:16], net.ParseIP(v4).To4())
	return out
}

func zeroChecksum(proto byte, payload []byte) []byte {
	buf := make([]byte, len(payload))
	copy(buf, payload)
	if proto == ipProtoTCP {
		buf[16], buf[17] = 0, 0
	} else {
		buf[6], buf[7] = 0, 0
	}
	return buf
}

// checksumV6 computes the TCP/UDP checksum over the IPv6 pseudo header.
func checksumV6(src, dst [16]byte, proto byte, payload []byte) uint16 {
	var pseudo [40]byte
	copy(pseudo[0:16], src[:])
	copy(pseudo[16:32], dst[:])
	binary.BigEndian.PutUint32(pseudo[32:36], uint32(len(payload)))
	pseudo[39] = proto
	return ^fold16(sum16(pseudo[:]) + sum16(zeroChecksum(proto, payload)))
}

// checksumV4 computes the same checksum over the IPv4 pseudo header.
func checksumV4(src, dst [4]byte, proto byte, payload []byte) uint16 {
	var pseudo [12]byte
	copy(pseudo[0:4], src[:])
	copy(pseudo[4:8], dst[:])
	pseudo[9] = proto
	binary.BigEndian.PutUint16(pseudo[10:12], uint16(len(payload)))
	return ^fold16(sum16(pseudo[:]) + sum16(zeroChecksum(proto, payload)))
}

// buildV6 builds a packet from (srcV4, dstV4) with a correct transport checksum.
func buildV6(t *testing.T, cfg nat46Config, srcV4, dstV4 string, proto byte, payload []byte) []byte {
	t.Helper()
	src := ulaAddr(cfg.prefix, srcV4)
	dst := ulaAddr(cfg.prefix, dstV4)
	p := make([]byte, len(payload))
	copy(p, payload)
	sum := checksumV6(src, dst, proto, p)
	if proto == ipProtoTCP {
		binary.BigEndian.PutUint16(p[16:18], sum)
	} else {
		binary.BigEndian.PutUint16(p[6:8], sum)
	}
	pkt := make([]byte, ipv6HeaderLen+len(p))
	pkt[0] = 0x60
	binary.BigEndian.PutUint16(pkt[4:6], uint16(len(p)))
	pkt[6] = proto
	pkt[7] = 64
	copy(pkt[8:24], src[:])
	copy(pkt[24:40], dst[:])
	copy(pkt[40:], p)
	return pkt
}

// buildV4 builds a matching IPv4 packet (used for the reply direction).
func buildV4(srcV4, dstV4 string, proto byte, payload []byte) []byte {
	p := make([]byte, len(payload))
	copy(p, payload)
	var src, dst [4]byte
	copy(src[:], net.ParseIP(srcV4).To4())
	copy(dst[:], net.ParseIP(dstV4).To4())
	sum := checksumV4(src, dst, proto, p)
	if proto == ipProtoTCP {
		binary.BigEndian.PutUint16(p[16:18], sum)
	} else {
		binary.BigEndian.PutUint16(p[6:8], sum)
	}
	pkt := make([]byte, ipv4MinHeader+len(p))
	pkt[0] = 0x45
	binary.BigEndian.PutUint16(pkt[2:4], uint16(len(pkt)))
	pkt[8] = 64
	pkt[9] = proto
	copy(pkt[12:16], src[:])
	copy(pkt[16:20], dst[:])
	binary.BigEndian.PutUint16(pkt[10:12], ^fold16(sum16(pkt[:20])))
	copy(pkt[20:], p)
	return pkt
}

func udpPayload() []byte {
	p := make([]byte, 8+11)
	binary.BigEndian.PutUint16(p[0:2], 40000)
	binary.BigEndian.PutUint16(p[2:4], 22)
	binary.BigEndian.PutUint16(p[4:6], uint16(len(p)))
	copy(p[8:], []byte("hello world"))
	return p
}

func tcpPayload() []byte {
	p := make([]byte, 20+6)
	binary.BigEndian.PutUint16(p[0:2], 51234)
	binary.BigEndian.PutUint16(p[2:4], 3389)
	binary.BigEndian.PutUint32(p[4:8], 1000)
	p[12] = 0x50
	p[13] = 0x02
	copy(p[20:], []byte("SYNabc"))
	return p
}

// TestNAT46OutboundUDP checks the v6 -> v4 direction, including that the
// translated transport checksum equals one computed from scratch.
func TestNAT46OutboundUDP(t *testing.T) {
	cfg := mustNAT46(t)
	original := buildV6(t, cfg, testLocalV4, testPeerV4, ipProtoUDP, udpPayload())

	out := make([]byte, 2048)
	n, ok := cfg.v6ToV4(original, out)
	if !ok || n == 0 {
		t.Fatalf("v6ToV4 rejected a valid UDP packet")
	}
	v4 := out[:n]

	if v4[0]>>4 != 4 || v4[9] != ipProtoUDP {
		t.Fatalf("bad header: version %d proto %d", v4[0]>>4, v4[9])
	}
	if !bytes.Equal(v4[12:16], net.ParseIP(testLocalV4).To4()) {
		t.Fatalf("src = %v, want %s", net.IP(v4[12:16]), testLocalV4)
	}
	if !bytes.Equal(v4[16:20], net.ParseIP(testPeerV4).To4()) {
		t.Fatalf("dst = %v, want %s", net.IP(v4[16:20]), testPeerV4)
	}
	if got := int(binary.BigEndian.Uint16(v4[2:4])); got != n {
		t.Fatalf("total length field = %d, buffer = %d", got, n)
	}
	if ^fold16(sum16(v4[:20])) != 0 {
		t.Fatalf("IPv4 header checksum invalid")
	}

	var src4, dst4 [4]byte
	copy(src4[:], v4[12:16])
	copy(dst4[:], v4[16:20])
	want := checksumV4(src4, dst4, ipProtoUDP, v4[20:])
	if got := binary.BigEndian.Uint16(v4[26:28]); got != want {
		t.Fatalf("UDP checksum = %#04x, want %#04x", got, want)
	}
}

// TestNAT46ReplyTCP checks the v4 -> v6 direction for a reply packet.
func TestNAT46ReplyTCP(t *testing.T) {
	cfg := mustNAT46(t)

	// What the peer's kernel would send back to us.
	replyV4 := buildV4(testPeerV4, testLocalV4, ipProtoTCP, tcpPayload())
	wantV6 := buildV6(t, cfg, testPeerV4, testLocalV4, ipProtoTCP, tcpPayload())

	back := make([]byte, 2048)
	m, ok := cfg.v4ToV6(replyV4, back)
	if !ok {
		t.Fatalf("v4ToV6 rejected a valid reply")
	}
	if !bytes.Equal(back[:m], wantV6) {
		t.Fatalf("reply translation mismatch:\n got % x\nwant % x", back[:m], wantV6)
	}

	// Addresses must map to the ULA of each side.
	if !bytes.Equal(back[8:16], cfg.prefix[:]) || !bytes.Equal(back[20:24], net.ParseIP(testPeerV4).To4()) {
		t.Fatalf("source address not mapped to the peer ULA")
	}
	if !bytes.Equal(back[24:32], cfg.prefix[:]) || !bytes.Equal(back[36:40], net.ParseIP(testLocalV4).To4()) {
		t.Fatalf("destination address not mapped to our ULA")
	}
}

// TestNAT46FullRoundTrip walks v6 -> v4 -> (swap) -> v6 and compares bytes.
func TestNAT46FullRoundTrip(t *testing.T) {
	cfg := mustNAT46(t)
	original := buildV6(t, cfg, testLocalV4, testPeerV4, ipProtoUDP, udpPayload())

	out := make([]byte, 2048)
	n, ok := cfg.v6ToV4(original, out)
	if !ok {
		t.Fatalf("outbound translation failed")
	}
	// Turn the outbound packet into the reply the peer would send: swap
	// addresses and recompute the transport checksum the way a kernel would.
	payload := out[20:n]
	var src, dst [4]byte
	copy(src[:], out[16:20])
	copy(dst[:], out[12:16])
	reply := buildV4(net.IP(src[:]).String(), net.IP(dst[:]).String(), ipProtoUDP, payload)

	back := make([]byte, 2048)
	m, ok := cfg.v4ToV6(reply, back)
	if !ok {
		t.Fatalf("reply translation failed")
	}
	// The result must be a valid v6 UDP packet with a correct checksum.
	var s6, d6 [16]byte
	copy(s6[:], back[8:24])
	copy(d6[:], back[24:40])
	if got, want := binary.BigEndian.Uint16(back[46:48]), checksumV6(s6, d6, ipProtoUDP, back[40:m]); got != want {
		t.Fatalf("reply UDP checksum = %#04x, want %#04x", got, want)
	}
	// Compare the UDP data portion (ports+length+data), skipping the checksum
	// field which legitimately changes with the pseudo header direction.
	if !bytes.Equal(back[40:46], payload[0:6]) || !bytes.Equal(back[48:m], payload[8:]) {
		t.Fatalf("payload changed across the round trip:\n got % x\nwant % x", back[40:m], payload)
	}
}

func TestNAT46DropsUnsupported(t *testing.T) {
	cfg := mustNAT46(t)

	icmp := buildV6(t, cfg, testLocalV4, testPeerV4, ipProtoUDP, udpPayload())
	icmp[6] = 58 // ICMPv6
	if _, ok := cfg.v6ToV4(icmp, make([]byte, 2048)); ok {
		t.Fatalf("expected ICMPv6 to be dropped")
	}

	foreign := buildV6(t, cfg, testLocalV4, testPeerV4, ipProtoUDP, udpPayload())
	foreign[24] = 0xfe
	if _, ok := cfg.v6ToV4(foreign, make([]byte, 2048)); ok {
		t.Fatalf("expected a non-ULA destination to be dropped")
	}

	out := make([]byte, 2048)
	n, _ := cfg.v6ToV4(buildV6(t, cfg, testLocalV4, testPeerV4, ipProtoUDP, udpPayload()), out)
	frag := make([]byte, n)
	copy(frag, out[:n])
	binary.BigEndian.PutUint16(frag[6:8], 0x2000) // MF set
	if _, ok := cfg.v4ToV6(frag, make([]byte, 2048)); ok {
		t.Fatalf("expected a fragmented packet to be dropped")
	}

	notForUs := make([]byte, n)
	copy(notForUs, out[:n])
	copy(notForUs[16:20], net.ParseIP("10.9.9.9").To4())
	if _, ok := cfg.v4ToV6(notForUs, make([]byte, 2048)); ok {
		t.Fatalf("expected a packet for another host to be ignored")
	}

	disabled, _ := newNAT46(testULAPrefix, testLocalV4, false)
	if _, ok := disabled.v6ToV4(buildV6(t, cfg, testLocalV4, testPeerV4, ipProtoUDP, udpPayload()), make([]byte, 2048)); ok {
		t.Fatalf("expected a disabled translator to be inert")
	}
}

func TestNAT46PrefixParsing(t *testing.T) {
	for _, prefix := range []string{"fd12:3456:789a::/64", "fd12:3456:789a::", "FD12:3456:789A::/64"} {
		cfg, err := newNAT46(prefix, testLocalV4, true)
		if err != nil {
			t.Fatalf("newNAT46(%q): %v", prefix, err)
		}
		if cfg.prefix[0] != 0xfd || cfg.prefix[1] != 0x12 || cfg.prefix[5] != 0x9a {
			t.Fatalf("newNAT46(%q) parsed prefix as % x", prefix, cfg.prefix)
		}
	}
	if _, err := newNAT46("", testLocalV4, true); err == nil {
		t.Fatalf("expected an error for an empty prefix")
	}
	if _, err := newNAT46(testULAPrefix, "not-an-ip", true); err == nil {
		t.Fatalf("expected an error for an invalid local address")
	}
}
