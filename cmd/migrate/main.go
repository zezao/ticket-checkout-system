// Command migrate applies database migrations and the development seed from
// inside the application image. It is intended for one-off ECS tasks.
package main

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"os"
	"strconv"

	"github.com/golang-migrate/migrate/v4"
	_ "github.com/golang-migrate/migrate/v4/database/postgres"
	"github.com/golang-migrate/migrate/v4/source/iofs"
	"github.com/jackc/pgx/v5"

	"github.com/zezao/ticket-checkout-system/migrations"
)

func main() {
	logger := slog.New(slog.NewJSONHandler(os.Stdout, nil))
	if err := run(context.Background(), logger, os.Args[1:]); err != nil {
		logger.Error("migrate failed", "error", err)
		os.Exit(1)
	}
}

func run(ctx context.Context, logger *slog.Logger, args []string) error {
	databaseURL := os.Getenv("DATABASE_URL")
	if databaseURL == "" {
		return errors.New("DATABASE_URL: required")
	}
	if len(args) == 0 {
		return errors.New("usage: migrate <up|down [steps]|version|seed>")
	}

	switch args[0] {
	case "up":
		m, err := newMigrator(databaseURL)
		if err != nil {
			return err
		}
		defer closeMigrator(logger, m)
		if err := m.Up(); err != nil && !errors.Is(err, migrate.ErrNoChange) {
			return fmt.Errorf("apply migrations: %w", err)
		}
		logger.Info("migrations applied")
		return nil

	case "down":
		steps := 1
		if len(args) > 1 {
			parsed, err := strconv.Atoi(args[1])
			if err != nil || parsed <= 0 {
				return fmt.Errorf("down steps: invalid %q", args[1])
			}
			steps = parsed
		}
		m, err := newMigrator(databaseURL)
		if err != nil {
			return err
		}
		defer closeMigrator(logger, m)
		if err := m.Steps(-steps); err != nil && !errors.Is(err, migrate.ErrNoChange) {
			return fmt.Errorf("revert migrations: %w", err)
		}
		logger.Info("migrations reverted", "steps", steps)
		return nil

	case "version":
		m, err := newMigrator(databaseURL)
		if err != nil {
			return err
		}
		defer closeMigrator(logger, m)
		version, dirty, err := m.Version()
		if errors.Is(err, migrate.ErrNilVersion) {
			logger.Info("no migrations applied")
			return nil
		}
		if err != nil {
			return fmt.Errorf("read migration version: %w", err)
		}
		logger.Info("migration version", "version", version, "dirty", dirty)
		return nil

	case "seed":
		conn, err := pgx.Connect(ctx, databaseURL)
		if err != nil {
			return fmt.Errorf("connect database: %w", err)
		}
		defer func() { _ = conn.Close(ctx) }()
		if _, err := conn.Exec(ctx, string(migrations.Seed), pgx.QueryExecModeSimpleProtocol); err != nil {
			return fmt.Errorf("apply seed: %w", err)
		}
		logger.Info("seed applied")
		return nil

	default:
		return fmt.Errorf("unknown command %q; usage: migrate <up|down [steps]|version|seed>", args[0])
	}
}

func newMigrator(databaseURL string) (*migrate.Migrate, error) {
	source, err := iofs.New(migrations.FS, ".")
	if err != nil {
		return nil, fmt.Errorf("load migrations: %w", err)
	}
	m, err := migrate.NewWithSourceInstance("iofs", source, databaseURL)
	if err != nil {
		return nil, fmt.Errorf("create migrator: %w", err)
	}
	return m, nil
}

func closeMigrator(logger *slog.Logger, m *migrate.Migrate) {
	if sourceErr, databaseErr := m.Close(); sourceErr != nil || databaseErr != nil {
		logger.Warn("close migrator", "source_error", sourceErr, "database_error", databaseErr)
	}
}
