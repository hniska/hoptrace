package main

import (
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io"
	"math"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"time"
)

// hoptrace-agent --stdio --run-id <id> --run-dir <dir> --lease <s> --max-duration <s>
// It speaks the wire protocol on stdin and stdout. stderr is for log text only.

const agentVersion = "go-0.1.0"

func logf(format string, a ...any) {
	fmt.Fprintf(os.Stderr, "hoptrace-agent: "+format+"\n", a...)
}

func fail(code int, format string, a ...any) {
	logf(format, a...)
	os.Exit(code)
}

type options struct {
	runID       string
	runDir      string
	lease       float64
	maxDuration float64
}

func parseOptions(args []string) options {
	o := options{lease: 30, maxDuration: 86400}
	stdio := false
	i := 0
	value := func(name string) string {
		i++
		if i >= len(args) {
			fail(2, "missing value for %s", name)
		}
		return args[i]
	}
	number := func(name string) float64 {
		d, err := strconv.ParseFloat(value(name), 64)
		if err != nil || d <= 0 || math.IsInf(d, 0) || math.IsNaN(d) {
			fail(2, "bad value for %s", name)
		}
		return d
	}
	for ; i < len(args); i++ {
		switch a := args[i]; a {
		case "--stdio":
			stdio = true
		case "--run-id":
			o.runID = value(a)
		case "--run-dir":
			o.runDir = value(a) // Accepted. Not used.
		case "--lease":
			o.lease = number(a)
		case "--max-duration":
			o.maxDuration = number(a)
		default:
			fail(2, "unknown argument: %s", a)
		}
	}
	if !stdio {
		fail(2, "--stdio is required")
	}
	if o.runID == "" {
		fail(2, "--run-id is required")
	}
	if o.runDir == "" {
		fail(2, "--run-dir is required")
	}
	return o
}

func osName() string {
	if runtime.GOOS == "windows" {
		return "windows"
	}
	return runtime.GOOS
}

func archName() string {
	switch runtime.GOARCH {
	case "amd64":
		return "x86_64"
	case "arm64":
		return "aarch64"
	}
	return runtime.GOARCH
}

func binaryHash() string {
	p, err := os.Executable()
	if err != nil {
		return ""
	}
	f, err := os.Open(p)
	if err != nil {
		return ""
	}
	defer f.Close()
	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil {
		return ""
	}
	return hex.EncodeToString(h.Sum(nil))
}

// writePIDFile writes agent.pid in the run folder. The sweep of the app uses it: a folder
// with agent.pid and no live agent is a stopped run, a folder without it can be an upload
// that is in progress.
func writePIDFile(dir string) error {
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(dir, "agent.pid"), []byte(strconv.Itoa(os.Getpid())+"\n"), 0o600)
}

// writeAll writes all bytes to stdout. False for a broken pipe or another error.
func writeAll(b []byte) bool {
	for len(b) > 0 {
		n, err := os.Stdout.Write(b)
		if err != nil {
			return false
		}
		b = b[n:]
	}
	return true
}

func main() {
	if len(os.Args) > 1 && os.Args[1] == "--probe-test" {
		probeTest(os.Args[2:])
		return
	}
	o := parseOptions(os.Args[1:])
	if err := writePIDFile(o.runDir); err != nil {
		fail(1, "cannot write agent.pid: %v", err)
	}
	prober, err := newPlatformProber()
	if err != nil {
		fail(1, "cannot start probes: %v", err)
	}
	hash := binaryHash()
	if !writeAll([]byte(wireMagic)) {
		fail(1, "cannot write to stdout")
	}
	rt := newRuntime(o.runID, o.lease, o.maxDuration, systemClock{start: time.Now()}, prober, Info{
		AgentVersion: agentVersion, OS: osName(), Arch: archName(), PID: int32(os.Getpid()),
		ICMPPermitted: icmpPermittedPlatform(), BinarySHA256: hash,
	}, 4<<20, func(f Frame) bool { return writeAll(encodeFrame(f)) }, func() { os.Exit(0) })
	rt.run()

	// Reader goroutine: blocks on stdin.
	go func() {
		buf := make([]byte, 1<<16)
		for {
			n, err := os.Stdin.Read(buf)
			if n > 0 {
				rt.HandleInput(buf[:n])
			}
			if err != nil {
				break
			}
		}
		rt.InputEnded()
	}()

	// Timer loop. After the end starts, wait at most 3 s for the bye frame, then exit.
	ticks := 0
	for {
		time.Sleep(250 * time.Millisecond)
		rt.CheckTimers()
		if rt.isFinishing() {
			ticks++
			if ticks > 12 {
				os.Exit(0)
			}
		}
	}
}
