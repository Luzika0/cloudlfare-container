package main

import (
	"bufio"
	"crypto/rand"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/gorilla/websocket"
)

const (
	listenAddress = ":8080"
	maxWSMessage  = 16 * 1024 * 1024
)

var upgrader = websocket.Upgrader{
	ReadBufferSize:  4096,
	WriteBufferSize: 4096,
	CheckOrigin:     func(_ *http.Request) bool { return true },
}

type vlessRequest struct {
	version byte
	uuid    string
	host    string
	port    uint16
	command byte
}

type accountConfig struct {
	ID         string `json:"id"`
	Name       string `json:"name"`
	UUID       string `json:"uuid"`
	Enabled    bool   `json:"enabled"`
	MaxDevices int    `json:"maxDevices"`
}

type accountRuntime struct {
	config   accountConfig
	active   int
	upload   uint64
	download uint64
}

type serverState struct {
	mu          sync.Mutex
	users       map[string]*accountRuntime
	controlHash []byte
	bootID      string
}

func newServerState(controlToken string) (*serverState, error) {
	if strings.TrimSpace(controlToken) == "" {
		return nil, errors.New("CONTROL_TOKEN must be configured")
	}
	boot := make([]byte, 16)
	if _, err := rand.Read(boot); err != nil {
		return nil, fmt.Errorf("generate boot ID: %w", err)
	}
	return &serverState{
		users:       make(map[string]*accountRuntime),
		controlHash: []byte(controlToken),
		bootID:      hex.EncodeToString(boot),
	}, nil
}

func parseUUID(value string) ([]byte, error) {
	compact := strings.ReplaceAll(strings.TrimSpace(value), "-", "")
	decoded, err := hex.DecodeString(compact)
	if err != nil || len(decoded) != 16 {
		return nil, errors.New("UUID must be a valid 16-byte UUID")
	}
	return decoded, nil
}

func normalizeUUID(value string) (string, error) {
	decoded, err := parseUUID(value)
	if err != nil {
		return "", err
	}
	hexValue := hex.EncodeToString(decoded)
	return hexValue[0:8] + "-" + hexValue[8:12] + "-" + hexValue[12:16] + "-" + hexValue[16:20] + "-" + hexValue[20:32], nil
}

func (s *serverState) applyConfig(configs []accountConfig) error {
	next := make(map[string]*accountRuntime, len(configs))
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, config := range configs {
		uuid, err := normalizeUUID(config.UUID)
		if err != nil {
			return fmt.Errorf("account %q: %w", config.Name, err)
		}
		if config.ID == "" || config.Name == "" {
			return errors.New("each account requires an ID and name")
		}
		if config.MaxDevices < 1 {
			config.MaxDevices = 1
		}
		config.UUID = uuid
		if _, exists := next[uuid]; exists {
			return errors.New("duplicate UUID in account configuration")
		}
		if old := s.users[uuid]; old != nil {
			old.config = config
			next[uuid] = old
		} else {
			next[uuid] = &accountRuntime{config: config}
		}
	}
	s.users = next
	return nil
}

func (s *serverState) acquire(uuid string) (*accountRuntime, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	user := s.users[uuid]
	if user == nil || !user.config.Enabled {
		return nil, errors.New("account disabled or not found")
	}
	if user.active >= user.config.MaxDevices {
		return nil, errors.New("device limit reached")
	}
	user.active++
	return user, nil
}

func (s *serverState) release(user *accountRuntime) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if user.active > 0 {
		user.active--
	}
}

func (s *serverState) addUsage(user *accountRuntime, upload, download uint64) {
	s.mu.Lock()
	user.upload += upload
	user.download += download
	s.mu.Unlock()
}

func (s *serverState) stats() map[string]any {
	s.mu.Lock()
	defer s.mu.Unlock()
	users := make(map[string]map[string]any, len(s.users))
	for uuid, user := range s.users {
		users[uuid] = map[string]any{
			"upload": user.upload, "download": user.download, "active": user.active,
		}
	}
	return map[string]any{"bootId": s.bootID, "users": users}
}

func readVLESSRequest(reader *bufio.Reader) (vlessRequest, error) {
	var request vlessRequest
	version, err := reader.ReadByte()
	if err != nil {
		return request, fmt.Errorf("read VLESS version: %w", err)
	}
	request.version = version

	clientUUID := make([]byte, 16)
	if _, err := io.ReadFull(reader, clientUUID); err != nil {
		return request, fmt.Errorf("read VLESS UUID: %w", err)
	}
	request.uuid, _ = normalizeUUID(hex.EncodeToString(clientUUID))

	addonLength, err := reader.ReadByte()
	if err != nil {
		return request, fmt.Errorf("read VLESS addon length: %w", err)
	}
	if addonLength > 0 {
		if _, err := io.CopyN(io.Discard, reader, int64(addonLength)); err != nil {
			return request, fmt.Errorf("read VLESS addons: %w", err)
		}
	}

	command, err := reader.ReadByte()
	if err != nil {
		return request, fmt.Errorf("read VLESS command: %w", err)
	}
	if command != 1 && command != 2 {
		return request, fmt.Errorf("unsupported VLESS command %d", command)
	}
	request.command = command

	var portBytes [2]byte
	if _, err := io.ReadFull(reader, portBytes[:]); err != nil {
		return request, fmt.Errorf("read destination port: %w", err)
	}
	request.port = uint16(portBytes[0])<<8 | uint16(portBytes[1])
	if request.port == 0 {
		return request, errors.New("destination port cannot be zero")
	}

	addressType, err := reader.ReadByte()
	if err != nil {
		return request, fmt.Errorf("read destination address type: %w", err)
	}
	switch addressType {
	case 1:
		address := make([]byte, net.IPv4len)
		if _, err := io.ReadFull(reader, address); err != nil {
			return request, fmt.Errorf("read IPv4 address: %w", err)
		}
		request.host = net.IP(address).String()
	case 2:
		length, err := reader.ReadByte()
		if err != nil {
			return request, fmt.Errorf("read domain length: %w", err)
		}
		if length == 0 {
			return request, errors.New("destination domain cannot be empty")
		}
		domain := make([]byte, int(length))
		if _, err := io.ReadFull(reader, domain); err != nil {
			return request, fmt.Errorf("read destination domain: %w", err)
		}
		request.host = string(domain)
	case 3:
		address := make([]byte, net.IPv6len)
		if _, err := io.ReadFull(reader, address); err != nil {
			return request, fmt.Errorf("read IPv6 address: %w", err)
		}
		request.host = net.IP(address).String()
	default:
		return request, fmt.Errorf("unsupported VLESS address type %d", addressType)
	}
	return request, nil
}

type websocketStream struct {
	conn    *websocket.Conn
	reader  io.Reader
	writeMu sync.Mutex
}

func (s *websocketStream) Read(p []byte) (int, error) {
	for {
		if s.reader == nil {
			messageType, reader, err := s.conn.NextReader()
			if err != nil {
				return 0, err
			}
			if messageType != websocket.BinaryMessage {
				continue
			}
			s.reader = reader
		}
		n, err := s.reader.Read(p)
		if err == io.EOF {
			s.reader = nil
			if n > 0 {
				return n, nil
			}
			continue
		}
		return n, err
	}
}

func (s *websocketStream) Write(p []byte) (int, error) {
	s.writeMu.Lock()
	defer s.writeMu.Unlock()
	if err := s.conn.WriteMessage(websocket.BinaryMessage, p); err != nil {
		return 0, err
	}
	return len(p), nil
}

func (s *websocketStream) Close() error { return s.conn.Close() }

func (s *websocketStream) LocalAddr() net.Addr                { return dummyAddr("websocket-local") }
func (s *websocketStream) RemoteAddr() net.Addr               { return dummyAddr("websocket-remote") }
func (s *websocketStream) SetDeadline(t time.Time) error      { return s.conn.SetReadDeadline(t) }
func (s *websocketStream) SetReadDeadline(t time.Time) error  { return s.conn.SetReadDeadline(t) }
func (s *websocketStream) SetWriteDeadline(t time.Time) error { return s.conn.SetWriteDeadline(t) }

type dummyAddr string

func (a dummyAddr) Network() string { return "websocket" }
func (a dummyAddr) String() string  { return string(a) }

func (s *serverState) vlessHandler(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet || r.URL.Path != "/ws" {
		http.Error(w, "GET /ws required", http.StatusNotFound)
		return
	}
	ws, err := upgrader.Upgrade(w, r, nil)
	if err != nil {
		log.Printf("WebSocket upgrade failed: %v", err)
		return
	}
	defer ws.Close()
	ws.SetReadLimit(maxWSMessage)

	stream := &websocketStream{conn: ws}
	buffered := bufio.NewReader(stream)
	request, err := readVLESSRequest(buffered)
	if err != nil {
		log.Printf("Rejected VLESS request: %v", err)
		_ = ws.WriteControl(websocket.CloseMessage,
			websocket.FormatCloseMessage(websocket.ClosePolicyViolation, "invalid VLESS request"),
			time.Now().Add(time.Second))
		return
	}
	user, err := s.acquire(request.uuid)
	if err != nil {
		log.Printf("Rejected account %s: %v", request.uuid, err)
		_ = ws.WriteControl(websocket.CloseMessage,
			websocket.FormatCloseMessage(websocket.ClosePolicyViolation, err.Error()),
			time.Now().Add(time.Second))
		return
	}
	defer s.release(user)

	destination := net.JoinHostPort(request.host, strconv.Itoa(int(request.port)))
	if request.command == 1 {
		s.proxyTCP(stream, buffered, destination, user, request.version)
		return
	}
	s.proxyUDP(stream, buffered, destination, user, request.version)
}

func (s *serverState) proxyTCP(stream *websocketStream, buffered *bufio.Reader, destination string, user *accountRuntime, version byte) {
	dialer := net.Dialer{Timeout: 10 * time.Second, KeepAlive: 30 * time.Second}
	upstream, err := dialer.Dial("tcp", destination)
	if err != nil {
		log.Printf("TCP dial to %s failed: %v", destination, err)
		return
	}
	defer upstream.Close()
	if _, err := stream.Write([]byte{version, 0}); err != nil {
		return
	}

	done := make(chan struct{}, 2)
	go func() {
		n, _ := io.Copy(upstream, buffered)
		s.addUsage(user, uint64(n), 0)
		if tcp, ok := upstream.(*net.TCPConn); ok {
			_ = tcp.CloseWrite()
		}
		done <- struct{}{}
	}()
	go func() {
		n, _ := io.Copy(stream, upstream)
		s.addUsage(user, 0, uint64(n))
		_ = stream.Close()
		done <- struct{}{}
	}()
	// Keep the account slot occupied until both proxy directions have stopped.
	// Closing both transports after the first direction exits unblocks the other.
	<-done
	_ = upstream.Close()
	_ = stream.Close()
	<-done
}

func (s *serverState) proxyUDP(stream *websocketStream, buffered *bufio.Reader, destination string, user *accountRuntime, version byte) {
	address, err := net.ResolveUDPAddr("udp", destination)
	if err != nil {
		log.Printf("Resolve UDP destination %s failed: %v", destination, err)
		return
	}
	upstream, err := net.DialUDP("udp", nil, address)
	if err != nil {
		log.Printf("UDP dial to %s failed: %v", destination, err)
		return
	}
	defer upstream.Close()
	if _, err := stream.Write([]byte{version, 0}); err != nil {
		return
	}

	done := make(chan struct{}, 2)
	go func() {
		for {
			var size [2]byte
			if _, err := io.ReadFull(buffered, size[:]); err != nil {
				break
			}
			length := int(size[0])<<8 | int(size[1])
			if length == 0 {
				continue
			}
			packet := make([]byte, length)
			if _, err := io.ReadFull(buffered, packet); err != nil {
				break
			}
			if _, err := upstream.Write(packet); err != nil {
				break
			}
			s.addUsage(user, uint64(length), 0)
		}
		done <- struct{}{}
	}()
	go func() {
		packet := make([]byte, 65535)
		for {
			_ = upstream.SetReadDeadline(time.Now().Add(90 * time.Second))
			n, err := upstream.Read(packet)
			if err != nil {
				break
			}
			if n > 65535 {
				continue
			}
			frame := make([]byte, 2+n)
			frame[0] = byte(n >> 8)
			frame[1] = byte(n)
			copy(frame[2:], packet[:n])
			if _, err := stream.Write(frame); err != nil {
				break
			}
			s.addUsage(user, 0, uint64(n))
		}
		done <- struct{}{}
	}()
	// Keep the account slot occupied until both proxy directions have stopped.
	// Closing both transports after the first direction exits unblocks the other.
	<-done
	_ = upstream.Close()
	_ = stream.Close()
	<-done
}

func (s *serverState) controlAuth(r *http.Request) bool {
	const prefix = "Bearer "
	value := strings.TrimSpace(r.Header.Get("Authorization"))
	if !strings.HasPrefix(value, prefix) {
		return false
	}
	provided := []byte(strings.TrimPrefix(value, prefix))
	return len(provided) == len(s.controlHash) && subtle.ConstantTimeCompare(provided, s.controlHash) == 1
}

func (s *serverState) internalHandler(w http.ResponseWriter, r *http.Request) {
	if !s.controlAuth(r) {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	switch r.URL.Path {
	case "/internal/config":
		if r.Method != http.MethodPut {
			http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
			return
		}
		r.Body = http.MaxBytesReader(w, r.Body, 1024*1024)
		var body struct {
			Users []accountConfig `json:"users"`
		}
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
			http.Error(w, "invalid config", http.StatusBadRequest)
			return
		}
		if err := s.applyConfig(body.Users); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "users": len(body.Users)})
	case "/internal/stats":
		if r.Method != http.MethodGet {
			http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
			return
		}
		_ = json.NewEncoder(w).Encode(s.stats())
	default:
		http.NotFound(w, r)
	}
}

func main() {
	state, err := newServerState(os.Getenv("CONTROL_TOKEN"))
	if err != nil {
		log.Fatal(err)
	}
	mux := http.NewServeMux()
	mux.HandleFunc("/health", func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("ok"))
	})
	mux.HandleFunc("/ws", state.vlessHandler)
	mux.HandleFunc("/internal/", state.internalHandler)

	server := &http.Server{
		Addr:              listenAddress,
		Handler:           mux,
		ReadHeaderTimeout: 10 * time.Second,
	}
	stop := make(chan os.Signal, 1)
	signal.Notify(stop, syscall.SIGINT, syscall.SIGTERM)
	go func() {
		log.Printf("VLESS WebSocket server listening on %s", listenAddress)
		if err := server.ListenAndServe(); err != nil && err != http.ErrServerClosed {
			log.Fatalf("HTTP server failed: %v", err)
		}
	}()
	<-stop
	log.Println("Shutting down VLESS WebSocket server...")
	server.SetKeepAlivesEnabled(false)
	if err := server.Close(); err != nil {
		log.Printf("Server shutdown error: %v", err)
	}
}
