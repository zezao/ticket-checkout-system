// Package migrations embeds the SQL migrations and development seed so ECS
// tasks can apply them from the application image without external files.
package migrations

import "embed"

// FS contains every migration and the seed used by the migrate command.
//
//go:embed *.sql seed/*.sql
var FS embed.FS

// Seed is the local development dataset, idempotent on re-run.
//
//go:embed seed/0001_seed.up.sql
var Seed []byte
