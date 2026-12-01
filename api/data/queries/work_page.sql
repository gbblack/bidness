-- Reads for the work page, /works/{public_id}. The header comes from the
-- original edition; the editions list links to each edition page.

-- name: GetWorkPage :one
-- Work page header: the original edition's details, its authors, and a
-- summary of the editions available, in one read.
SELECT
    wd.public_id,
    wd.original_edition_public_id,
    wd.title,
    wd.subtitle,
    wd.description,
    wd.original_language,
    wd.first_published_on,
    COALESCE((
        SELECT jsonb_agg(
                   jsonb_build_object('public_id', c.public_id, 'name', c.name)
                   ORDER BY c.name
               )
        FROM credit_details cd
        INNER JOIN contributors c
            ON c.id = cd.contributor_id
        WHERE cd.work_id = wd.id
          AND cd.role = 'author'
          AND cd.on_original
          AND c.deleted_at IS NULL
    ), '[]'::JSONB)                                     AS authors,
    (SELECT COUNT(*) FROM editions e
     WHERE e.work_id = wd.id AND e.deleted_at IS NULL)  AS edition_count,
    (SELECT array_agg(DISTINCT e.language) FROM editions e
     WHERE e.work_id = wd.id AND e.deleted_at IS NULL)::VARCHAR[]  AS languages,
    (SELECT array_agg(DISTINCT e.format) FROM editions e
     WHERE e.work_id = wd.id AND e.deleted_at IS NULL)::VARCHAR[]  AS formats
FROM work_details wd
WHERE wd.public_id = $1
  AND wd.deleted_at IS NULL;


-- name: ListWorkAuthors :many
SELECT
    c.public_id,
    c.name
FROM works w
INNER JOIN credit_details cd
    ON cd.work_id = w.id
   AND cd.role = 'author'
   AND cd.on_original
INNER JOIN contributors c
    ON c.id = cd.contributor_id
WHERE w.public_id = $1
  AND w.deleted_at IS NULL
  AND c.deleted_at IS NULL
ORDER BY c.name ASC;


-- name: ListWorkEditions :many
SELECT
    ed.public_id,
    ed.based_on_public_id,
    ed.title,
    ed.subtitle,
    ed.description,
    ed.language,
    ed.format,
    ed.medium,
    ed.edition_label,
    ed.published_on,
    ed.is_original,
    ed.is_translation
FROM edition_details ed
INNER JOIN works w
    ON w.id = ed.work_id
WHERE w.public_id = sqlc.arg(work_public_id)
  AND w.deleted_at IS NULL
  AND ed.deleted_at IS NULL
  AND (sqlc.narg(language)::VARCHAR IS NULL OR ed.language = sqlc.narg(language))
  AND (sqlc.narg(format)::VARCHAR IS NULL OR ed.format = sqlc.narg(format))
  AND (sqlc.narg(medium)::VARCHAR IS NULL OR ed.medium = sqlc.narg(medium))
ORDER BY ed.is_original DESC, ed.published_on ASC NULLS LAST, ed.id ASC;
