package peerauth

import (
	"context"
	"errors"
	"net"
	"os"

	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials"
	"google.golang.org/grpc/peer"
)

const localProtocol = "homoproxy-unix"

// Options authenticates each accepted Unix stream before the gRPC server
// reads an HTTP/2 request. The Swift client sends no additional handshake.
func Options() []grpc.ServerOption {
	return []grpc.ServerOption{grpc.Creds(serverCredentials{
		authorize: Authorize,
		console:   ConsoleUser,
	})}
}

type serverCredentials struct {
	authorize func(*net.UnixConn) (uint32, error)
	console   func(uint32) bool
}

type clientIdentity struct {
	credentials.CommonAuthInfo
	uid     uint32
	console func(uint32) bool
}

func (*clientIdentity) AuthType() string { return localProtocol }

func (c serverCredentials) ServerHandshake(conn net.Conn) (net.Conn, credentials.AuthInfo, error) {
	local, ok := conn.(*net.UnixConn)
	if !ok || local == nil || c.authorize == nil || c.console == nil {
		return nil, nil, os.ErrPermission
	}
	uid, err := c.authorize(local)
	if err != nil || uid == 0 || uid >= ^uint32(1) {
		return nil, nil, os.ErrPermission
	}
	return local, &clientIdentity{
		// Matches gRPC-Go's local credentials for kernel-local Unix sockets.
		CommonAuthInfo: credentials.CommonAuthInfo{SecurityLevel: credentials.PrivacyAndIntegrity},
		uid:            uid,
		console:        c.console,
	}, nil
}

func (serverCredentials) ClientHandshake(context.Context, string, net.Conn) (net.Conn, credentials.AuthInfo, error) {
	return nil, nil, errors.ErrUnsupported
}

func (serverCredentials) Info() credentials.ProtocolInfo {
	return credentials.ProtocolInfo{SecurityProtocol: localProtocol}
}

func (c serverCredentials) Clone() credentials.TransportCredentials { return c }

func (serverCredentials) OverrideServerName(string) error { return errors.ErrUnsupported }

// User checks the active console session again on every call. The uid and
// verifier come only from the private handshake result, never RPC metadata.
// Call this before handling a unary RPC and before every streamed response.
func User(ctx context.Context) (uint32, bool) {
	if ctx == nil || ctx.Err() != nil {
		return 0, false
	}
	p, ok := peer.FromContext(ctx)
	if !ok || p == nil {
		return 0, false
	}
	id, ok := p.AuthInfo.(*clientIdentity)
	if !ok || id == nil || id.uid == 0 || id.uid >= ^uint32(1) || id.console == nil || !id.console(id.uid) {
		return 0, false
	}
	return id.uid, true
}
