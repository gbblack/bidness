-- Reads for the author page, /authors/{public_id}.
--
-- An author is a contributor with an active 'author' credit on the original
-- edition of an active work.

-- name: GetAuthor :one
SELECT
    c.public_id,
    c.name,
    c.bio,
    COUNT(DISTINCT cd.work_id)  AS work_count,
    c.created_at,
    c.last_modified
FROM contributors c
INNER JOIN credit_details cd
    ON cd.contributor_id = c.id
   AND cd.role = 'author'
   AND cd.on_original
INNER JOIN works w
    ON w.id = cd.work_id
   AND w.deleted_at IS NULL
WHERE c.public_id = $1
  AND c.deleted_at IS NULL
GROUP BY c.id;


-- name: ListAuthorWorks :many
-- The works on an author page, newest first.
SELECT
    wd.public_id,
    wd.title,
    wd.subtitle,
    wd.original_language,
    wd.first_published_on
FROM contributors c
INNER JOIN credit_details cd
    ON cd.contributor_id = c.id
   AND cd.role = 'author'
   AND cd.on_original
INNER JOIN work_details wd
    ON wd.id = cd.work_id
WHERE c.public_id = $1
  AND c.deleted_at IS NULL
  AND wd.deleted_at IS NULL
ORDER BY wd.first_published_on DESC NULLS LAST, wd.title ASC;
