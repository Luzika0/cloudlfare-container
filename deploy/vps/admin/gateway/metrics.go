package main

import (
	"encoding/json"
	"fmt"
	"github.com/gorilla/websocket"
	"net/http"

	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"time"
)

var upload, download atomic.Uint64

// Count VLESS commands, not host sockets (which include Docker and Caddy).
func command(frame []byte) uint32 {
	if len(frame) < 18 || len(frame) <= 18+int(frame[17]) {
		return 0
	}
	return uint32(frame[18+int(frame[17])])
}

func hostCPU(root string) (total, idle uint64, ok bool) {
	b, e := os.ReadFile(filepath.Join(root, "stat"))
	if e != nil {
		return
	}
	var user, nice, system, wait, irq, soft, steal uint64
	n, _ := fmt.Sscanf(string(b), "cpu %d %d %d %d %d %d %d %d", &user, &nice, &system, &idle, &wait, &irq, &soft, &steal)
	return user + nice + system + idle + wait + irq + soft + steal, idle + wait, n == 8
}

func hostStats(root string, m map[string]any) {
	b, _ := os.ReadFile(filepath.Join(root, "meminfo"))
	var total, available uint64
	for _, line := range strings.Split(string(b), "\n") {
		fmt.Sscanf(line, "MemTotal: %d", &total)
		fmt.Sscanf(line, "MemAvailable: %d", &available)
	}
	if total > 0 && available > 0 && available <= total {
		m["ramPct"] = 100 * float64(total-available) / float64(total)
	}
	b, _ = os.ReadFile(filepath.Join(root, "uptime"))
	var seconds float64
	if n, _ := fmt.Sscanf(string(b), "%f", &seconds); n == 1 {
		m["uptimeSec"] = int64(seconds)
	}
}

func reportMetrics() {
	const root = "/host/proc"
	path := filepath.Join(env("DATA_DIR", "/data"), "gateway-status.json")
	probe := websocket.Dialer{HandshakeTimeout: time.Second}
	prev, idle, valid := hostCPU(root)
	up, down, at := upload.Load(), download.Load(), time.Now()
	ticker := time.NewTicker(5 * time.Second)
	defer ticker.Stop()
	for range ticker.C {
		now := time.Now()
		seconds := now.Sub(at).Seconds()
		u, d := upload.Load(), download.Load()
		m := map[string]any{"uploadBps": float64(u-up) * 8 / seconds, "downloadBps": float64(d-down) * 8 / seconds, "engine": false, "sampledAt": now.Unix()}
		up, down, at = u, d, now
		total, i, ok := hostCPU(root)
		if valid && ok && total > prev && i >= idle && i-idle <= total-prev {
			m["cpuPct"] = 100 * (1 - float64(i-idle)/float64(total-prev))
		}
		prev, idle, valid = total, i, ok
		hostStats(root, m)
		var tcp, udp int
		sessionMu.RLock()
		for _, s := range sessions {
			switch s.command.Load() {
			case 1:
				tcp++
			case 2:
				udp++
			}
		}
		m["sessions"], m["tcp"], m["udp"] = len(sessions), tcp, udp
		sessionMu.RUnlock()
		start := time.Now()
		if conn, _, e := probe.Dial(upstreamURL, http.Header{"Host": []string{"container"}}); e == nil {
			m["engine"] = true
			m["engineConnectMs"] = float64(time.Since(start)) / float64(time.Millisecond)
			_ = conn.WriteControl(websocket.CloseMessage, websocket.FormatCloseMessage(1000, ""), time.Now().Add(time.Second))
			conn.Close()
		}
		if b, e := json.Marshal(m); e == nil && os.WriteFile(path+".tmp", b, 0600) == nil {
			_ = os.Rename(path+".tmp", path)
		}
	}
}
