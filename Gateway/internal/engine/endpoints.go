package engine

import (
	"errors"
	"net/url"
	"strconv"
	"strings"

	"github.com/sagernet/sing-box/option"
	"github.com/sagernet/tailscale/feature/buildfeatures"
)

// TailscaleDirectories is supplied only by the isolated worker. Neither
// location can be selected by a subscription or by an RPC request.
type TailscaleDirectories func(tag, controlURL string) (state, inbox string, err error)

func NewWorker(writePacket func([]byte) error, directories TailscaleDirectories) *Engine {
	e := New(writePacket)
	e.tailscaleDirs = directories
	return e
}

// Endpoint access is checked separately from the subscription's router.
func (p *platform) prepareEndpoints(opts *option.Options) error {
	if len(opts.Endpoints) == 0 {
		return nil
	}
	for i, ep := range opts.Endpoints {
		tag := ep.Tag
		if tag == "" {
			tag = strconv.Itoa(i)
		}
		if opts.Route != nil && redirectsPort(ep.Options, opts.Route.DefaultInterface) {
			return errors.New("endpoint overrides the selected interface")
		}
		switch v := ep.Options.(type) {
		case *option.WireGuardEndpointOptions:
			if v.System || v.ListenPort != 0 {
				return errors.New("WireGuard requires an outbound-only userspace endpoint")
			}
		case *option.TailscaleEndpointOptions:
			if v.SystemInterface || v.SystemInterfaceName != "" || v.SystemInterfaceMTU != 0 ||
				v.ListenPort != 0 || v.RelayServerPort != nil || len(v.RelayServerStaticEndpoints) != 0 ||
				v.SSHServer != nil && v.SSHServer.Enabled ||
				v.StateDirectory != "" || v.TaildropDirectory != "" {
				return errors.New("Tailscale requires a managed userspace endpoint")
			}
			if v.AdvertiseExitNode || len(v.AdvertiseRoutes) != 0 {
				p.publishes = true
			}
			// Check only constructs the core. It must not access the worker
			// filesystem, subscribe to status or start an authentication flow.
			if p.owner == nil {
				continue
			}
			if p.owner.tailscaleDirs == nil || buildfeatures.HasTaildrop ||
				buildfeatures.HasLogTail || buildfeatures.HasSSH || buildfeatures.HasPortMapper {
				return errors.New("Tailscale requires the private gateway worker")
			}
			state, inbox, err := p.owner.tailscaleDirs(tag, v.ControlURL)
			if err != nil || state == "" || inbox == "" || state == inbox {
				return errors.New("Tailscale private state unavailable")
			}
			// The upstream endpoint initializes this path even with Taildrop
			// omitted. The endpoint's private file manager denies all access.
			v.StateDirectory, v.TaildropDirectory = state, inbox
		default:
			return errors.New("unsupported endpoint")
		}
	}
	return nil
}

func tailscaleLoginURL(state, raw string) string {
	if state != "NeedsLogin" && state != "NoState" || len(raw) > 4096 || strings.ContainsAny(raw, " \t\r\n\\") {
		return ""
	}
	u, err := url.Parse(raw)
	if err == nil && u.Scheme == "https" && u.Hostname() != "" && u.User == nil {
		return raw
	}
	return ""
}
