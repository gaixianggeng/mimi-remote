// faketailcat 只在本机 Unix socket 上模拟受控 sidecar，不建立任何中继连接。
package main

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"flag"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"sync"
	"time"

	"github.com/gaixianggeng/mimi-remote/internal/config"
)

func main() {
	flags := flag.NewFlagSet("managed-host", flag.ExitOnError)
	stateDir := flags.String("state-dir", "", "")
	control := flags.String("control", "", "")
	relay := flags.String("derpmap-url", "", "")
	freeNode := flags.Bool("free-node", false, "")
	freeRelay := flags.String("free-derpmap-url", "", "")
	flags.String("target", "", "")
	flags.String("port", "", "")
	_ = flags.Parse(os.Args[2:])
	// 每次启动追加一行时间，供测试核对重启次数和间隔。
	recordStart(filepath.Join(*stateDir, "starts.log"))
	identityPath := filepath.Join(*stateDir, "host.private.json")
	identity, err := os.ReadFile(identityPath)
	if os.IsNotExist(err) {
		identity = []byte(newKey())
		must(config.WritePrivateFile(identityPath, identity))
	} else {
		must(err)
	}
	// 故意在生成新身份后失败，验证回滚不能只恢复 URL。
	failure, failureErr := os.ReadFile(filepath.Join(*stateDir, "fail-start-url"))
	if failureErr == nil && string(failure) == *relay {
		os.Exit(1)
	}
	// 模拟所有中继暂时不可达，验证回滚后的启动失败仍由退避重启接手。
	if _, err := os.Stat(filepath.Join(*stateDir, "fail-every-start")); err == nil {
		os.Exit(1)
	}
	// 模拟控制接口迟迟不就绪，验证等待就绪期间可以被取消。
	if _, err := os.Stat(filepath.Join(*stateDir, "hang-before-ready")); err == nil {
		select {}
	}
	address := "tailcat:test?relay=" + url.QueryEscape(*relay)
	must(config.WritePrivateFile(filepath.Join(*stateDir, "host.address"), []byte(address)))
	var clients []string
	if raw, err := os.ReadFile(filepath.Join(*stateDir, "clients.json")); err == nil {
		must(json.Unmarshal(raw, &clients))
	}
	status := map[string]any{
		"running": true, "address": address, "public_key": string(identity),
		"instance_id": newKey(), "paired_device_count": len(clients),
	}
	freeReady := *freeNode
	if _, err := os.Stat(filepath.Join(*stateDir, "free-node-unavailable")); err == nil {
		freeReady = false
	}
	if freeReady {
		// 免费节点的地址随身份变化，测试靠它核对切换模式后身份是否保留。
		freeIdentityPath := filepath.Join(*stateDir, "free.private.json")
		freeIdentity, err := os.ReadFile(freeIdentityPath)
		if os.IsNotExist(err) {
			freeIdentity = []byte(newKey())
			must(config.WritePrivateFile(freeIdentityPath, freeIdentity))
		} else {
			must(err)
		}
		status["free_address"] = "tailcat:free-" + string(freeIdentity) + "?relay=" + url.QueryEscape(*freeRelay)
	}
	var mu sync.Mutex
	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		defer mu.Unlock()
		switch r.URL.Path {
		case "/pair":
			status["pair_address"] = "tailcat:pair?relay=" + url.QueryEscape(*relay)
			status["pair_public_key"] = newKey()
			status["pair_expires_at"] = time.Now().Add(10 * time.Minute).UTC().Format(time.RFC3339Nano)
			if freeReady {
				status["free_pair_address"] = "tailcat:free-pair?relay=" + url.QueryEscape(*freeRelay)
			}
		case "/managed-clients":
			var body struct {
				PublicKeys []string `json:"public_keys"`
			}
			must(json.NewDecoder(r.Body).Decode(&body))
			status["paired_device_count"] = len(clients) + len(body.PublicKeys)
		case "/allow":
			var body struct {
				PublicKey string `json:"public_key"`
			}
			must(json.NewDecoder(r.Body).Decode(&body))
			clients = append(clients, body.PublicKey)
			encoded, err := json.Marshal(clients)
			must(err)
			must(config.WritePrivateFile(filepath.Join(*stateDir, "clients.json"), encoded))
			status["paired_device_count"] = len(clients)
		case "/shutdown":
			time.AfterFunc(10*time.Millisecond, func() { os.Exit(0) })
		case "/status", "/reset":
		default:
			w.WriteHeader(http.StatusNotFound)
			return
		}
		must(json.NewEncoder(w).Encode(status))
	})
	listener, err := net.Listen("unix", *control)
	must(err)
	must(http.Serve(listener, handler))
}

func recordStart(path string) {
	file, err := os.OpenFile(path, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600)
	must(err)
	defer file.Close()
	_, err = file.WriteString(time.Now().UTC().Format(time.RFC3339Nano) + "\n")
	must(err)
}

func newKey() string {
	var key [32]byte
	_, err := rand.Read(key[:])
	must(err)
	return "nodekey:" + hex.EncodeToString(key[:])
}

func must(err error) {
	if err != nil {
		panic(err)
	}
}
