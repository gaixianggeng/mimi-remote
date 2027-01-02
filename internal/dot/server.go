package dot

import (
	"context"
	"errors"
	"net"
	"net/http"
	"sync"
	"time"
)

// Server owns a private MCP listener. The host HTTP router only gets Store.
type Server struct {
	Store   *Store
	cancel  context.CancelFunc
	http    *http.Server
	bridge  *Bridge
	workers sync.WaitGroup
}

func Start(parent context.Context, socket string, proxyPort int) (*Server, error) {
	listener, err := privateListener(socket)
	if err != nil {
		return nil, err
	}
	ctx, cancel := context.WithCancel(parent)
	store := NewStore()
	bridge := New(store, proxyPort)
	srv := &Server{Store: store, cancel: cancel, bridge: bridge, http: &http.Server{
		Handler: bridge, ReadHeaderTimeout: 5 * time.Second, ReadTimeout: 15 * time.Second,
		WriteTimeout: 25 * time.Second, IdleTimeout: 60 * time.Second, MaxHeaderBytes: 16384,
		BaseContext: func(net.Listener) context.Context { return ctx },
	}}
	srv.workers.Add(2)
	go func() {
		defer srv.workers.Done()
		if err := srv.http.Serve(listener); !errors.Is(err, http.ErrServerClosed) {
			cancel()
			bridge.Close()
		}
	}()
	go func() {
		defer srv.workers.Done()
		store.dispatch(ctx, bridge.Deliver)
	}()
	return srv, nil
}

func (s *Store) dispatch(ctx context.Context, send func(context.Context, string, string) error) {
	// Delivery can synchronously trigger an MCP read, so release the store lock
	// before any network I/O. One consumer preserves submission order.
	for {
		select {
		case <-ctx.Done():
			return
		case d := <-s.queue:
			s.mu.Lock()
			current := s.lookup(d.subID, d.ref) != nil
			s.mu.Unlock()
			if current && ctx.Err() == nil {
				s.delivered(d, send(ctx, d.subID, d.ref))
			}
		}
	}
}

func (s *Server) Close() {
	s.cancel()
	_ = s.http.Close()
	s.workers.Wait()
	s.bridge.Close()
}
