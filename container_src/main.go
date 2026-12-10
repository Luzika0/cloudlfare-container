package main

import (
	"bufio"
	"crypto/subtle"
	"encoding/hex"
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
	command byte
	host    string
	port    uint16
}

func parseUUID(value string) ([]byte, error) {
	compact := strings.ReplaceAll(strings.TrimSpace(value), "-", "")
	decoded, err := hex.DecodeString(compact)
	if err != nil || len(decoded) != 16 {
		return nil, errors.New("VLESS_UUID must be a valid 16-byte UUID")
	}
	return decoded, nil
}

// readVLESSRequest parses the VLESS request header and leaves any early
// application payload buffered for the upstream TCP connection.
func readVLESSRequest(reader *bufio.Reader, expectedUUID []byte) (vlessRequest, error) {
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
	if subtle.ConstantTimeCompare(clientUUID, expectedUUID) != 1 {
		return request, errors.New("invalid VLESS UUID")
	}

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
		return request, fmt.Errorf("unsupported VLESS command %d: TCP and UDP are supported", command)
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
	case 1: // IPv4
		address := make([]byte, net.IPv4len)
		if _, err := io.ReadFull(reader, address); err != nil {
			return request, fmt.Errorf("read IPv4 address: %w", err)
		}
		request.host = net.IP(address).String()
	case 2: // Domain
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
	case 3: // IPv6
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

// websocketStream adapts WebSocket binary messages to a continuous byte stream,
// which is the transport expected by the VLESS protocol.
type websocketStream struct {
	conn        *websocket.Conn
	reader      io.Reader
	writeMu     sync.Mutex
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

func (s *websocketStream) Close() error {
	return s.conn.Close()
}

func (s *websocketStream) LocalAddr() net.Addr                { return dummyAddr("websocket-local") }
func (s *websocketStream) RemoteAddr() net.Addr               { return dummyAddr("websocket-remote") }
func (s *websocketStream) SetDeadline(t time.Time) error      { return s.conn.SetReadDeadline(t) }
func (s *websocketStream) SetReadDeadline(t time.Time) error  { return s.conn.SetReadDeadline(t) }
func (s *websocketStream) SetWriteDeadline(t time.Time) error { return s.conn.SetWriteDeadline(t) }

type dummyAddr string

func (a dummyAddr) Network() string { return "websocket" }
func (a dummyAddr) String() string  { return string(a) }


// proxyUDP implements VLESS UDP-over-stream framing. Each client datagram is
// prefixed by a 2-byte big-endian length; UDP replies use the same framing.
func proxyUDP(stream *websocketStream, buffered *bufio.Reader, destination string) error {
	conn, err := net.DialTimeout("udp", destination, 10*time.Second)
	if err != nil {
		return fmt.Errorf("UDP dial to %s failed: %w", destination, err)
	}
	defer conn.Close()

	responsesDone := make(chan struct{})
	go func() {
		defer close(responsesDone)
		packet := make([]byte, 65535)
		for {
			_ = conn.SetReadDeadline(time.Now().Add(60 * time.Second))
			n, err := conn.Read(packet)
			if err != nil {
				if netErr, ok := err.(net.Error); ok && netErr.Timeout() {
					continue
				}
				return
			}
			if n == 0 || n > 65535 {
				continue
			}
			frame := make([]byte, 2+n)
			frame[0] = byte(n >> 8)
			frame[1] = byte(n)
			copy(frame[2:], packet[:n])
			if _, err := stream.Write(frame); err != nil {
				return
			}
		}
	}()

	for {
		var lengthBytes [2]byte
		if _, err := io.ReadFull(buffered, lengthBytes[:]); err != nil {
			_ = conn.Close()
			<-responsesDone
			return err
		}
		length := int(lengthBytes[0])<<8 | int(lengthBytes[1])
		if length == 0 {
			continue
		}
		packet := make([]byte, length)
		if _, err := io.ReadFull(buffered, packet); err != nil {
			_ = conn.Close()
			<-responsesDone
			return err
		}
		if _, err := conn.Write(packet); err != nil {
			_ = conn.Close()
			<-responsesDone
			return fmt.Errorf("UDP send failed: %w", err)
		}
	}
}

func vlessHandler(expectedUUID []byte) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet {
			http.Error(w, "GET required", http.StatusMethodNotAllowed)
			return
		}
		if r.URL.Path != "/ws" {
			http.NotFound(w, r)
			return
		}
		if r.Header.Get("Upgrade") != "websocket" {
			http.Error(w, "WebSocket upgrade required", http.StatusUpgradeRequired)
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
		request, err := readVLESSRequest(buffered, expectedUUID)
		if err != nil {
			log.Printf("Rejected VLESS request: %v", err)
			_ = ws.WriteControl(websocket.CloseMessage,
				websocket.FormatCloseMessage(websocket.ClosePolicyViolation, "invalid VLESS request"),
				time.Now().Add(time.Second))
			return
		}

		destination := net.JoinHostPort(request.host, strconv.Itoa(int(request.port)))
		if request.command == 2 {
			if _, err := stream.Write([]byte{request.version, 0}); err != nil {
				log.Printf("VLESS UDP response write failed: %v", err)
				return
			}
			if err := proxyUDP(stream, buffered, destination); err != nil && !errors.Is(err, io.EOF) {
				log.Printf("VLESS UDP session ended: %v", err)
			}
			return
		}
		dialer := net.Dialer{Timeout: 10 * time.Second, KeepAlive: 30 * time.Second}
		upstream, err := dialer.Dial("tcp", destination)
		if err != nil {
			log.Printf("TCP dial to %s failed: %v", destination, err)
			_ = ws.WriteControl(websocket.CloseMessage,
				websocket.FormatCloseMessage(websocket.CloseTryAgainLater, "upstream connection failed"),
				time.Now().Add(time.Second))
			return
		}
		defer upstream.Close()

		// VLESS response: request version followed by an empty addons section.
		if _, err := stream.Write([]byte{request.version, 0}); err != nil {
			log.Printf("VLESS response write failed: %v", err)
			return
		}

		copyDone := make(chan struct{}, 2)
		go func() {
			_, _ = io.Copy(upstream, buffered)
			if tcp, ok := upstream.(*net.TCPConn); ok {
				_ = tcp.CloseWrite()
			}
			copyDone <- struct{}{}
		}()
		go func() {
			_, _ = io.Copy(stream, upstream)
			_ = stream.Close()
			copyDone <- struct{}{}
		}()
		<-copyDone
	}
}

func newRouter(expectedUUID []byte) http.Handler {
	router := http.NewServeMux()
	router.HandleFunc("/health", func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("ok"))
	})
	router.HandleFunc("/ws", vlessHandler(expectedUUID))
	return router
}

func main() {
	uuid, err := parseUUID(os.Getenv("VLESS_UUID"))
	if err != nil {
		log.Fatal(err)
	}

	server := &http.Server{
		Addr:              listenAddress,
		Handler:           newRouter(uuid),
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
