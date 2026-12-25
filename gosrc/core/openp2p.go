package openp2p

import (
	"fmt"
	"log"
	"math/rand"
	"os"
	"path/filepath"
	"strconv"
	"time"
)

var GNetwork *P2PNetwork

func Run() {
	rand.Seed(time.Now().UnixNano())
	baseDir := filepath.Dir(os.Args[0])
	os.Chdir(baseDir) // for system service
	gLog = NewLogger(baseDir, ProductName, LvDEBUG, 1024*1024, LogFile|LogConsole)
	if len(os.Args) > 1 {
		switch os.Args[1] {
		case "version", "-v", "--version":
			fmt.Println(OpenP2PVersion)
			return
		case "install":
			install()
			return
		case "uninstall":
			uninstall(true)
			return
		case "start":
			d := daemon{}
			err := d.Control("start", "", nil)
			if err != nil {
				log.Println("openp2p start error:", err)
				return
			}
			log.Println("openp2p start ok")
			return
		case "stop":
			d := daemon{}
			err := d.Control("stop", "", nil)
			if err != nil {
				log.Println("openp2p stop error:", err)
				return
			}
			log.Println("openp2p stop ok")
			return
		}
	} else {
		installByFilename()
	}
	parseParams("", "")
	gLog.i("openp2p start. version: %s", OpenP2PVersion)
	gLog.i("Contact: QQ group 16947733, Email openp2p.cn@gmail.com")

	if gConf.daemonMode {
		d := daemon{}
		d.run()
		return
	}

	gLog.i("node=%s, serverHost=%s, serverPort=%d", gConf.Network.Node, gConf.Network.ServerHost, gConf.Network.ServerPort)
	setFirewall()
	err := setRLimit()
	if err != nil {
		gLog.i("setRLimit error:%s", err)
	}
	P2PNetworkInstance()
	if ok := GNetwork.Connect(30000); !ok {
		gLog.e("P2PNetwork login error")
		return
	}
	// gLog.i("waiting for connection...")
	forever := make(chan bool)
	<-forever
}

// for Android app
// gomobile not support uint64 exported to java

func RunAsModule(baseDir string, token string, nodeName string, bw int, logLevel int) *P2PNetwork {
	rand.Seed(time.Now().UnixNano())
	os.Chdir(baseDir) // for system service
	gLog = NewLogger(baseDir, ProductName, LvINFO, 1024*1024, LogFile|LogConsole)
	// Step markers: if the host process dies before the first of these appears,
	// the failure is above the core. If it stops between two of them, that is
	// the exact call to look at - without them a dead extension leaves an empty
	// log file and no way to tell how far it got.
	gLog.i("ios: logger ready baseDir=%s pid=%d", baseDir, os.Getpid())

	parseParams("", "")
	gLog.i("ios: params parsed node=%s server=%s:%d", gConf.Network.Node, gConf.Network.ServerHost, gConf.Network.ServerPort)

	n, err := strconv.ParseUint(token, 10, 64)
	if err == nil && n > 0 {
		gConf.setToken(n)
	}
	if n <= 0 && gConf.Network.Token == 0 { // not input token
		gLog.e("ios: no token, refusing to start")
		return nil
	}
	// The node name decides which SDWAN entry this device is matched against on
	// the Swift side: `TunnelNetworking.build` looks the node up in the
	// membership list, so the name the interface is built from has to be the one
	// actually registered.
	//
	// Only adopt the profile's name when the core has none of its own. The server
	// appends a suffix when a name is taken (`localhost` -> `localhost-hF9JZUxi`)
	// and that suffixed name is what the console lists in the network; overwriting
	// it on every launch would rename the node out of its own network and leave
	// the SDWAN push returning `{"Nodes": null}`. A node that has never had a name
	// still records `os.Hostname()`, which is "localhost" in an app extension -
	// that is the value worth replacing.
	host, _ := os.Hostname()
	current := gConf.Network.Node
	if nodeName != "" && len(nodeName) >= MinNodeNameLen && (current == "" || current == host) {
		gConf.setNode(nodeName)
	}
	gLog.i("ios: node %q (profile %q host %q) id=%d", gConf.Network.Node, nodeName, host, gConf.nodeID())
	// gLog.setLevel(LogLevel(logLevel))
	gConf.setShareBandwidth(bw)
	gLog.i("openp2p start. version: %s", OpenP2PVersion)
	gLog.i("Contact: QQ group 16947733, Email openp2p.cn@gmail.com")
	gLog.i("node=%s, serverHost=%s, serverPort=%d", gConf.Network.Node, gConf.Network.ServerHost, gConf.Network.ServerPort)

	P2PNetworkInstance()
	gLog.i("ios: connecting to the control server")
	if ok := GNetwork.Connect(30000); !ok {
		gLog.e("P2PNetwork login error")
		return nil
	}
	gLog.i("ios: online")
	// gLog.i("waiting for connection...")
	return GNetwork
}

func RunCmd(cmd string) {
	rand.Seed(time.Now().UnixNano())
	baseDir := filepath.Dir(os.Args[0])
	os.Chdir(baseDir) // for system service
	gLog = NewLogger(baseDir, ProductName, LvINFO, 1024*1024, LogFile|LogConsole)

	parseParams("", cmd)
	setFirewall()
	err := setRLimit()
	if err != nil {
		gLog.i("setRLimit error:%s", err)
	}
	P2PNetworkInstance()
	if ok := GNetwork.Connect(30000); !ok {
		gLog.e("P2PNetwork login error")
		return
	}
	forever := make(chan bool)
	<-forever
}

func GetToken(baseDir string) string {
	os.Chdir(baseDir)
	gConf.load()
	return fmt.Sprintf("%d", gConf.Network.Token)
}

func SetToken(token string) {
	n, err := strconv.ParseUint(token, 10, 64)
	if err == nil && n > 0 {
		gConf.setToken(n)
		gConf.save()
	}
}

func Stop() {
	os.Exit(0)
}
