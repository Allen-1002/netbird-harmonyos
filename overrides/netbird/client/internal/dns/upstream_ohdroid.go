//go:build android || nbohos

package dns

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/miekg/dns"
	log "github.com/sirupsen/logrus"

	"github.com/netbirdio/netbird/client/iface/wgbackend"
	"github.com/netbirdio/netbird/client/internal/peer"
	nbnet "github.com/netbirdio/netbird/client/net"
	"github.com/netbirdio/netbird/shared/management/domain"
)

type upstreamResolver struct {
	*upstreamResolverBase
	hostsDNSHolder *hostsDNSHolder
	wgIface        WGIface
}

// newUpstreamResolver in Android we need to distinguish the DNS servers to available through VPN or outside of VPN
// In case if the assigned DNS address is available only in the protected network then the resolver will time out at the
// first time, and we need to wait for a while to start to use again the proper DNS resolver.
func newUpstreamResolver(
	ctx context.Context,
	wgIface WGIface,
	statusRecorder *peer.Status,
	hostsDNSHolder *hostsDNSHolder,
	d domain.Domain,
) (*upstreamResolver, error) {
	upstreamResolverBase := newUpstreamResolverBase(ctx, statusRecorder, d)
	c := &upstreamResolver{
		upstreamResolverBase: upstreamResolverBase,
		hostsDNSHolder:       hostsDNSHolder,
		wgIface:              wgIface,
	}
	upstreamResolverBase.upstreamClient = c
	return c, nil
}

// exchange in case of Android if the upstream is a local resolver then we do not need to mark the socket as protected.
// In other case the DNS resolvation goes through the VPN, so we need to force to use the
func (u *upstreamResolver) exchange(ctx context.Context, upstream string, r *dns.Msg) (rm *dns.Msg, t time.Duration, err error) {
	// 鸿蒙：整个引擎进程被排除出隧道，“经 VPN”的查询实际不会进隧道。
	// 与 iOS 一致：上游地址被选中的路由（如出口节点 0.0.0.0/0）覆盖时，把 socket 绑到 VPN 网络，
	// 让查询经隧道由路由节点转发，避免本地运营商 DNS 污染/泄漏。
	if u.isRouted(upstream) {
		if rm, t, err := u.exchangeViaTunnel(ctx, upstream, r); err == nil {
			if !tunnelDNSLogged.Swap(true) {
				log.Infof("dns via tunnel: %s answered %s in %s", upstream, r.Question[0].Name, t)
			}
			return rm, t, nil
		} else {
			log.Warnf("dns via tunnel to %s failed: %v", upstream, err)
			return nil, t, err
		}
	}
	if u.isLocalResolver(upstream) {
		return u.exchangeWithoutVPN(ctx, upstream, r)
	} else {
		return u.exchangeWithinVPN(ctx, upstream, r)
	}
}

func (u *upstreamResolver) exchangeWithinVPN(ctx context.Context, upstream string, r *dns.Msg) (rm *dns.Msg, t time.Duration, err error) {
	upstreamExchangeClient := &dns.Client{
		Timeout: ClientTimeout,
	}
	return ExchangeWithFallback(ctx, upstreamExchangeClient, r, upstream)
}

// exchangeWithoutVPN protect the UDP socket by Android SDK to avoid to goes through the VPN
func (u *upstreamResolver) exchangeWithoutVPN(ctx context.Context, upstream string, r *dns.Msg) (rm *dns.Msg, t time.Duration, err error) {
	timeout := UpstreamTimeout
	if deadline, ok := ctx.Deadline(); ok {
		timeout = time.Until(deadline)
	}
	dialTimeout := timeout

	nbDialer := nbnet.NewDialer()

	dialer := &net.Dialer{
		Control: func(network, address string, c syscall.RawConn) error {
			return nbDialer.Control(network, address, c)
		},
		Timeout: dialTimeout,
	}

	upstreamExchangeClient := &dns.Client{
		Dialer:  dialer,
		Timeout: timeout,
	}

	return ExchangeWithFallback(ctx, upstreamExchangeClient, r, upstream)
}

func (u *upstreamResolver) isRouted(upstream string) bool {
	if u.selectedRoutes == nil {
		return false
	}
	ap, err := netip.ParseAddrPort(upstream)
	if err != nil || !ap.Addr().Unmap().Is4() {
		return false
	}
	routed, _ := haMapContains(u.selectedRoutes(), ap.Addr().Unmap())
	return routed
}

var tunnelDNSLogged atomic.Bool

// exchangeViaTunnel 把查询构造成 IP 包直接注入 WireGuard（见 wgbackend.TunExchangeUDP），
// 应答在写回隧道接口前被截获。仅 IPv4 上游。
func (u *upstreamResolver) exchangeViaTunnel(ctx context.Context, upstream string, r *dns.Msg) (*dns.Msg, time.Duration, error) {
	start := time.Now()
	ap, err := netip.ParseAddrPort(upstream)
	if err != nil {
		return nil, 0, err
	}
	if u.wgIface == nil {
		return nil, 0, errors.New("no wg interface")
	}
	src := u.wgIface.Address().IP
	timeout := UpstreamTimeout
	if deadline, ok := ctx.Deadline(); ok {
		timeout = time.Until(deadline)
	}
	q, err := r.Pack()
	if err != nil {
		return nil, 0, err
	}
	reply, err := wgbackend.TunExchangeUDP(netip.AddrPortFrom(src, 0), netip.AddrPortFrom(ap.Addr().Unmap(), ap.Port()), q, timeout)
	if err != nil {
		return nil, time.Since(start), err
	}
	rm := new(dns.Msg)
	if err := rm.Unpack(reply); err != nil {
		return nil, time.Since(start), fmt.Errorf("unpack dns reply: %w", err)
	}
	if rm.Id != r.Id {
		return nil, time.Since(start), errors.New("dns reply id mismatch")
	}
	return rm, time.Since(start), nil
}

func (u *upstreamResolver) isLocalResolver(upstream string) bool {
	if addrPort, err := netip.ParseAddrPort(upstream); err == nil {
		return u.hostsDNSHolder.contains(addrPort)
	}
	return false
}

func GetClientPrivate(_ privateClientIface, _ netip.Addr, dialTimeout time.Duration) (*dns.Client, error) {
	return &dns.Client{
		Timeout: dialTimeout,
		Net:     "udp",
	}, nil
}
