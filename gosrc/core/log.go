package openp2p

import (
	"io"
	"log"
	"os"
	"path/filepath"
	"runtime"
	"sync"
	"sync/atomic"
	"time"
)

type LogLevel int32

var gLog *logger

const (
	LvDev   LogLevel = -1
	LvDEBUG LogLevel = 0
	LvINFO  LogLevel = 1
	LvWARN  LogLevel = 2
	LvERROR LogLevel = 3
)

const logFileNames string = ".log"

var loglevel = map[LogLevel]string{
	LvDEBUG: "DEBUG",
	LvINFO:  "INFO",
	LvWARN:  "WARN",
	LvERROR: "ERROR",
	LvDev:   "Dev",
}

const (
	LogFile    = 1
	LogConsole = 1 << 1
)

type logger struct {
	logger           *log.Logger
	files            *os.File
	level            atomic.Int32
	logDir           string
	mtx              sync.Mutex
	lineEnding       string
	pid              int
	maxLogSize       atomic.Int64
	mode             int
	stdLogger        *log.Logger
	checkFileRunning bool
}

func NewLogger(path string, filePrefix string, level LogLevel, maxLogSize int64, mode int) *logger {
	logdir := filepath.Join(path, "log")
	logFilePath := filepath.Join(logdir, filePrefix+logFileNames)

	// A logging failure must never terminate the host process. This runs inside
	// an iOS Network Extension, where os.Exit kills the tunnel with no crash
	// report, no stopTunnel callback and no log file - the exact shape of a
	// connect that silently drops to "disconnected". Degrade to console output
	// instead and keep going.
	var f *os.File
	if mode&LogFile != 0 {
		if err := os.MkdirAll(logdir, 0755); err != nil {
			mode &^= LogFile
		} else if opened, err := os.OpenFile(logFilePath, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0644); err != nil {
			mode &^= LogFile
		} else {
			f = opened
		}
	}
	var fileOut io.Writer = io.Discard
	if f != nil {
		fileOut = f
	}
	stdLog := log.New(fileOut, "", log.LstdFlags|log.Lmicroseconds)
	le := "\n"
	if runtime.GOOS == "windows" {
		le = "\r\n"
	}
	pLog := &logger{logger: stdLog,
		files:      f,
		logDir:     logdir,
		lineEnding: le,
		pid:        os.Getpid(),
		mode:       mode,
		stdLogger:  log.New(os.Stdout, "", 0)}
	pLog.setMaxSize(maxLogSize)
	pLog.setLevel(level)
	pLog.stdLogger.SetFlags(log.LstdFlags | log.Lmicroseconds)
	go pLog.checkFile()
	return pLog
}

func (l *logger) setLevel(level LogLevel) {
	l.level.Store(int32(level))
}

func (l *logger) setMaxSize(size int64) {
	l.maxLogSize.Store(size)
}

func (l *logger) setMode(mode int) {
	l.mtx.Lock()
	defer l.mtx.Unlock()
	l.mode = mode
}

func (l *logger) close() {
	l.checkFileRunning = false
	if l.files != nil {
		l.files.Close()
	}
}

func (l *logger) checkFile() {
	if l.maxLogSize.Load() <= 0 {
		return
	}
	if l.files == nil {
		return
	}
	l.checkFileRunning = true
	ticker := time.NewTicker(time.Minute)
	defer ticker.Stop()
	for l.checkFileRunning {
		select {
		case <-ticker.C:
			f, e := l.files.Stat()
			if e != nil {
				continue
			}
			if f.Size() <= l.maxLogSize.Load() {
				continue
			}
			l.rotate(f.Name())
		case <-time.After(time.Second * 1):
		}

	}
}

// rotate is its own function so the write mutex is released on every path. It
// used to be unlocked only when reopening the file succeeded, so a single
// rotation failure froze the logger - and with it every goroutine that logs -
// for the rest of the process lifetime.
func (l *logger) rotate(fname string) {
	l.mtx.Lock()
	defer l.mtx.Unlock()
	if l.files != nil {
		l.files.Close()
	}
	backupPath := filepath.Join(l.logDir, fname+".0")
	if err := os.Remove(backupPath); err != nil && !os.IsNotExist(err) {
		log.Println("remove log backup error:", err)
	}
	if err := os.Rename(filepath.Join(l.logDir, fname), backupPath); err != nil {
		log.Println("rename log error:", err)
	}
	newFile, err := os.OpenFile(filepath.Join(l.logDir, fname), os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0644)
	if err != nil {
		// Keep logging somewhere: dropping to discard would silence the process.
		l.logger.SetOutput(io.Discard)
		l.files = nil
		return
	}
	l.logger.SetOutput(newFile)
	l.files = newFile
}

func (l *logger) Printf(level LogLevel, format string, params ...interface{}) {
	if level < LogLevel(l.level.Load()) {
		return
	}
	l.mtx.Lock()
	defer l.mtx.Unlock()

	pidAndLevel := []interface{}{l.pid, loglevel[level]}
	params = append(pidAndLevel, params...)
	if l.mode&LogFile != 0 {
		l.logger.Printf("%d %s "+format+l.lineEnding, params...)
	}
	if l.mode&LogConsole != 0 {
		l.stdLogger.Printf("%d %s "+format+l.lineEnding, params...)
	}
}

func (l *logger) Println(level LogLevel, params ...interface{}) {
	if level < LogLevel(l.level.Load()) {
		return
	}
	l.mtx.Lock()
	defer l.mtx.Unlock()
	pidAndLevel := []interface{}{l.pid, " ", loglevel[level], " "}
	params = append(pidAndLevel, params...)
	params = append(params, l.lineEnding)
	if l.mode&LogFile != 0 {
		l.logger.Print(params...)
	}
	if l.mode&LogConsole != 0 {
		l.stdLogger.Print(params...)
	}
}

func (l *logger) d(format string, params ...interface{}) {
	l.Printf(LvDEBUG, format, params...)
}

func (l *logger) i(format string, params ...interface{}) {
	l.Printf(LvINFO, format, params...)
}

func (l *logger) w(format string, params ...interface{}) {
	l.Printf(LvWARN, format, params...)
}

func (l *logger) e(format string, params ...interface{}) {
	l.Printf(LvERROR, format, params...)
}

func (l *logger) dev(format string, params ...interface{}) {
	l.Printf(LvDev, format, params...)
}

func InitForUnitTest(lv LogLevel) {
	baseDir := filepath.Dir(os.Args[0])
	os.Chdir(baseDir) // for system service
	gLog = NewLogger(baseDir, ProductName, lv, 1024*1024, LogFile|LogConsole)
}
