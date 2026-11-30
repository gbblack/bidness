
-- name: GetProfile :one
SELECT
    public_id,
    kind,
    name,
    bio,
    website,
    created_at,
    last_modified
FROM profiles
WHERE public_id = $1
  AND deleted_at IS NULL;


-- name: ListProfiles :many
SELECT
    public_id,
    kind,
    name,
    bio,
    website,
    created_at,
    last_modified
FROM profiles
WHERE deleted_at IS NULL
ORDER BY created_at DESC, id DESC
LIMIT $1
OFFSET $2;


-- name: DeleteProfile :one
UPDATE profiles
SET deleted_at = NOW()
WHERE public_id = $1
  AND deleted_at IS NULL
RETURNING public_id, deleted_at;


-- name: DeleteProfiles :many
UPDATE profiles
SET deleted_at = NOW()
WHERE public_id = ANY($1::UUID[])
  AND deleted_at IS NULL
RETURNING public_id, deleted_at;


-- name: RestoreProfile :one
UPDATE profiles
SET deleted_at = NULL
WHERE public_id = $1
  AND deleted_at IS NOT NULL
RETURNING public_id;
