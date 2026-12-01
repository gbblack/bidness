-- Catalogue writes. Soft deletes and restores take effect in search in the
-- same transaction.

-- name: DeleteWork :one
UPDATE works
SET deleted_at = NOW()
WHERE public_id = $1
  AND deleted_at IS NULL
RETURNING public_id, deleted_at;


-- name: DeleteWorks :many
UPDATE works
SET deleted_at = NOW()
WHERE public_id = ANY($1::UUID[])
  AND deleted_at IS NULL
RETURNING public_id, deleted_at;


-- name: RestoreWork :one
UPDATE works
SET deleted_at = NULL
WHERE public_id = $1
  AND deleted_at IS NOT NULL
RETURNING public_id;


-- name: DeleteEdition :one
-- Soft delete: the edition leaves search in the same transaction. Deleting a
-- work's original edition hides the whole work, as it has no title without it.
UPDATE editions
SET deleted_at = NOW()
WHERE public_id = $1
  AND deleted_at IS NULL
RETURNING public_id, deleted_at;


-- name: RestoreEdition :one
-- Undo a soft delete: the edition is searchable again on commit.
UPDATE editions
SET deleted_at = NULL
WHERE public_id = $1
  AND deleted_at IS NOT NULL
RETURNING public_id;
