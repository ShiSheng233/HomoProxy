// Package localpipe hands authenticated system extensions a private packet
// stream. No packet listener is bound to the network or the filesystem.
package localpipe

import (
	"errors"
	"io"
	"net"
	"sync"
)

const suffix = ".dev.shisheng.homoproxy.packets"

var errUnavailable = errors.New("本机代理通信服务不可用，请检查后台服务和扩展的签名")

// Listen only authenticates the XPC peer. The handler owns each connection
// and must validate the one-time ticket before accepting any IP packets.
// Close stops new handoffs and cancels XPC peers. Each handler still owns
// its stream and closes it on EOF or a failed authorization.
func Listen(accept func(net.Conn)) (io.Closer, error) {
	if accept == nil {
		return nil, errors.New("missing packet handler")
	}
	return listen(accept, start)
}

type launch func(func(net.Conn)) (func(), error)

func listen(accept func(net.Conn), start launch) (io.Closer, error) {
	l := &listener{accept: accept}
	stop, err := start(l.handoff)
	if err != nil {
		return nil, err
	}
	l.stop = sync.OnceFunc(stop)
	return l, nil
}

type listener struct {
	mu     sync.Mutex
	accept func(net.Conn)
	stop   func()
}

func (l *listener) handoff(conn net.Conn) {
	l.mu.Lock()
	accept := l.accept
	l.mu.Unlock()
	if accept == nil {
		_ = conn.Close()
		return
	}
	// Never perform the ticket exchange or forwarding on the XPC queue.
	go accept(conn)
}

func (l *listener) Close() error {
	l.mu.Lock()
	l.accept = nil
	l.mu.Unlock()
	l.stop()
	return nil
}

func serviceName(team string) (string, error) {
	if len(team) != 10 {
		return "", errUnavailable
	}
	for _, c := range team {
		if !(c >= 'A' && c <= 'Z' || c >= '0' && c <= '9') {
			return "", errUnavailable
		}
	}
	return team + suffix, nil
}
