package main

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"sync"
	"syscall"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
	_ "github.com/marcboeker/go-duckdb"

	"battenbox.internal/internal/backoffsim"
	"battenbox.internal/internal/driftwatch"
	"battenbox.internal/internal/replayvault"
	"battenbox.internal/internal/tenantsieve"
	"battenbox.internal/internal/web"
)

type duckPool struct {
	baseDir string
	mu      sync.Mutex
	conns   map[string]*sql.DB
}

func newDuckPool(baseDir string) *duckPool {
	return &duckPool{
		baseDir: baseDir,
		conns:   make(map[string]*sql.DB),
	}
}

// OpenOrgDB opens or returns the per-organization DuckDB analytics file.
// Workaround for DuckDB cgo OOM spikes when large tenants scan multi-month logs.
func (p *duckPool) OpenOrgDB(ctx context.Context, orgID string) (*sql.DB, error) {
	p.mu.Lock()
	defer p.mu.Unlock()

	if db, ok := p.conns[orgID]; ok {
		return db, nil
	}
	if len(p.conns) >= 24 {
		// Evict an arbitrary handle to bound cgo buffer pool memory.
		for k, old := range p.conns {
			_ = old.Close()
			delete(p.conns, k)
			break
		}
	}

	dbPath := filepath.Join(p.baseDir, fmt.Sprintf("%s.duckdb", orgID))
	db, err := sql.Open("duckdb", dbPath)
	if err != nil {
		return nil, fmt.Errorf("open duckdb for %s: %w", orgID, err)
	}
	db.SetMaxOpenConns(2)

	pragmas := []string{
		"SET memory_limit='384MB'",
		"SET threads=2",
		"CREATE TABLE IF NOT EXISTS delivery_attempts (delivery_id VARCHAR, tenant_endpoint_id VARCHAR, status_code INTEGER, latency_ms INTEGER, attempted_at TIMESTAMP)",
	}
	for _, stmt := range pragmas {
		if _, err := db.ExecContext(ctx, stmt); err != nil {
			_ = db.Close()
			return nil, fmt.Errorf("init duckdb pragma %q: %w", stmt, err)
		}
	}

	p.conns[orgID] = db
	return db, nil
}

func (p *duckPool) CloseAll() {
	p.mu.Lock()
	defer p.mu.Unlock()
	for id, db := range p.conns {
		_ = db.Close()
		delete(p.conns, id)
	}
}

func main() {
	logger := slog.New(slog.NewJSONHandler(os.Stdout, &slog.HandlerOptions{Level: slog.LevelInfo}))
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	pgDSN := envOrDefault("DATABASE_URL", "postgres://battenbox:battenbox@localhost:5432/battenbox?sslmode=disable")
	pgPool, err := pgxpool.New(ctx, pgDSN)
	if err != nil {
		logger.Error("failed to connect postgres", "err", err)
		os.Exit(1)
	}
	defer pgPool.Close()

	duckDir := envOrDefault("BATTENBOX_DUCKDB_DIR", "/var/lib/battenbox/duckdb")
	if err := os.MkdirAll(duckDir, 0o750); err != nil {
		logger.Error("failed to create duckdb dir", "err", err)
		os.Exit(1)
	}
	ducks := newDuckPool(duckDir)
	defer ducks.CloseAll()

	drift := driftwatch.NewService(logger, os.Getenv("BATTENBOX_FF_PR_DRIFT_ALERTS") == "true")
	sieve := tenantsieve.NewAttributionEngine(pgPool, logger)
	sim := backoffsim.NewSimulator()
	vault, err := replayvault.NewS3Proxy(ctx, os.Getenv("BATTENBOX_FF_EU_REPLAY_VAULT") == "true")
	if err != nil {
		logger.Error("failed to init replay_vault s3 proxy", "err", err)
		os.Exit(1)
	}

	srvHandler := web.NewRouter(web.Deps{
		Logger: logger,
		PG:     pgPool,
		Ducks:  ducks,
		Drift:  drift,
		Sieve:  sieve,
		Sim:    sim,
		Vault:  vault,
	})

	addr := envOrDefault("BATTENBOX_LISTEN_ADDR", ":8080")
	srv := &http.Server{
		Addr:              addr,
		Handler:           srvHandler,
		ReadHeaderTimeout: 5 * time.Second,
	}

	go func() {
		logger.Info("battenboxd listening", "addr", addr)
		if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			logger.Error("http server error", "err", err)
			stop()
		}
	}()

	<-ctx.Done()
	shutCtx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	_ = srv.Shutdown(shutCtx)
	logger.Info("battenboxd shutdown complete")
}

func envOrDefault(key, fallback string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return fallback
}
