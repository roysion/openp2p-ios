//go:build ios
// +build ios

// Package iosapi is the only surface bound into Swift through gomobile.
//
// The bridge is deliberately tiny: three exported functions, two of them for
// the packet fast path and one JSON command channel. Fewer selectors means the
// generated Objective-C header cannot drift from what the Swift adapter
// expects, which matters because the generated names are not checked by any
// Swift compiler until the framework is built.
//
//	Call(request string) string        control plane, JSON in / JSON out
//	ReadPacket(timeoutMs int) []byte   core -> tunnel, one IP packet
//	WritePacket(data []byte) bool      tunnel -> core, one IP packet
package iosapi

import (
	"encoding/json"
	"fmt"

	core "openp2p/core"
)

type envelope struct {
	Op   string                     `json:"op"`
	Args map[string]json.RawMessage `json:"args"`
}

type reply struct {
	OK     bool            `json:"ok"`
	Error  string          `json:"error,omitempty"`
	Result json.RawMessage `json:"result,omitempty"`
}

// Call runs one control-plane command.
//
// Supported ops:
//
//	version | run | stop | state | status | apps |
//	addApp | deleteApp | setEnabled | setNodeName | setShareBandwidth |
//	setServer | log | sdwanConfig
func Call(request string) (out string) {
	defer func() {
		// A panic inside the core must not take the extension down silently:
		// report it as a command failure so the UI can show something.
		if r := recover(); r != nil {
			out = encode(reply{OK: false, Error: fmt.Sprintf("panic: %v", r)})
		}
	}()

	var env envelope
	if err := json.Unmarshal([]byte(request), &env); err != nil {
		return encode(reply{OK: false, Error: "bad request: " + err.Error()})
	}

	switch env.Op {
	case "version":
		return okString(core.IOSVersion())

	case "run":
		baseDir := argString(env, "baseDir")
		token := argString(env, "token")
		bw := argInt(env, "shareBandwidth", 10)
		logLevel := argInt(env, "logLevel", 1)
		nodeName := argString(env, "nodeName")
		if err := core.IOSRun(baseDir, token, nodeName, bw, logLevel); err != nil {
			return encode(reply{OK: false, Error: err.Error()})
		}
		return okNil()

	case "stop":
		core.IOSStop()
		return okNil()

	case "state":
		return okRaw(json.RawMessage(core.IOSState()))

	case "status":
		return okRaw(json.RawMessage(core.IOSStatusJSON()))

	case "apps":
		return okRaw(json.RawMessage(core.IOSAppsJSON()))

	case "addApp":
		var appJSON string
		if raw, ok := env.Args["app"]; ok {
			_ = json.Unmarshal(raw, &appJSON)
			if appJSON == "" {
				appJSON = string(raw) // accept an inline object too
			}
		}
		if err := core.IOSAddApp(appJSON); err != nil {
			return encode(reply{OK: false, Error: err.Error()})
		}
		return okNil()

	case "deleteApp":
		if err := core.IOSDeleteApp(argString(env, "protocol"), argInt(env, "srcPort", 0)); err != nil {
			return encode(reply{OK: false, Error: err.Error()})
		}
		return okNil()

	case "setEnabled":
		enabled := argBool(env, "enabled", true)
		if err := core.IOSSetAppEnabled(argString(env, "protocol"), argInt(env, "srcPort", 0), enabled); err != nil {
			return encode(reply{OK: false, Error: err.Error()})
		}
		return okNil()

	case "setNodeName":
		if err := core.IOSSetNodeName(argString(env, "name")); err != nil {
			return encode(reply{OK: false, Error: err.Error()})
		}
		return okNil()

	case "setShareBandwidth":
		if err := core.IOSSetShareBandwidth(argInt(env, "mbps", 10)); err != nil {
			return encode(reply{OK: false, Error: err.Error()})
		}
		return okNil()

	case "setServer":
		if err := core.IOSSetServerHost(argString(env, "host"), argInt(env, "port", 27183)); err != nil {
			return encode(reply{OK: false, Error: err.Error()})
		}
		return okNil()

	case "log":
		return okString(core.IOSLogTail(argInt(env, "maxBytes", 96*1024)))

	case "diag":
		return okString(core.IOSDiagJSON())

	case "clearLog":
		if err := core.IOSClearLog(); err != nil {
			return encode(reply{OK: false, Error: err.Error()})
		}
		return okNil()

	case "freeOSMemory":
		core.IOSFreeOSMemory()
		return okNil()

	case "setTunless":
		core.IOSSetTunless(argBool(env, "disabled", false))
		return okNil()

	case "setIPv6Translate":
		enabled := argBool(env, "enabled", false)
		if err := core.IOSSetIPv6Translate(enabled, argString(env, "prefix"), argString(env, "localIPv4")); err != nil {
			return encode(reply{OK: false, Error: err.Error()})
		}
		return okNil()

	case "sdwanConfig":
		timeout := argInt(env, "timeoutMs", 3000)
		buf := make([]byte, 32*1024)
		n := core.IOSSDWANConfig(buf, timeout)
		if n <= 0 {
			return okString("")
		}
		return okString(string(buf[:n]))

	default:
		return encode(reply{OK: false, Error: "unknown op: " + env.Op})
	}
}

// ReadPacket blocks up to timeoutMs for one IP packet from the core.
// Returns an empty slice on timeout so Swift can poll cheaply.
func ReadPacket(timeoutMs int) []byte {
	buf := make([]byte, core.IOSMTU()+128)
	n := core.IOSWrite(buf, timeoutMs)
	if n <= 0 {
		return nil
	}
	return buf[:n]
}

// WritePacket hands one IP packet read from the tunnel to the core.
func WritePacket(data []byte) bool {
	return core.IOSRead(data, len(data))
}

// ---- argument helpers ----

func argString(env envelope, key string) string {
	raw, ok := env.Args[key]
	if !ok {
		return ""
	}
	var s string
	if err := json.Unmarshal(raw, &s); err != nil {
		return ""
	}
	return s
}

func argInt(env envelope, key string, fallback int) int {
	raw, ok := env.Args[key]
	if !ok {
		return fallback
	}
	var n int
	if err := json.Unmarshal(raw, &n); err != nil {
		return fallback
	}
	return n
}

func argBool(env envelope, key string, fallback bool) bool {
	raw, ok := env.Args[key]
	if !ok {
		return fallback
	}
	var b bool
	if err := json.Unmarshal(raw, &b); err != nil {
		return fallback
	}
	return b
}

// ---- reply helpers ----

func encode(r reply) string {
	b, err := json.Marshal(r)
	if err != nil {
		return `{"ok":false,"error":"encode failed"}`
	}
	return string(b)
}

func okNil() string { return `{"ok":true}` }

func okString(s string) string {
	b, _ := json.Marshal(s)
	return `{"ok":true,"result":` + string(b) + `}`
}

func okRaw(raw json.RawMessage) string {
	if len(raw) == 0 {
		return `{"ok":true,"result":null}`
	}
	return `{"ok":true,"result":` + string(raw) + `}`
}
