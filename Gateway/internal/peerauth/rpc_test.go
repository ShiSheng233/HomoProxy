package peerauth

import (
	"context"
	"errors"
	"net"
	"os"
	"testing"

	"google.golang.org/grpc/credentials"
	"google.golang.org/grpc/metadata"
	"google.golang.org/grpc/peer"
)

// An empty UnixConn is only a type token here. No FD, Unix listener, system
// identity or console API is involved, including in the success path.
func TestAuthenticatedUserTracksForegroundSession(t *testing.T) {
	if options := Options(); len(options) != 1 || options[0] == nil {
		t.Fatal("missing server credentials")
	}
	socket := new(net.UnixConn)
	foreground := uint32(508)
	handshakes, checks := 0, 0
	creds := serverCredentials{
		authorize: func(c *net.UnixConn) (uint32, error) {
			if c != socket {
				t.Fatal("inspected a different connection")
			}
			handshakes++
			return 508, nil
		},
		console: func(uid uint32) bool {
			checks++
			return uid == foreground
		},
	}.Clone()
	conn, auth, err := creds.ServerHandshake(socket)
	if err != nil || conn != socket || auth == nil || auth.AuthType() != creds.Info().SecurityProtocol {
		t.Fatal("authorized Unix stream was not preserved")
	}
	if err := credentials.CheckSecurityLevel(auth, credentials.PrivacyAndIntegrity); err != nil {
		t.Fatal(err)
	}
	ctx := peer.NewContext(t.Context(), &peer.Peer{AuthInfo: auth})
	ctx = metadata.NewIncomingContext(ctx, metadata.Pairs("uid", "999"))
	for _, current := range []uint32{508, 509, 0, 508} {
		foreground = current
		uid, ok := User(ctx)
		if ok != (current == 508) || (ok && uid != 508) || (!ok && uid != 0) {
			t.Fatalf("incorrect session check for %d: uid=%d ok=%t", current, uid, ok)
		}
	}
	cancelled, cancel := context.WithCancel(ctx)
	cancel()
	if uid, ok := User(cancelled); ok || uid != 0 || checks != 4 || handshakes != 1 {
		t.Fatal("an active stream must revalidate its user for every delivery")
	}
}

func TestServerHandshakeRejectsInvalidClients(t *testing.T) {
	pipe, other := net.Pipe()
	defer pipe.Close()
	defer other.Close()
	var nilUnix *net.UnixConn
	socket := new(net.UnixConn)
	deny := func(c serverCredentials, conn net.Conn) {
		t.Helper()
		got, identity, err := c.ServerHandshake(conn)
		if got != nil || identity != nil || !errors.Is(err, os.ErrPermission) {
			t.Fatal("accepted unauthenticated client")
		}
	}
	creds := serverCredentials{
		authorize: func(*net.UnixConn) (uint32, error) {
			t.Fatal("attempted to inspect a non-Unix stream")
			return 508, nil
		},
		console: func(uint32) bool { return true },
	}
	deny(creds, nil)
	deny(creds, nilUnix)
	deny(creds, pipe)
	deny(serverCredentials{}, socket)
	for _, uid := range []uint32{0, ^uint32(0), ^uint32(1)} {
		creds.authorize = func(*net.UnixConn) (uint32, error) { return uid, nil }
		deny(creds, socket)
	}
	creds.authorize = func(*net.UnixConn) (uint32, error) { return 508, errors.New("failed signature") }
	deny(creds, socket)
	if conn, auth, err := creds.ClientHandshake(t.Context(), "ignored", pipe); conn != nil || auth != nil || err == nil {
		t.Fatal("server-only credentials accepted client mode")
	}
	if creds.OverrideServerName("ignored") == nil {
		t.Fatal("authority must not override a local identity")
	}
}

type imitation struct{}

func (imitation) AuthType() string { return localProtocol }

func TestUserRejectsUntrustedContext(t *testing.T) {
	var nilIdentity *clientIdentity
	ctx := metadata.NewIncomingContext(t.Context(), metadata.Pairs("uid", "508", "authorization", localProtocol))
	for _, candidate := range []context.Context{
		nil, ctx,
		peer.NewContext(ctx, nil),
		peer.NewContext(ctx, &peer.Peer{}),
		peer.NewContext(ctx, &peer.Peer{AuthInfo: imitation{}}),
		peer.NewContext(ctx, &peer.Peer{AuthInfo: nilIdentity}),
		peer.NewContext(ctx, &peer.Peer{AuthInfo: &clientIdentity{uid: 508}}),
		peer.NewContext(ctx, &peer.Peer{AuthInfo: &clientIdentity{console: func(uint32) bool { return true }}}),
	} {
		if uid, ok := User(candidate); uid != 0 || ok {
			t.Fatal("trusted missing or unverified credentials")
		}
	}
}
