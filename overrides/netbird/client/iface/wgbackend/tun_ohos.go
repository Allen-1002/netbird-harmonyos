//go:build nbohos

package wgbackend

import (
	"crypto/rand"
	"encoding/binary"
	"errors"
	"fmt"
	"net/netip"
	"os"
	"sync"
	"sync/atomic"
	"time"

	"github.com/netbirdio/wireguard-go/tun"
	"golang.org/x/sys/unix"
)

// ohosTunName is reported to callers; HarmonyOS does not let sandboxed apps query it.
const ohosTunName = "tun0"

// pollSlice bounds how long a reader sits in poll(), so release() can take the
// read lock and close the fd without racing a concurrent syscall on a reused fd.
const pollSlice = 200

var ohosTunMTU atomic.Int32

func init() { ohosTunMTU.Store(1280) }

// SetOHOSTunMTU records the MTU the host configured on the VPN interface, since
// the interface MTU cannot be read back through ioctl from the app sandbox.
func SetOHOSTunMTU(mtu int) {
	if mtu > 0 {
		ohosTunMTU.Store(int32(mtu))
	}
}

// CreateUnmonitoredTUNFromFD wraps a HarmonyOS VPN fd. The sandbox rejects the
// TUNGETIFF/SIOCGIFMTU ioctls wireguard-go's NativeTun relies on, so this device
// does plain one-packet-per-syscall I/O without virtio headers.
var CreateUnmonitoredTUNFromFD = createOHOSTun

type ohosTun struct {
	fd        int
	mtu       int
	events    chan tun.Event
	closeOnce sync.Once
	fdOnce    sync.Once
	readMu    sync.Mutex
	writeMu   sync.Mutex
	released  atomic.Bool
	closed    chan struct{}
}

var liveTuns sync.Map // *ohosTun -> struct{}

// ReleaseOHOSTuns closes the fds of all live devices ahead of a swap. HarmonyOS
// cannot create a new VPN interface while the old fd is still open, whereas
// RenewableTUN only closes the old device after the new one is added. A released
// device drops writes and parks reads until RenewableTUN closes it.
func ReleaseOHOSTuns() {
	liveTuns.Range(func(k, _ any) bool {
		k.(*ohosTun).release()
		return true
	})
}

func (t *ohosTun) release() {
	t.released.Store(true)
	wakeReaders()
	t.closeFD()
}

// closeFD waits for in-flight syscalls (bounded by pollSlice) before closing.
func (t *ohosTun) closeFD() {
	t.fdOnce.Do(func() {
		t.readMu.Lock()
		t.writeMu.Lock()
		_ = unix.Close(t.fd)
		t.writeMu.Unlock()
		t.readMu.Unlock()
	})
}

func createOHOSTun(fd int) (tun.Device, string, error) {
	if err := unix.SetNonblock(fd, true); err != nil {
		return nil, "", err
	}
	if err := ensureWakePipe(); err != nil {
		return nil, "", err
	}
	t := &ohosTun{
		fd:     fd,
		mtu:    int(ohosTunMTU.Load()),
		events: make(chan tun.Event, 5),
		closed: make(chan struct{}),
	}
	liveTuns.Store(t, struct{}{})
	return t, ohosTunName, nil
}

func (t *ohosTun) File() *os.File           { return nil }
func (t *ohosTun) MTU() (int, error)        { return t.mtu, nil }
func (t *ohosTun) Name() (string, error)    { return ohosTunName, nil }
func (t *ohosTun) Events() <-chan tun.Event { return t.events }
func (t *ohosTun) BatchSize() int           { return 1 }

func (t *ohosTun) Read(bufs [][]byte, sizes []int, offset int) (int, error) {
	for {
		select {
		case pkt := <-injectCh:
			sizes[0] = copy(bufs[0][offset:], pkt)
			return 1, nil
		default:
		}
		if t.released.Load() {
			<-t.closed
			return 0, os.ErrClosed
		}

		t.readMu.Lock()
		if t.released.Load() {
			t.readMu.Unlock()
			continue
		}
		n, err := unix.Read(t.fd, bufs[0][offset:])
		if err == nil {
			t.readMu.Unlock()
			if n == 0 {
				return 0, os.ErrClosed
			}
			sizes[0] = n
			return 1, nil
		}
		if errors.Is(err, unix.EAGAIN) || errors.Is(err, unix.EINTR) {
			fds := []unix.PollFd{
				{Fd: int32(t.fd), Events: unix.POLLIN},
				{Fd: int32(wakeR), Events: unix.POLLIN},
			}
			_, _ = unix.Poll(fds, pollSlice)
			t.readMu.Unlock()
			if fds[1].Revents != 0 {
				drainWake()
			}
			continue
		}
		t.readMu.Unlock()
		if t.released.Load() {
			continue
		}
		if errors.Is(err, unix.EBADF) || errors.Is(err, unix.EBADFD) {
			return 0, os.ErrClosed
		}
		return 0, err
	}
}

func (t *ohosTun) Write(bufs [][]byte, offset int) (int, error) {
	t.writeMu.Lock()
	defer t.writeMu.Unlock()
	for i, buf := range bufs {
		pkt := buf[offset:]
		if deliverInjectedReply(pkt) {
			continue
		}
		if t.released.Load() {
			continue
		}
		for {
			_, err := unix.Write(t.fd, pkt)
			if err == nil {
				break
			}
			if errors.Is(err, unix.EINTR) {
				continue
			}
			if errors.Is(err, unix.EAGAIN) {
				// tun 队列满：丢弃该包，与内核 tun 行为一致
				break
			}
			if errors.Is(err, unix.EBADF) || errors.Is(err, unix.EBADFD) {
				return i, os.ErrClosed
			}
			return i, err
		}
	}
	return len(bufs), nil
}

func (t *ohosTun) Close() error {
	t.closeOnce.Do(func() {
		liveTuns.Delete(t)
		close(t.events)
		close(t.closed)
		t.released.Store(true)
		wakeReaders()
		t.closeFD()
	})
	return nil
}

// ---------------------------------------------------------------------------
// 进程内 UDP 交换：把本进程构造的 IP 包当作“从隧道接口读到的包”送进 WireGuard，
// 并在 WireGuard 往隧道接口写回时截获应答。
// 鸿蒙上整个引擎进程被排除出 VPN，需要“走隧道”的查询（如出口节点下的上游 DNS）
// 只能这样发出，效果与系统里其他应用的流量完全一致。

var (
	injectCh = make(chan []byte, 64)

	wakeOnce sync.Once
	wakeErr  error
	wakeR    int
	wakeW    int

	pendingReplies sync.Map // uint16 port -> chan []byte
)

func ensureWakePipe() error {
	wakeOnce.Do(func() {
		var p [2]int
		if err := unix.Pipe2(p[:], unix.O_NONBLOCK|unix.O_CLOEXEC); err != nil {
			wakeErr = err
			return
		}
		wakeR, wakeW = p[0], p[1]
	})
	return wakeErr
}

func wakeReaders() {
	if wakeErr == nil && wakeW > 0 {
		_, _ = unix.Write(wakeW, []byte{1})
	}
}

func drainWake() {
	var b [64]byte
	for {
		if n, err := unix.Read(wakeR, b[:]); n <= 0 || err != nil {
			return
		}
	}
}

func hasLiveTun() bool {
	found := false
	liveTuns.Range(func(k, _ any) bool {
		if !k.(*ohosTun).released.Load() {
			found = true
			return false
		}
		return true
	})
	return found
}

// TunExchangeUDP sends one UDP datagram from src to dst through the tunnel and
// returns the payload of the first reply addressed back to src. IPv4 only.
func TunExchangeUDP(src, dst netip.AddrPort, payload []byte, timeout time.Duration) ([]byte, error) {
	if !src.Addr().Is4() || !dst.Addr().Is4() {
		return nil, errors.New("tunnel exchange supports IPv4 only")
	}
	if !hasLiveTun() {
		return nil, errors.New("no live tunnel")
	}

	port, ch, err := reservePort()
	if err != nil {
		return nil, err
	}
	defer pendingReplies.Delete(port)

	pkt := buildUDP4(src.Addr(), port, dst.Addr(), dst.Port(), payload)
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	select {
	case injectCh <- pkt:
		wakeReaders()
	case <-timer.C:
		return nil, errors.New("tunnel inject queue full")
	}

	select {
	case reply := <-ch:
		return reply, nil
	case <-timer.C:
		return nil, fmt.Errorf("no reply from %s via tunnel within %s", dst, timeout)
	}
}

func reservePort() (uint16, chan []byte, error) {
	ch := make(chan []byte, 1)
	var b [2]byte
	for i := 0; i < 16; i++ {
		if _, err := rand.Read(b[:]); err != nil {
			return 0, nil, err
		}
		// 选一个不太可能与系统临时端口冲突的高位端口
		port := 50000 + binary.BigEndian.Uint16(b[:])%15000
		if _, loaded := pendingReplies.LoadOrStore(port, ch); !loaded {
			return port, ch, nil
		}
	}
	return 0, nil, errors.New("no free port for tunnel exchange")
}

// deliverInjectedReply hands an inbound IPv4/UDP packet to a waiting exchange.
func deliverInjectedReply(pkt []byte) bool {
	if len(pkt) < 28 || pkt[0]>>4 != 4 || pkt[9] != unix.IPPROTO_UDP {
		return false
	}
	ihl := int(pkt[0]&0x0f) * 4
	if ihl < 20 || len(pkt) < ihl+8 {
		return false
	}
	// 分片包不处理
	if binary.BigEndian.Uint16(pkt[6:8])&0x3fff != 0 {
		return false
	}
	dport := binary.BigEndian.Uint16(pkt[ihl+2 : ihl+4])
	v, ok := pendingReplies.Load(dport)
	if !ok {
		return false
	}
	ulen := int(binary.BigEndian.Uint16(pkt[ihl+4 : ihl+6]))
	end := ihl + ulen
	if ulen < 8 || end > len(pkt) {
		end = len(pkt)
	}
	reply := append([]byte(nil), pkt[ihl+8:end]...)
	select {
	case v.(chan []byte) <- reply:
	default:
	}
	return true
}

func buildUDP4(src netip.Addr, sport uint16, dst netip.Addr, dport uint16, payload []byte) []byte {
	total := 20 + 8 + len(payload)
	pkt := make([]byte, total)
	pkt[0] = 0x45
	binary.BigEndian.PutUint16(pkt[2:4], uint16(total))
	var id [2]byte
	_, _ = rand.Read(id[:])
	copy(pkt[4:6], id[:])
	pkt[8] = 64
	pkt[9] = unix.IPPROTO_UDP
	s4, d4 := src.As4(), dst.As4()
	copy(pkt[12:16], s4[:])
	copy(pkt[16:20], d4[:])
	binary.BigEndian.PutUint16(pkt[10:12], checksum(pkt[:20], 0))

	udp := pkt[20:]
	binary.BigEndian.PutUint16(udp[0:2], sport)
	binary.BigEndian.PutUint16(udp[2:4], dport)
	binary.BigEndian.PutUint16(udp[4:6], uint16(8+len(payload)))
	copy(udp[8:], payload)

	// 伪首部校验和
	var sum uint32
	sum += uint32(binary.BigEndian.Uint16(s4[0:2])) + uint32(binary.BigEndian.Uint16(s4[2:4]))
	sum += uint32(binary.BigEndian.Uint16(d4[0:2])) + uint32(binary.BigEndian.Uint16(d4[2:4]))
	sum += uint32(unix.IPPROTO_UDP) + uint32(len(udp))
	cs := checksum(udp, sum)
	if cs == 0 {
		cs = 0xffff
	}
	binary.BigEndian.PutUint16(udp[6:8], cs)
	return pkt
}

func checksum(b []byte, initial uint32) uint16 {
	sum := initial
	for i := 0; i+1 < len(b); i += 2 {
		sum += uint32(binary.BigEndian.Uint16(b[i : i+2]))
	}
	if len(b)%2 == 1 {
		sum += uint32(b[len(b)-1]) << 8
	}
	for sum>>16 != 0 {
		sum = (sum & 0xffff) + (sum >> 16)
	}
	return ^uint16(sum)
}
