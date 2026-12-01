-- Reads for the edition page, /editions/{public_id}. The work's authors come
-- from ListWorkAuthors (work_page.sql) using work_public_id.

-- name: GetEdition :one
SELECT
    public_id,
    work_public_id,
    based_on_public_id,
    title,
    subtitle,
    description,
    language,
    format,
    medium,
    edition_label,
    published_on,
    is_original,
    is_translation,
    created_at,
    last_modified
FROM edition_details
WHERE public_id = $1
  AND deleted_at IS NULL;


-- name: ListEditionCredits :many
-- Everyone credited on this edition (translator, narrator, publisher, ...),
-- grouped by role, each linking to their author or contributor page.
SELECT
    c.public_id,
    c.name,
    cr.role,
    r.label     AS role_label
FROM editions e
INNER JOIN credits cr
    ON cr.edition_id = e.id
   AND cr.deleted_at IS NULL
INNER JOIN credit_roles r
    ON r.code = cr.role
INNER JOIN contributors c
    ON c.id = cr.contributor_id
   AND c.deleted_at IS NULL
WHERE e.public_id = $1
  AND e.deleted_at IS NULL
ORDER BY r.label ASC, c.name ASC;
