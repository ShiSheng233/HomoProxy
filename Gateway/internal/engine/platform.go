package engine

import (
	"context"
	"errors"
	"net/netip"

	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/option"
	tun "github.com/sagernet/sing-tun"
	"github.com/sagernet/sing/common/logger"
)

var _ adapter.PlatformInterface = (*platform)(nil)

// platform supplies only the packet interface. Keep the core's own Darwin
// dialers, network monitoring and resolver. Neither the privileged gateway
// nor the system extension exposes shell, bridge or system proxy operations.
type platform struct {
	owner *Engine
	lan   *memoryTun
}

func (p *platform) Initialize(adapter.NetworkManager) error  { return nil }
func (p *platform) UsePlatformInterface() bool               { return true }
func (p *platform) UnderNetworkExtension() bool              { return p.owner != nil && p.owner.local }
func (p *platform) NetworkExtensionIncludeAllNetworks() bool { return false }
func (p *platform) UnderAppStore() bool                      { return false }

func (p *platform) OpenInterface(opts *tun.Options, _ option.TunPlatformOptions) (tun.Tun, error) {
	if p.owner == nil {
		return nil, errors.New("config validation cannot open a tunnel")
	}
	if p.owner.socket != nil {
		return p.owner.socket.open(opts)
	}
	opts.Name = "homoproxy-lan"
	if p.owner.local {
		opts.Name = "homoproxy-ne"
	}
	p.lan = newMemoryTun(opts, p.owner)
	return p.lan, nil
}

func (*platform) ProcessPlatformOptions(option.TunPlatformOptions) error { return nil }

func (*platform) UsePlatformAutoDetectInterfaceControl() bool { return false }
func (*platform) AutoDetectInterfaceControl(int) error        { return errors.ErrUnsupported }
func (*platform) UsePlatformDefaultInterfaceMonitor() bool    { return false }
func (*platform) CreateDefaultInterfaceMonitor(logger.Logger) tun.DefaultInterfaceMonitor {
	return nil
}
func (*platform) UsePlatformNetworkInterfaces() bool { return false }
func (*platform) NetworkInterfaces() ([]adapter.NetworkInterface, error) {
	return nil, errors.ErrUnsupported
}
func (*platform) MyInterfaceAddress() []netip.Addr { return nil }
func (*platform) ClearDNSCache()                   {}

func (*platform) UsePlatformWIFIMonitor() bool                    { return false }
func (*platform) RequestPermissionForWIFIState() error            { return errors.ErrUnsupported }
func (*platform) ReadWIFIState(context.Context) adapter.WIFIState { return adapter.WIFIState{} }
func (*platform) UsePlatformConnectionOwnerFinder() bool          { return false }
func (*platform) FindConnectionOwner(*adapter.FindConnectionOwnerRequest) (*adapter.ConnectionOwner, error) {
	return nil, errors.ErrUnsupported
}
func (*platform) UsePlatformNeighborResolver() bool { return false }
func (*platform) StartNeighborMonitor(adapter.NeighborUpdateListener) error {
	return errors.ErrUnsupported
}
func (*platform) CloseNeighborMonitor(adapter.NeighborUpdateListener) error { return nil }
func (*platform) UsePlatformNotification() bool                             { return false }
func (*platform) SendNotification(*adapter.Notification) error              { return errors.ErrUnsupported }
func (*platform) CancelNotification(string, int32) error                    { return errors.ErrUnsupported }
func (*platform) UsePlatformShell() bool                                    { return false }
func (*platform) CheckPlatformShell() error                                 { return errors.ErrUnsupported }
func (*platform) OpenShellSession(*adapter.PlatformUser, string, []string, string, int32, int32) (adapter.ShellSession, error) {
	return nil, errors.ErrUnsupported
}
func (*platform) LookupUser(string) (*adapter.PlatformUser, error) {
	return nil, errors.ErrUnsupported
}
func (*platform) LookupSFTPServer() (string, error)     { return "", errors.ErrUnsupported }
func (*platform) ReadSystemSSHHostKey() ([]byte, error) { return nil, errors.ErrUnsupported }
func (*platform) TailscaleHostname() string             { return "" }
func (*platform) UsePlatformBridge() bool               { return false }
func (*platform) CreateBridge(adapter.BridgeOptions) (adapter.BridgeSession, error) {
	return nil, errors.ErrUnsupported
}
