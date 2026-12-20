package main

import (
	"context"
	"errors"
	"fmt"
	"net"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
	"time"

	pb "dev.shisheng.homoproxy/gateway/api/control"
	"dev.shisheng.homoproxy/gateway/internal/control"
	"dev.shisheng.homoproxy/gateway/internal/localpipe"
	"dev.shisheng.homoproxy/gateway/internal/peerauth"
	"dev.shisheng.homoproxy/gateway/internal/worker"
	"google.golang.org/grpc"
)

const (
	socketPath = "/var/run/dev.shisheng.homoproxy.gateway.sock"
	dataPath   = "/Library/Application Support/dev.shisheng.homoproxy"
)

// Only the approved launch daemon may own the system directory and IPC socket.
func privateDirectory(path string) error {
	if err := os.Mkdir(path, 0700); err != nil && !errors.Is(err, os.ErrExist) {
		return err
	}
	fi, err := os.Lstat(path)
	if err != nil {
		return err
	}
	sys, ok := fi.Sys().(*syscall.Stat_t)
	if !ok || sys.Uid != 0 || !fi.IsDir() || fi.Mode().Perm() != 0700 {
		return os.ErrPermission
	}
	return nil
}

func listen() (*net.UnixListener, error) {
	if info, err := os.Lstat(socketPath); err == nil {
		stat, ok := info.Sys().(*syscall.Stat_t)
		if !ok || stat.Uid != 0 || info.Mode()&os.ModeSocket == 0 {
			return nil, os.ErrPermission
		}
		if err = os.Remove(socketPath); err != nil {
			return nil, err
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}
	listener, err := net.ListenUnix("unix", &net.UnixAddr{Name: socketPath, Net: "unix"})
	if err != nil {
		return nil, err
	}
	// /var/run itself is root-owned. All new streams also pass audit-token
	// verification before gRPC sees any request or configuration.
	if err = os.Chmod(socketPath, 0666); err != nil {
		listener.Close()
		return nil, err
	}
	return listener, nil
}

func serve() error {
	if os.Geteuid() != 0 || os.Getuid() != 0 {
		return os.ErrPermission
	}
	syscall.Umask(0077)
	if err := privateDirectory(dataPath); err != nil {
		return err
	}
	lock, err := os.OpenFile(filepath.Join(dataPath, "instance"), os.O_CREATE|os.O_RDWR, 0600)
	if err != nil {
		return err
	}
	defer lock.Close()
	if err = syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		return err
	}
	controller, err := control.New(control.Storage{Dir: dataPath})
	if err != nil {
		return err
	}
	socket, err := listen()
	if err != nil {
		return err
	}
	defer socket.Close()
	// The Mac provider is optional. A missing or incorrectly signed
	// extension must not interrupt the household's DHCP service.
	if packets, err := localpipe.Listen(controller.ServeLocal); err == nil {
		defer packets.Close()
	} else {
		controller.DisableLocal()
	}
	ctx, cancel := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer cancel()
	opts := append(peerauth.Options(), grpc.MaxRecvMsgSize(4<<20), grpc.MaxSendMsgSize(12<<20),
		grpc.MaxConcurrentStreams(32), grpc.ConnectionTimeout(5*time.Second))
	rpc := grpc.NewServer(opts...)
	pb.RegisterGatewayServer(rpc, controller)
	terminated := make(chan struct{})
	go func() { controller.Run(ctx); close(terminated) }()
	go func() { <-ctx.Done(); rpc.Stop() }()
	err = rpc.Serve(socket)
	cancel()
	<-terminated
	if errors.Is(err, grpc.ErrServerStopped) {
		return nil
	}
	return err
}
func main() {
	if len(os.Args) != 2 {
		os.Exit(64)
	}
	switch os.Args[1] {
	case "--engine-worker":
		os.Exit(worker.Serve())
	case "--serve":
		if err := serve(); err != nil {
			fmt.Fprintln(os.Stderr, "HomoProxy could not initialize the gateway service")
			os.Exit(1)
		}
	default:
		os.Exit(64)
	}
}
