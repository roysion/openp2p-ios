//go:build ios
// +build ios

package openp2p

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime/debug"
	"sync"
	"sync/atomic"
	"time"
)

// iOS host bridge.
//
// The network extension owns the tunnel interface, so every exported entry
// point here is designed around one rule: the Swift side drives packets and
// configuration, the Go core never touches the OS.
//
// All functions are JSON-in / JSON-out (or plain scalars) so that the
// gomobile-generated Objective-C surface stays trivial and no Go structs have
// to cross the bridge.

var iosRunMtx sync.Mutex
var iosRunning bool
var iosStarting bool // a RunAsModule call is in flight
var iosLastErr string

// IOSVersion returns the core version string.
func IOSVersion() string {
	return OpenP2PVersion
}

// IOSMTU returns the MTU the tunnel interface should use.
func IOSMTU() int {
	if m := gConf.getSDWAN().Mtu; m > 0 {
		return int(m)
	}
	return optunMTU
}

// IOSRun boots the client with a token, reporting state through iosRunning.
// It mirrors Android's VpnService flow: start, then keep the process hosted
// while the websocket stays alive.
func IOSRun(baseDir, token, nodeName string, shareBandwidth, logLevel int) error {
	iosRunMtx.Lock()
	if iosRunning || iosStarting {
		// Repeated taps used to spawn several cores that then fought over
		// config.json (and produced "dial tcp :27183" from a half-initialised
		// network). Guard the whole start, not just the steady state.
		iosRunMtx.Unlock()
		return errors.New("core is already starting or running")
	}
	iosStarting = true
	iosRunMtx.Unlock()

	// Every early return below has to clear iosStarting, otherwise the next
	// attempt is answered with "already starting" forever.
	fail := func(err error) error {
		iosRunMtx.Lock()
		iosStarting = false
		iosLastErr = err.Error()
		iosRunMtx.Unlock()
		return err
	}

	if baseDir == "" {
		return fail(errors.New("baseDir required"))
	}
	if err := os.MkdirAll(baseDir, 0o755); err != nil {
		return fail(fmt.Errorf("mkdir baseDir: %w", err))
	}
	ResetIOSTun()
	ResetBandwidth()

	// A Network Extension runs under a memory cap far below the host app's, and
	// going over it is a silent jetsam kill. The default GC trigger (grow the heap
	// by 100% before collecting) lets the core sit tens of MB above a sensible
	// working set; collecting at 30% keeps it pinned near actual live data.
	debug.SetGCPercent(30)

	go func() {
		// A panic anywhere in the core aborts the whole extension process, and
		// iOS reports that as "the tunnel went away" with nothing attached. Catch
		// it, log it with the stack, and report it through iosLastErr so the app
		// can show the sentence instead of a bare "未连接".
		defer func() {
			if r := recover(); r != nil {
				iosRunMtx.Lock()
				iosStarting = false
				iosRunning = false
				iosLastErr = fmt.Sprintf("core panic: %v", r)
				iosRunMtx.Unlock()
				if gLog != nil {
					gLog.e("PANIC in the core: %v\n%s", r, debug.Stack())
				}
			}
		}()
		n := RunAsModule(baseDir, token, nodeName, shareBandwidth, logLevel)
		iosRunMtx.Lock()
		iosStarting = false
		if n == nil {
			iosLastErr = "login failed: check token / network"
			iosRunning = false
			iosRunMtx.Unlock()
			gLog.e("IOSRun: RunAsModule returned nil (login failed)")
			return
		}
		iosRunning = true
		iosLastErr = ""
		iosRunMtx.Unlock()
		gLog.i("IOSRun: core online")

		// Host the network while the tunnel extension lives. Connect() blocks
		// for the timeout and reports whether a heartbeat landed recently.
		for {
			iosRunMtx.Lock()
			alive := iosRunning
			iosRunMtx.Unlock()
			if !alive {
				gLog.i("IOSRun: stop requested")
				return
			}
			if !n.Connect(30000) {
				gLog.w("IOSRun: heartbeat stale for 30s, waiting for reconnect")
			}
			time.Sleep(time.Second)
		}
	}()
	return nil
}

// IOSStop tears the client down. The extension calls this before it exits so
// sockets are released deterministically instead of at process death.
func IOSStop() {
	iosRunMtx.Lock()
	iosRunning = false
	iosStarting = false
	iosRunMtx.Unlock()
	StopIOSTun()
	if GNetwork != nil {
		GNetwork.close(false)
	}
}

// IOSState reports whether the core believes it is online.
func IOSState() string {
	iosRunMtx.Lock()
	running := iosRunning
	lastErr := iosLastErr
	iosRunMtx.Unlock()

	online := false
	if GNetwork != nil {
		online = GNetwork.online
	}
	b, _ := json.Marshal(map[string]interface{}{
		"running": running,
		"online":  online,
		"error":   lastErr,
	})
	return string(b)
}

// IOSFreeOSMemory returns the Go heap's free pages to the OS.
//
// A Network Extension is killed by jetsam on footprint, not on live heap, and Go
// keeps released spans mapped until it is explicitly asked. The Swift side calls
// this under memory pressure so that what TaskMemory reports is the real working
// set instead of the high-water mark of the last burst.
func IOSFreeOSMemory() {
	debug.FreeOSMemory()
}

// IOSStatusJSON returns a snapshot of this node plus the SDWAN membership.
func IOSStatusJSON() string {
	type nodeView struct {
		Name     string `json:"name"`
		IP       string `json:"ip"`
		Resource string `json:"resource,omitempty"`
		Self     bool   `json:"self"`
	}
	type statusView struct {
		Version        string     `json:"version"`
		Node           string     `json:"node"`
		User           string     `json:"user"`
		Token          uint64     `json:"-"`
		TokenSet       bool       `json:"tokenSet"`
		NatType        int        `json:"natType"`
		PublicIP       string     `json:"publicIP"`
		IPv6           string     `json:"ipv6"`
		LanIP          string     `json:"lanIP"`
		ShareBandwidth int        `json:"shareBandwidth"`
		Online         bool       `json:"online"`
		NetName        string     `json:"netName"`
		Gateway        string     `json:"gateway"`
		VirtualIP      string     `json:"virtualIP"`
		Mtu            int32      `json:"mtu"`
		Mode           string     `json:"mode"`
		TunnelNum      int32      `json:"tunnelNum"`
		Nodes          []nodeView `json:"nodes"`
		SdwanApps      int        `json:"sdwanApps"`
		SdwanAppsLive  int        `json:"sdwanAppsLive"`
		BandwidthSnapshot
	}

	st := statusView{
		Version:           OpenP2PVersion,
		Node:              gConf.Network.Node,
		User:              gConf.Network.User,
		TokenSet:          gConf.Network.Token != 0,
		NatType:           gConf.Network.natType,
		PublicIP:          gConf.Network.publicIP,
		IPv6:              gConf.IPv6(),
		LanIP:             gConf.Network.localIP,
		ShareBandwidth:    gConf.Network.ShareBandwidth,
		BandwidthSnapshot: Bandwidth(),
	}
	if GNetwork != nil {
		st.Online = GNetwork.online
	}
	sdwan := gConf.getSDWAN()
	st.NetName = sdwan.Name
	st.Gateway = sdwan.Gateway
	st.Mtu = sdwan.Mtu
	st.Mode = sdwan.Mode
	st.TunnelNum = sdwan.TunnelNum
	for _, n := range sdwan.Nodes {
		st.Nodes = append(st.Nodes, nodeView{
			Name:     n.Name,
			IP:       n.IP,
			Resource: n.Resource,
			Self:     n.Name == gConf.Network.Node,
		})
	}
	if GNetwork != nil && GNetwork.sdwan != nil && GNetwork.sdwan.virtualIP != nil {
		st.VirtualIP = GNetwork.sdwan.virtualIP.String()
	}
	// How many SDWAN members actually have a membership app, and how many of
	// those apps have a live tunnel. "Membership synced, routes installed, and
	// still no data" is otherwise indistinguishable from a healthy tunnel: the
	// app object can exist with zero usable tunnels, and WriteNodeDataMP then
	// fails on every packet with an error that never reaches the trace.
	if GNetwork != nil {
		GNetwork.apps.Range(func(_, i interface{}) bool {
			app, ok := i.(*p2pApp)
			if !ok || app.config.SrcPort != 0 {
				return true
			}
			st.SdwanApps++
			if t, _ := app.AvailableTunnel(); t != nil {
				st.SdwanAppsLive++
			}
			return true
		})
	}
	b, _ := json.Marshal(st)
	return string(b)
}

// IOSDiagJSON is the diagnostics export: everything the data path decides with,
// in one document.
//
// "The tunnel is up and a host does not answer" has at least five distinct
// causes and four of them look identical in a log - no membership app, an app
// with no live tunnel, a route that was never installed, a route installed for
// the wrong peer, or a packet that reached the peer and was dropped there. Each
// of those is a separate field below, and the route tree is dumped rather than
// summarised so a missing entry is visible as a missing entry.
func IOSDiagJSON() string {
	type memberView struct {
		Name     string `json:"name"`
		IP       string `json:"ip"`
		Resource string `json:"resource,omitempty"`
		// NodeEnable is the membership's own switch from the server, which is a
		// different thing from whether this client built an app or has a tunnel.
		NodeEnable int32    `json:"nodeEnable"`
		ID         uint64   `json:"id"`
		IsSelf     bool     `json:"isSelf"`
		WeConnect  bool     `json:"weInitiate"`
		HasApp     bool     `json:"hasApp"`
		AppName    string   `json:"appName,omitempty"`
		AppErr     string   `json:"appErr,omitempty"`
		TunnelNum  int      `json:"tunnelNum,omitempty"`
		LiveTuns   int      `json:"liveTunnels"`
		LinkModes  []string `json:"linkModes,omitempty"`
		RelayMode  []string `json:"relayModes,omitempty"`
		RelayNode  []string `json:"relayNodes,omitempty"`
		HbAgeMs    []int64  `json:"tunnelHbAgeMs,omitempty"`
		Rtids      []uint64 `json:"relayTunnelIDs,omitempty"`
		HasRoute   bool     `json:"overlayRoutePresent"`
		RouteSpan  string   `json:"overlayRouteSpan,omitempty"`
		// What the data path actually did for this member, which the tunnel
		// counters cannot show: a live tunnel with tx>0 and rx==0 has sent
		// packets the peer never answered, and tx==0 means nothing was ever
		// handed over.
		TxPackets    uint64 `json:"txPackets"`
		RxPackets    uint64 `json:"rxPackets"`
		DroppedCount uint64 `json:"droppedPackets"`
		LastRxAgeMs  int64  `json:"lastRxAgeMs"`
	}
	type routeView struct {
		Span   string `json:"span"`
		Node   string `json:"node,omitempty"`
		NodeID uint64 `json:"nodeID,omitempty"`
	}
	type tunnelView struct {
		ID          uint64 `json:"id"`
		PeerNode    string `json:"peerNode"`
		LinkMode    string `json:"linkMode,omitempty"`
		LinkModeWeb string `json:"linkModeWeb,omitempty"`
		RelayMode   string `json:"relayMode,omitempty"`
		Active      bool   `json:"active"`
		Running     bool   `json:"running"`
		HbAgeMs     int64  `json:"hbAgeMs"`
		PeerIP      string `json:"peerIP,omitempty"`
		PeerPort    int    `json:"peerConeNatPort,omitempty"`
		PeerNatType int    `json:"peerNatType"`
		PeerVersion string `json:"peerVersion,omitempty"`
		UnderlaySrv int    `json:"isUnderlayServer"`
	}
	type appView struct {
		ID       uint64 `json:"id"`
		AppName  string `json:"appName,omitempty"`
		PeerNode string `json:"peerNode"`
		Protocol string `json:"protocol,omitempty"`
		SrcPort  int    `json:"srcPort"`
		IsMemApp bool   `json:"isSdwanMember"`
		// AppEnabled is the app's own switch. For a membership app this is
		// irrelevant to reachability; an app created from a peer's push starts at
		// 0 and still carries traffic, so reading it as "disabled" sends the
		// investigation to the wrong place.
		AppEnabled int    `json:"appEnabled"`
		Active     bool   `json:"active"`
		TunnelNum  int    `json:"tunnelNum"`
		Err        string `json:"err,omitempty"`
		RoutedAs   uint64 `json:"routedAsID"`
	}
	type netView struct {
		NodeName        string `json:"nodeName"`
		NodeID          uint64 `json:"nodeID"`
		CoreVersion     string `json:"coreVersion"`
		Online          bool   `json:"online"`
		LanIP           string `json:"lanIP,omitempty"`
		PublicIP        string `json:"publicIP,omitempty"`
		NatType         int    `json:"natType"`
		HasIPv4         int    `json:"hasIPv4"`
		HasUPNPOrNATPMP int    `json:"hasUPNPorNATPMP"`
		IPv6            string `json:"ipv6,omitempty"`
		ServerHost      string `json:"serverHost,omitempty"`
		ServerPort      int    `json:"serverPort"`
		ServerIP        string `json:"serverIP,omitempty"`
		ControlHbAgeMs  int64  `json:"controlHeartbeatAgeMs"`
		UpAgeMs         int64  `json:"millisecondsSinceInit"`
	}
	type sdwanView struct {
		Gateway          string       `json:"gateway,omitempty"`
		VirtualIP        string       `json:"virtualIP,omitempty"`
		TunnelNum        int32        `json:"tunnelNum"`
		Mode             string       `json:"mode,omitempty"`
		CentralNode      string       `json:"centralNode,omitempty"`
		ForceRelay       int32        `json:"forceRelay"`
		MTU              int32        `json:"mtu"`
		TunErr           string       `json:"tunErr,omitempty"`
		TunStarted       bool         `json:"tunStarted"`
		Members          []memberView `json:"members"`
		OverlayRoute     []routeView  `json:"internalRoute"`
		SysRoute         []routeView  `json:"sysRoute"`
		RouteMissNoRoute uint64       `json:"routeMissNoRoute"`
		RouteMissNoApp   uint64       `json:"routeMissNoApp"`
	}
	type diagDoc struct {
		GeneratedAt string       `json:"generatedAt"`
		Network     netView      `json:"network"`
		SDWAN       sdwanView    `json:"sdwan"`
		Apps        []appView    `json:"apps"`
		Tunnels     []tunnelView `json:"tunnels"`
	}

	out := diagDoc{
		GeneratedAt: time.Now().Format(time.RFC3339),
		Apps:        []appView{},
		Tunnels:     []tunnelView{},
		Network: netView{
			NodeName:        gConf.Network.Node,
			NodeID:          gConf.nodeID(),
			CoreVersion:     OpenP2PVersion,
			LanIP:           gConf.Network.localIP,
			PublicIP:        gConf.Network.publicIP,
			NatType:         gConf.Network.natType,
			HasIPv4:         gConf.Network.hasIPv4,
			HasUPNPOrNATPMP: gConf.Network.hasUPNPorNATPMP,
			IPv6:            gConf.IPv6(),
			ServerHost:      gConf.Network.ServerHost,
			ServerPort:      gConf.Network.ServerPort,
			ServerIP:        gConf.Network.ServerIP,
		},
	}

	sdwan := gConf.getSDWAN()
	out.SDWAN = sdwanView{
		Gateway:      sdwan.Gateway,
		TunnelNum:    sdwan.TunnelNum,
		Mode:         sdwan.Mode,
		CentralNode:  sdwan.CentralNode,
		ForceRelay:   sdwan.ForceRelay,
		MTU:          sdwan.Mtu,
		Members:      []memberView{},
		OverlayRoute: []routeView{},
		SysRoute:     []routeView{},
	}

	if GNetwork != nil {
		out.Network.Online = GNetwork.online
		if !GNetwork.hbTime.IsZero() {
			out.Network.ControlHbAgeMs = time.Since(GNetwork.hbTime).Milliseconds()
		}
		if !GNetwork.initTime.IsZero() {
			out.Network.UpAgeMs = time.Since(GNetwork.initTime).Milliseconds()
		}
	}

	if GNetwork != nil && GNetwork.sdwan != nil {
		s := GNetwork.sdwan
		out.SDWAN.TunErr = s.tunErr
		out.SDWAN.TunStarted = s.tun != nil
		if s.virtualIP != nil {
			out.SDWAN.VirtualIP = s.virtualIP.String()
		}
		out.SDWAN.RouteMissNoRoute = routeMissInternal.Load()
		out.SDWAN.RouteMissNoApp = routeMissApp.Load()

		s.sysRoute.Range(func(_, v interface{}) bool {
			if n, ok := v.(*sdwanNode); ok && n != nil {
				out.SDWAN.SysRoute = append(out.SDWAN.SysRoute,
					routeView{Span: n.name, Node: n.name, NodeID: n.id})
			}
			return true
		})

		// Dump the tree directly. It merges overlapping spans on insert, so the
		// entries below are the actual answer the router gives for every packet -
		// not a restatement of what the membership intended.
		if it := s.internalRoute; it != nil && it.tree != nil {
			it.treeMtx.RLock()
			iter := it.tree.Iterator()
			for iter.Next() {
				minIP, okMin := iter.Key().(uint32)
				tv, okVal := iter.Value().(*IPTreeValue)
				if !okMin || !okVal || tv == nil {
					continue
				}
				r := routeView{Span: uint32ToIPString(minIP) + "-" + uint32ToIPString(tv.maxIP)}
				if n, ok := tv.v.(*sdwanNode); ok && n != nil {
					r.Node, r.NodeID = n.name, n.id
				}
				out.SDWAN.OverlayRoute = append(out.SDWAN.OverlayRoute, r)
			}
			it.treeMtx.RUnlock()
		}

		selfID := gConf.nodeID()
		for _, node := range sdwan.Nodes {
			if node == nil {
				continue
			}
			nid := NodeNameToID(node.Name)
			mv := memberView{
				Name:       node.Name,
				IP:         node.IP,
				Resource:   node.Resource,
				NodeEnable: node.Enable,
				ID:         nid,
				IsSelf:     node.Name == gConf.Network.Node,
				WeConnect:  selfID > nid,
			}
			if st := nodeStatFor(nid); st != nil {
				mv.TxPackets = st.tx.Load()
				mv.RxPackets = st.rx.Load()
				mv.DroppedCount = st.drop.Load()
				if ts := st.lastRx.Load(); ts > 0 {
					mv.LastRxAgeMs = time.Since(time.Unix(0, ts)).Milliseconds()
				} else {
					mv.LastRxAgeMs = -1
				}
			}
			if ipNum, err := inetAtoN(node.IP); err == nil {
				if v, ok := s.internalRoute.Load(ipNum); ok {
					if n, ok := v.(*sdwanNode); ok && n != nil {
						mv.HasRoute = true
						mv.RouteSpan = node.IP + " -> " + n.name
					}
				}
			}
			if a, ok := GNetwork.apps.Load(nid); ok {
				app, ok := a.(*p2pApp)
				if ok && app != nil {
					mv.HasApp = true
					mv.AppName = app.config.AppName
					mv.AppErr = app.config.errMsg
					mv.TunnelNum = app.tunnelNum
					if app.IsActive() {
						mv.LiveTuns++
					}
					for i := 0; i < app.tunnelNum; i++ {
						linkMode, relayMode, relayNode := "", "", ""
						hbAge := int64(-1)
						rtid := uint64(0)
						if i < len(app.relayMode) {
							relayMode = app.relayMode[i]
						}
						if i < len(app.relayNode) {
							relayNode = app.relayNode[i]
						}
						if i < len(app.rtid) {
							rtid = app.rtid[i]
						}
						if t := app.Tunnel(i); t != nil {
							linkMode = t.linkModeWeb
							if linkMode == "" {
								linkMode = t.config.linkMode
							}
							t.hbMtx.Lock()
							if !t.hbTime.IsZero() {
								hbAge = time.Since(t.hbTime).Milliseconds()
							}
							t.hbMtx.Unlock()
						}
						mv.LinkModes = append(mv.LinkModes, linkMode)
						mv.RelayMode = append(mv.RelayMode, relayMode)
						mv.RelayNode = append(mv.RelayNode, relayNode)
						mv.HbAgeMs = append(mv.HbAgeMs, hbAge)
						mv.Rtids = append(mv.Rtids, rtid)
					}
				}
			}
			out.SDWAN.Members = append(out.SDWAN.Members, mv)
		}

		GNetwork.allTunnels.Range(func(_, v interface{}) bool {
			t, ok := v.(*P2PTunnel)
			if !ok || t == nil {
				return true
			}
			tv := tunnelView{
				ID:          t.id,
				PeerNode:    t.config.PeerNode,
				LinkMode:    t.config.linkMode,
				LinkModeWeb: t.linkModeWeb,
				RelayMode:   t.config.relayMode,
				Active:      t.isActive(),
				Running:     t.isRuning(),
				PeerIP:      t.config.peerIP,
				PeerPort:    t.config.peerConeNatPort,
				PeerNatType: t.config.peerNatType,
				PeerVersion: t.config.peerVersion,
				UnderlaySrv: t.config.isUnderlayServer,
			}
			t.hbMtx.Lock()
			if !t.hbTime.IsZero() {
				tv.HbAgeMs = time.Since(t.hbTime).Milliseconds()
			}
			t.hbMtx.Unlock()
			out.Tunnels = append(out.Tunnels, tv)
			return true
		})

		GNetwork.apps.Range(func(_, v interface{}) bool {
			app, ok := v.(*p2pApp)
			if !ok || app == nil {
				return true
			}
			out.Apps = append(out.Apps, appView{
				ID:         app.id,
				AppName:    app.config.AppName,
				PeerNode:   app.config.PeerNode,
				Protocol:   app.config.Protocol,
				SrcPort:    app.config.SrcPort,
				IsMemApp:   app.config.SrcPort == 0,
				AppEnabled: app.config.Enabled,
				Active:     app.IsActive(),
				TunnelNum:  app.tunnelNum,
				Err:        app.config.errMsg,
				RoutedAs:   NodeNameToID(app.config.PeerNode),
			})
			return true
		})
	}

	b, err := json.Marshal(out)
	if err != nil {
		return `{"error":"` + err.Error() + `"}`
	}
	return string(b)
}

// IOSAppsJSON lists user-defined port forwards with their live link state.
func IOSAppsJSON() string {
	type appView struct {
		AppName       string `json:"appName"`
		Protocol      string `json:"protocol"`
		SrcPort       int    `json:"srcPort"`
		PeerNode      string `json:"peerNode"`
		DstHost       string `json:"dstHost"`
		DstPort       int    `json:"dstPort"`
		Whitelist     string `json:"whitelist"`
		Enabled       bool   `json:"enabled"`
		ForceRelay    bool   `json:"forceRelay"`
		RelayNode     string `json:"relayNode"`
		LinkMode      string `json:"linkMode"`
		RelayMode     string `json:"relayMode"`
		Active        bool   `json:"active"`
		Error         string `json:"error"`
		ConnectTime   string `json:"connectTime"`
		RetryTime     string `json:"retryTime"`
		PeerNatType   int    `json:"peerNatType"`
		PeerIP        string `json:"peerIP"`
		PunchPriority int    `json:"punchPriority"`
	}

	gConf.mtx.RLock()
	configs := make([]AppConfig, 0, len(gConf.Apps))
	for _, a := range gConf.Apps {
		configs = append(configs, *a)
	}
	gConf.mtx.RUnlock()

	out := make([]appView, 0, len(configs))
	for _, cfg := range configs {
		v := appView{
			AppName:       cfg.AppName,
			Protocol:      cfg.Protocol,
			SrcPort:       cfg.SrcPort,
			PeerNode:      cfg.PeerNode,
			DstHost:       cfg.DstHost,
			DstPort:       cfg.DstPort,
			Whitelist:     cfg.Whitelist,
			Enabled:       cfg.Enabled != 0,
			ForceRelay:    cfg.ForceRelay != 0,
			RelayNode:     cfg.RelayNode,
			Error:         cfg.errMsg,
			PeerNatType:   cfg.peerNatType,
			PeerIP:        cfg.peerIP,
			PunchPriority: cfg.PunchPriority,
		}
		if GNetwork != nil {
			if app := GNetwork.findApp(&cfg); app != nil {
				v.Active = app.IsActive()
				v.ConnectTime = app.ConnectTime().Local().Format("2006-01-02 15:04:05")
				v.RetryTime = app.RetryTime().Local().Format("2006-01-02 15:04:05")
				if t, idx := app.AvailableTunnel(); t != nil {
					v.LinkMode = t.linkModeWeb
					v.RelayNode = app.relayNode[idx]
					v.RelayMode = app.relayMode[idx]
				}
			}
		}
		out = append(out, v)
	}
	b, _ := json.Marshal(out)
	return string(b)
}

// IOSAddApp creates or replaces a port forward. The autorun loop picks it up
// within a second; runAll is invoked directly to shorten that to instantly.
func IOSAddApp(appJSON string) error {
	var cfg AppConfig
	if err := json.Unmarshal([]byte(appJSON), &cfg); err != nil {
		return fmt.Errorf("parse app: %w", err)
	}
	if cfg.SrcPort <= 0 || cfg.SrcPort > 65535 {
		return errors.New("srcPort out of range")
	}
	if cfg.Protocol == "" {
		cfg.Protocol = "tcp"
	}
	if cfg.DstHost == "" {
		cfg.DstHost = "127.0.0.1"
	}
	if cfg.PeerNode == "" {
		return errors.New("peerNode required")
	}
	if cfg.AppName == "" {
		cfg.AppName = fmt.Sprintf("%s-%d", cfg.PeerNode, cfg.SrcPort)
	}
	// Bind the listener to loopback unless the user explicitly widened it.
	if cfg.Whitelist == "" {
		cfg.Whitelist = "127.0.0.1"
	}
	cfg.Enabled = 1
	gConf.add(cfg, true)
	if GNetwork != nil && GNetwork.online {
		go GNetwork.runAll()
	}
	return nil
}

// IOSDeleteApp removes a port forward by its unique (protocol, srcPort) pair.
func IOSDeleteApp(protocol string, srcPort int) error {
	if protocol == "" {
		protocol = "tcp"
	}
	cfg := AppConfig{Protocol: protocol, SrcPort: srcPort}
	gConf.delete(cfg)
	if GNetwork != nil {
		GNetwork.DeleteApp(cfg)
	}
	return nil
}

// IOSSetAppEnabled toggles a port forward without deleting its config.
func IOSSetAppEnabled(protocol string, srcPort int, enabled bool) error {
	if protocol == "" {
		protocol = "tcp"
	}
	v := 0
	if enabled {
		v = 1
	}
	cfg := AppConfig{Protocol: protocol, SrcPort: srcPort, Enabled: v}
	gConf.switchApp(cfg, v)
	if !enabled && GNetwork != nil {
		GNetwork.DeleteApp(cfg)
	}
	if enabled && GNetwork != nil && GNetwork.online {
		go GNetwork.runAll()
	}
	return nil
}

// IOSSetNodeName renames the node. The console name wins on next login, so
// this is stored locally and reported as part of the normal ReportBasic push.
func IOSSetNodeName(name string) error {
	if len(name) < MinNodeNameLen {
		return fmt.Errorf("node name must be at least %d characters", MinNodeNameLen)
	}
	gConf.setNode(name)
	gConf.save()
	return nil
}

// IOSSetShareBandwidth sets the shared bandwidth in Mbps (0 disables sharing).
func IOSSetShareBandwidth(mbps int) error {
	if mbps < 0 {
		return errors.New("shareBandwidth must be >= 0")
	}
	gConf.setShareBandwidth(mbps)
	return nil
}

// IOSSetServerHost switches the control server, e.g. a self-hosted instance.
func IOSSetServerHost(host string, port int) error {
	if host == "" {
		return errors.New("serverHost required")
	}
	if port <= 0 || port > 65535 {
		return errors.New("serverPort out of range")
	}
	gConf.mtx.Lock()
	gConf.Network.ServerHost = host
	gConf.Network.ServerPort = port
	gConf.mtx.Unlock()
	gConf.save()
	return nil
}

// IOSLogTail returns the tail of the client log for the diagnostics screen.
func IOSLogTail(maxBytes int) string {
	if maxBytes <= 0 || maxBytes > 512*1024 {
		maxBytes = 64 * 1024
	}
	f, err := os.Open(filepath.Join("log", ProductName+".log"))
	if err != nil {
		return ""
	}
	defer f.Close()
	fi, err := f.Stat()
	if err != nil {
		return ""
	}
	size := fi.Size()
	offset := int64(0)
	if size > int64(maxBytes) {
		offset = size - int64(maxBytes)
	}
	if _, err = f.Seek(offset, 0); err != nil {
		return ""
	}
	buf := make([]byte, size-offset)
	n, _ := f.Read(buf)
	return string(buf[:n])
}

// IOSClearLog empties the client log for the diagnostics screen.
//
// The live file is truncated in place, never removed. The logger holds its
// descriptor open with O_APPEND, so unlinking the path would leave every later
// line going into an inode no reader can open again - and the next tail would
// come back empty forever, which reads as "logging stopped" rather than "the
// log was cleared". Truncating resets the end-of-file, and O_APPEND puts the
// next write back at 0.
//
// The rotated backup is removed outright: rotate() closed it, so nothing holds
// it open.
func IOSClearLog() error {
	dir := "log"
	live := filepath.Join(dir, ProductName+".log")
	if err := os.Truncate(live, 0); err != nil && !os.IsNotExist(err) {
		return err
	}
	if err := os.Remove(live + ".0"); err != nil && !os.IsNotExist(err) {
		return err
	}
	return nil
}

// IOSSetIPv6Translate turns the stateless ULA-to-IPv4 translation on or off.
//
// openp2p's SDWAN membership is IPv4-only, so an IPv6 packet for a peer ULA has
// nowhere to go without this. When disabled (the default) those packets are
// dropped in the tunnel and IPv6 is effectively unused.
func IOSSetIPv6Translate(enabled bool, prefix, localIPv4 string) error {
	if !enabled {
		return SetNAT46("", "", false)
	}
	if localIPv4 == "" {
		if GNetwork != nil && GNetwork.sdwan != nil && GNetwork.sdwan.virtualIP != nil {
			if ip := GNetwork.sdwan.virtualIP.IP; ip != nil {
				localIPv4 = ip.String()
			}
		}
	}
	if localIPv4 == "" {
		return errors.New("nat46: virtual IPv4 unknown (no SDWAN membership yet)")
	}
	return SetNAT46(prefix, localIPv4, true)
}

// ---- forward-only mode ---------------------------------------------------
//
// The App Store distribution of this client normally runs the core inside a
// Network Extension, which owns the tun interface. A provisioning profile that
// carries only one App ID cannot sign the extension target, and then the only
// way to ship something usable is to run the core *inside the app* and use it
// for port forwarding only (the app may listen on 127.0.0.1 without any
// entitlement). In that mode the SDWAN tun device must not be created at all,
// otherwise the core would try to push packets into a tunnel nobody drains.

var iosTunDisabled atomic.Bool

// IOSSetTunless disables tun creation (forward-only mode).
func IOSSetTunless(disabled bool) {
	iosTunDisabled.Store(disabled)
	if disabled {
		gLog.i("ios: tun disabled (forward-only mode)")
	} else {
		gLog.i("ios: tun enabled (vpn mode)")
	}
}

func iosTunIsDisabled() bool { return iosTunDisabled.Load() }
