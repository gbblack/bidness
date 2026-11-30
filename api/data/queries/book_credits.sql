-- name: ListBookCreditsByProfile :many
SELECT
    b.public_id,
    b.title,
    b.description,
    bc.role,
    b.created_at
FROM book_details b
INNER JOIN book_credits bc
    ON bc.book_id = b.id
INNER JOIN profiles p
    ON p.id = bc.profile_id
WHERE p.public_id = $1
  AND p.deleted_at IS NULL
  AND bc.deleted_at IS NULL
  AND b.deleted_at IS NULL
ORDER BY b.title ASC, bc.role ASC;

-- name: ListBookCredits :many
SELECT
    p.public_id,
    p.kind,
    p.name,
    p.bio,
    bc.role
FROM profiles p
INNER JOIN book_credits bc
    ON bc.profile_id = p.id
INNER JOIN books b
    ON b.id = bc.book_id
WHERE b.public_id = $1
  AND b.deleted_at IS NULL
  AND bc.deleted_at IS NULL
  AND p.deleted_at IS NULL
ORDER BY bc.role ASC, p.name ASC;


-- name: AddBookCredit :one
INSERT INTO book_credits (
    profile_id,
    book_id,
    role
)
SELECT
    p.id,
    b.id,
    $3
FROM profiles p
CROSS JOIN books b
WHERE p.public_id = $1
  AND b.public_id = $2
  AND p.deleted_at IS NULL
  AND b.deleted_at IS NULL
RETURNING id, profile_id, book_id, role, created_at;


-- name: RemoveBookCredit :one
UPDATE book_credits
SET deleted_at = NOW()
WHERE profile_id = (
    SELECT id FROM profiles p WHERE p.public_id = $1
)
AND book_id = (
    SELECT id FROM books b WHERE b.public_id = $2
)
AND role = $3
AND deleted_at IS NULL
RETURNING id, deleted_at;


-- name: DeleteProfileBookCredits :execrows
UPDATE book_credits
SET deleted_at = NOW()
WHERE profile_id = (
    SELECT id FROM profiles p WHERE p.public_id = $1
)
AND deleted_at IS NULL;


-- name: DeleteBookCredits :execrows
UPDATE book_credits
SET deleted_at = NOW()
WHERE book_id = (
    SELECT id FROM books b WHERE b.public_id = $1
)
AND deleted_at IS NULL;
