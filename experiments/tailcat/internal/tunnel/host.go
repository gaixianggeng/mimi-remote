package tunnel

import (
	"errors"
	"fmt"
	"net"
	"net/netip"
	"os"
	"sync/atomic"
	"time"

	"github.com/gaixianggeng/mimi-remote/experiments/tailcat/internal/privatefile"
	"github.com/tailscale/tailcat"
	"tailscale.com/tailcfg"
	"tailscale.com/types/key"
	"tailscale.com/wgengine/filter"
)

type HostConfig struct {
	TargetAddr        string
	RemotePort        uint16
	IdentityPath      string
	AddressPath       string
	AllowedClientKey  string
	AllowedClientKeys []string
	AllowAllClients   bool
	DERPMapURL        string
	Region            *tailcfg.DERPRegion
	// Events 接收脱敏后的连接事件，可为空。回调可能在 Tailcat 内部持锁时触发，不能阻塞。
	Events func(HostEvent)
}

type Host struct {
	server     *tailcat.Server
	address    tailcat.Addr
	public     string
	allowed    tailcat.KeySet
	restricted atomic.Bool
}

func StartHost(config HostConfig) (*Host, error) {
	if config.RemotePort == 0 {
		return nil, errors.New("远端端口不能为 0")
	}
	if err := requireLoopbackAddress(config.TargetAddr); err != nil {
		return nil, fmt.Errorf("agentd 目标地址：%w", err)
	}
	host := &Host{}
	clientKeys := append([]string(nil), config.AllowedClientKeys...)
	if config.AllowedClientKey != "" {
		clientKeys = append(clientKeys, config.AllowedClientKey)
	}
	for _, rawKey := range clientKeys {
		allowedClient, err := ParsePublicKey(rawKey)
		if err != nil {
			return nil, err
		}
		host.allowed.Add(allowedClient)
	}
	// 稳定地址未配对时拒绝所有客户端。临时配对节点可以显式开放连接。
	host.restricted.Store(!config.AllowAllClients || len(clientKeys) != 0)
	if err := privatefile.Check(config.AddressPath); err != nil && !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}
	privateKey, savedInfo, err := loadOrCreateHostIdentity(config.IdentityPath)
	if err != nil {
		return nil, err
	}

	server := &tailcat.Server{
		Key:            privateKey,
		Logf:           hostEventLogf(config.Events),
		AllowClient:    host.allowsClient,
		ServedTCPPorts: []filter.PortRange{{First: config.RemotePort, Last: config.RemotePort}},
		// Tailcat v0.6.0 起 Start 默认给地址生成随机 PSK，每次重启都会换新地址。
		// 已配对 iPad 持有的是无 PSK 地址，旧版客户端解析时还会静默忽略 PSK 字段，
		// 在协调好最低客户端版本和 PSK 持久化之前，稳定地址继续保持无 PSK 格式。
		DisablePresharedKey: true,
	}
	if savedInfo != nil {
		server.Region = savedInfo.Region[0]
	} else if config.Region != nil {
		server.Region = config.Region
	} else {
		server.DERPMapURL = config.DERPMapURL
	}
	server.OnTCP = func(port uint16) func(net.Conn) {
		if port != config.RemotePort {
			return nil
		}
		return func(tunnelConn net.Conn) {
			backendConn, err := net.DialTimeout("tcp", config.TargetAddr, 5*time.Second)
			if err != nil {
				emitHostEvent(config.Events, HostEvent{Name: HostEventBackendFailed})
				tunnelConn.Close()
				return
			}
			openedAt := time.Now()
			emitHostEvent(config.Events, HostEvent{Name: HostEventConnOpened})
			tailcat.ProxyConns(tunnelConn, backendConn)
			emitHostEvent(config.Events, HostEvent{Name: HostEventConnClosed, DurationMillis: time.Since(openedAt).Milliseconds()})
		}
	}

	if err := server.Start(); err != nil {
		return nil, fmt.Errorf("启动 Tailcat 服务端：%w", err)
	}
	address := server.TailcatAddr()
	if savedInfo == nil {
		if err := saveHostIdentity(config.IdentityPath, privateKey, address); err != nil {
			server.Close()
			return nil, err
		}
	}
	if err := privatefile.Write(config.AddressPath, []byte(string(address)+"\n")); err != nil {
		server.Close()
		return nil, fmt.Errorf("写入 Tailcat 地址：%w", err)
	}
	host.server = server
	host.address = address
	host.public = privateKey.Public().String()
	return host, nil
}

func emitHostEvent(emit func(HostEvent), event HostEvent) {
	if emit != nil {
		emit(event)
	}
}

func (h *Host) AddAllowedClient(rawKey string) error {
	if h == nil || h.server == nil {
		return errors.New("Tailcat 服务端未启动")
	}
	client, err := ParsePublicKey(rawKey)
	if err != nil {
		return err
	}
	h.allowed.Add(client)
	h.restricted.Store(true)
	return nil
}

func (h *Host) allowsClient(client key.NodePublic) bool {
	return !h.restricted.Load() || h.allowed.Contains(client)
}

func (h *Host) Address() string {
	return string(h.address)
}

// PublicKey 返回稳定主机身份中的公开部分。它可以进入配对二维码和控制面，
// 但私钥仍只保存在本机 0600 状态文件中。
func (h *Host) PublicKey() string {
	if h == nil {
		return ""
	}
	return h.public
}

func (h *Host) Close() error {
	if h == nil || h.server == nil {
		return nil
	}
	return h.server.Close()
}

func requireLoopbackAddress(address string) error {
	host, port, err := net.SplitHostPort(address)
	if err != nil {
		return fmt.Errorf("必须是 host:port：%w", err)
	}
	if port == "" {
		return errors.New("端口不能为空")
	}
	if host == "localhost" {
		return nil
	}
	ip, err := netip.ParseAddr(host)
	if err != nil || !ip.IsLoopback() {
		return errors.New("只允许 127.0.0.1、::1 或 localhost")
	}
	return nil
}
