package datastore

import (
	"context"
	"database/sql"
	"embed"
	"fmt"
)

//go:embed seed/*.json
var seedFS embed.FS

func SeedDBIfEmpty(
	ctx context.Context,
	db *sql.DB,
) error {
	var count int64
	if err := db.QueryRowContext(
		ctx,
		"SELECT COUNT(*) FROM works",
	).Scan(&count); err != nil {
		return fmt.Errorf("count works: %w", err)
	}
	if count > 0 {
		return nil
	}

	works, err := readSeedFile("works.json")
	if err != nil {
		return err
	}
	users, err := readSeedFile("users.json")
	if err != nil {
		return err
	}

	tx, err := db.BeginTx(ctx, nil)
	if err != nil {
		return fmt.Errorf("begin seed transaction: %w", err)
	}
	defer tx.Rollback()

	steps := []struct {
		name  string
		query string
		args  []any
	}{
		{"contributors", seedContributors, []any{works}},
		{"stage editions", seedStageEditions, []any{works}},
		{"works", seedWorks, nil},
		{"editions", seedEditions, nil},
		{"credits", seedCredits, []any{works}},
		{"users", seedUsers, []any{users}},
		{"credentials", seedCredentials, []any{users}},
	}

	for _, step := range steps {
		if _, err := tx.ExecContext(ctx, step.query, step.args...); err != nil {
			return fmt.Errorf("seed %s: %w", step.name, err)
		}
	}

	if err := tx.Commit(); err != nil {
		return fmt.Errorf("commit seed: %w", err)
	}

	return nil
}

func readSeedFile(name string) (string, error) {
	content, err := seedFS.ReadFile("seed/" + name)
	if err != nil {
		return "", fmt.Errorf("read seed/%s: %w", name, err)
	}
	return string(content), nil
}

const seedContributors = `
INSERT INTO contributors (public_id, name, bio)
SELECT DISTINCT ON (cr->'contributor'->>'public_id')
    (cr->'contributor'->>'public_id')::UUID,
    cr->'contributor'->>'name',
    cr->'contributor'->>'bio'
FROM jsonb_array_elements($1::JSONB) w
CROSS JOIN LATERAL jsonb_array_elements(w->'editions') e
CROSS JOIN LATERAL jsonb_array_elements(e->'credits') cr
ORDER BY cr->'contributor'->>'public_id';
`

const seedStageEditions = `
CREATE TEMP TABLE seed_editions ON COMMIT DROP AS
SELECT
    nextval(pg_get_serial_sequence('editions', 'id'))   AS id,
    (w->>'public_id')::UUID                             AS work_public_id,
    (e->>'public_id')::UUID                             AS public_id,
    COALESCE((e->>'original')::BOOLEAN, FALSE)          AS is_original,
    (e->>'based_on')::UUID                              AS based_on_public_id,
    e->>'format'                                        AS format,
    e->>'title'                                         AS title,
    e->>'subtitle'                                      AS subtitle,
    e->>'description'                                   AS description,
    e->>'language'                                      AS language,
    e->>'edition_label'                                 AS edition_label,
    (e->>'published_on')::DATE                          AS published_on
FROM jsonb_array_elements($1::JSONB) w
CROSS JOIN LATERAL jsonb_array_elements(w->'editions') e;
`

const seedWorks = `
INSERT INTO works (public_id, original_edition_id)
SELECT work_public_id, id
FROM seed_editions
WHERE is_original;
`

const seedEditions = `
INSERT INTO editions (
    id,
    public_id,
    work_id,
    based_on_edition_id,
    format,
    title,
    subtitle,
    description,
    language,
    edition_label,
    published_on
)
OVERRIDING SYSTEM VALUE
SELECT
    se.id,
    se.public_id,
    w.id,
    src.id,
    se.format,
    se.title,
    se.subtitle,
    se.description,
    se.language,
    se.edition_label,
    se.published_on
FROM seed_editions se
INNER JOIN works w
    ON w.public_id = se.work_public_id
LEFT JOIN seed_editions src
    ON src.public_id = se.based_on_public_id
ORDER BY se.is_original DESC, se.id;
`

const seedCredits = `
INSERT INTO credits (edition_id, contributor_id, role)
SELECT DISTINCT
    ed.id,
    c.id,
    cr->>'role'
FROM jsonb_array_elements($1::JSONB) w
CROSS JOIN LATERAL jsonb_array_elements(w->'editions') e
CROSS JOIN LATERAL jsonb_array_elements(e->'credits') cr
INNER JOIN editions ed
    ON ed.public_id = (e->>'public_id')::UUID
INNER JOIN contributors c
    ON c.public_id = (cr->'contributor'->>'public_id')::UUID;
`

const seedUsers = `
INSERT INTO private.users (public_id, email, display_name)
SELECT
    (u->>'public_id')::UUID,
    u->>'email',
    u->>'display_name'
FROM jsonb_array_elements($1::JSONB) u;
`

const seedCredentials = `
INSERT INTO private.credentials (user_id, password_hash)
SELECT
    pu.id,
    u->>'password_hash'
FROM jsonb_array_elements($1::JSONB) u
INNER JOIN private.users pu
    ON pu.public_id = (u->>'public_id')::UUID
WHERE u->>'password_hash' IS NOT NULL;
`
