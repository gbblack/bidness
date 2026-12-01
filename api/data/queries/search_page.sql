-- Reads for the search page: spreadsheet-style list views of works, editions
-- and authors. Every search takes the same optional filters, returns a fixed
-- page of 1000 rows with total_count, and reads only from the search schema.

-- name: SearchWorks :many
-- Works with at least one searchable edition matching every given filter.
-- All filters are optional and combine with AND:
--   title             fuzzy and substring match on any edition's title
--   author            fuzzy and substring match on an author's name
--   author_public_id  works by one author
--   language, format, medium, published_from/to   edition criteria
--   original_language the work's original language
--   translated        true: only translations; false: only same-language editions
-- e.g. French translations of English works: language 'fr',
-- original_language 'en', translated true.
-- Returns one fixed page of 1000 works (zero-based page), best match first,
-- with total_count of all matches.
WITH params AS (
    SELECT
        search.normalise(NULLIF(btrim(sqlc.narg(title)::TEXT), ''))   AS title_q,
        search.normalise(NULLIF(btrim(sqlc.narg(author)::TEXT), ''))  AS author_q
),
hits AS (
    SELECT
        se.work_id,
        MAX(CASE
            WHEN p.title_q IS NULL THEN 0
            WHEN search.normalise(se.title) = p.title_q THEN 3
            WHEN search.normalise(se.title) LIKE p.title_q || '%' THEN 2
            WHEN search.normalise(se.title) LIKE search.contains_pattern(p.title_q) THEN 1
            ELSE 0
        END + COALESCE(word_similarity(p.title_q, search.normalise(se.title)), 0))   AS score,
        COUNT(*)            AS matching_editions
    FROM search.editions se
    INNER JOIN search.editions o
        ON o.work_id = se.work_id
       AND o.is_original
    INNER JOIN edition_formats f
        ON f.code = se.format
    CROSS JOIN params p
    WHERE TRUE
      AND (sqlc.narg(language)::VARCHAR IS NULL OR se.language = sqlc.narg(language))
      AND (sqlc.narg(original_language)::VARCHAR IS NULL OR o.language = sqlc.narg(original_language))
      AND (sqlc.narg(format)::VARCHAR IS NULL OR se.format = sqlc.narg(format))
      AND (sqlc.narg(medium)::VARCHAR IS NULL OR f.medium = sqlc.narg(medium))
      AND (sqlc.narg(translated)::BOOLEAN IS NULL OR (se.language <> o.language) = sqlc.narg(translated))
      AND (sqlc.narg(published_from)::DATE IS NULL OR se.published_on >= sqlc.narg(published_from))
      AND (sqlc.narg(published_to)::DATE IS NULL OR se.published_on <= sqlc.narg(published_to))
      AND (
            p.title_q IS NULL
         OR search.normalise(se.title) LIKE search.contains_pattern(p.title_q)
         OR search.normalise(se.title) %> p.title_q
      )
      AND (
            sqlc.narg(author_public_id)::UUID IS NULL
         OR EXISTS (
                SELECT 1
                FROM search.authorships a
                INNER JOIN contributors c
                    ON c.id = a.contributor_id
                WHERE a.work_id = se.work_id
                  AND c.public_id = sqlc.narg(author_public_id)
            )
      )
      AND (
            p.author_q IS NULL
         OR EXISTS (
                SELECT 1
                FROM search.authorships a
                INNER JOIN contributors c
                    ON c.id = a.contributor_id
                WHERE a.work_id = se.work_id
                  AND (
                        search.normalise(c.name) LIKE search.contains_pattern(p.author_q)
                     OR search.normalise(c.name) %> p.author_q
                  )
            )
      )
    GROUP BY se.work_id
),
paged AS (
    SELECT
        h.work_id,
        h.score,
        h.matching_editions,
        o.title,
        COUNT(*) OVER ()    AS total_count
    FROM hits h
    INNER JOIN search.editions o
        ON o.work_id = h.work_id
       AND o.is_original
    ORDER BY h.score DESC, o.title ASC, h.work_id ASC
    LIMIT 1000
    OFFSET sqlc.arg(page)::INT * 1000
)
SELECT
    w.public_id,
    oe.public_id                                AS original_edition_public_id,
    oe.title,
    oe.subtitle,
    oe.language                                 AS original_language,
    oe.published_on                             AS first_published_on,
    COALESCE(au.authors, '[]'::JSONB)           AS authors,
    ed.languages::VARCHAR[]                     AS languages,
    ed.formats::VARCHAR[]                       AS formats,
    ed.media::VARCHAR[]                         AS media,
    ed.edition_count,
    pg.matching_editions,
    pg.score::REAL                              AS score,
    pg.total_count
FROM paged pg
INNER JOIN works w
    ON w.id = pg.work_id
INNER JOIN editions oe
    ON oe.id = w.original_edition_id
LEFT JOIN LATERAL (
    SELECT jsonb_agg(
               jsonb_build_object('public_id', c.public_id, 'name', c.name)
               ORDER BY c.name
           ) AS authors
    FROM search.authorships a
    INNER JOIN contributors c
        ON c.id = a.contributor_id
    WHERE a.work_id = pg.work_id
) au ON TRUE
CROSS JOIN LATERAL (
    SELECT
        array_agg(DISTINCT se.language)     AS languages,
        array_agg(DISTINCT se.format)       AS formats,
        array_agg(DISTINCT f.medium)        AS media,
        COUNT(*)                            AS edition_count
    FROM search.editions se
    INNER JOIN edition_formats f
        ON f.code = se.format
    WHERE se.work_id = pg.work_id
) ed
ORDER BY pg.score DESC, pg.title ASC, pg.work_id ASC;


-- name: SearchEditions :many
-- The same filters as SearchWorks, one row per matching edition rather than
-- per work: e.g. every French translation of an English work.
WITH params AS (
    SELECT
        search.normalise(NULLIF(btrim(sqlc.narg(title)::TEXT), ''))   AS title_q,
        search.normalise(NULLIF(btrim(sqlc.narg(author)::TEXT), ''))  AS author_q
),
hits AS (
    SELECT
        se.edition_id,
        se.work_id,
        se.title,
        CASE
            WHEN p.title_q IS NULL THEN 0
            WHEN search.normalise(se.title) = p.title_q THEN 3
            WHEN search.normalise(se.title) LIKE p.title_q || '%' THEN 2
            WHEN search.normalise(se.title) LIKE search.contains_pattern(p.title_q) THEN 1
            ELSE 0
        END + COALESCE(word_similarity(p.title_q, search.normalise(se.title)), 0)   AS score,
        COUNT(*) OVER ()    AS total_count
    FROM search.editions se
    INNER JOIN search.editions o
        ON o.work_id = se.work_id
       AND o.is_original
    INNER JOIN edition_formats f
        ON f.code = se.format
    CROSS JOIN params p
    WHERE TRUE
      AND (sqlc.narg(language)::VARCHAR IS NULL OR se.language = sqlc.narg(language))
      AND (sqlc.narg(original_language)::VARCHAR IS NULL OR o.language = sqlc.narg(original_language))
      AND (sqlc.narg(format)::VARCHAR IS NULL OR se.format = sqlc.narg(format))
      AND (sqlc.narg(medium)::VARCHAR IS NULL OR f.medium = sqlc.narg(medium))
      AND (sqlc.narg(translated)::BOOLEAN IS NULL OR (se.language <> o.language) = sqlc.narg(translated))
      AND (sqlc.narg(published_from)::DATE IS NULL OR se.published_on >= sqlc.narg(published_from))
      AND (sqlc.narg(published_to)::DATE IS NULL OR se.published_on <= sqlc.narg(published_to))
      AND (
            p.title_q IS NULL
         OR search.normalise(se.title) LIKE search.contains_pattern(p.title_q)
         OR search.normalise(se.title) %> p.title_q
      )
      AND (
            sqlc.narg(author_public_id)::UUID IS NULL
         OR EXISTS (
                SELECT 1
                FROM search.authorships a
                INNER JOIN contributors c
                    ON c.id = a.contributor_id
                WHERE a.work_id = se.work_id
                  AND c.public_id = sqlc.narg(author_public_id)
            )
      )
      AND (
            p.author_q IS NULL
         OR EXISTS (
                SELECT 1
                FROM search.authorships a
                INNER JOIN contributors c
                    ON c.id = a.contributor_id
                WHERE a.work_id = se.work_id
                  AND (
                        search.normalise(c.name) LIKE search.contains_pattern(p.author_q)
                     OR search.normalise(c.name) %> p.author_q
                  )
            )
      )
    ORDER BY score DESC, se.title ASC, se.edition_id ASC
    LIMIT 1000
    OFFSET sqlc.arg(page)::INT * 1000
)
SELECT
    e.public_id,
    w.public_id                 AS work_public_id,
    e.title,
    e.subtitle,
    e.language,
    o.language                  AS original_language,
    e.format,
    f.medium,
    e.edition_label,
    e.published_on,
    (e.id = w.original_edition_id)  AS is_original,
    (e.language <> o.language)      AS is_translation,
    h.score::REAL               AS score,
    h.total_count
FROM hits h
INNER JOIN editions e
    ON e.id = h.edition_id
INNER JOIN works w
    ON w.id = h.work_id
INNER JOIN search.editions o
    ON o.work_id = h.work_id
   AND o.is_original
INNER JOIN edition_formats f
    ON f.code = e.format
ORDER BY h.score DESC, h.title ASC, h.edition_id ASC;


-- name: SearchAuthors :many
-- Authors with at least one work that has a searchable edition matching every
-- given filter. Takes the same filters as SearchWorks; author matches the
-- author's own name. e.g. authors with French translations: language 'fr',
-- translated true. One fixed page of 1000 (zero-based page), best match
-- first, with total_count of all matches.
WITH params AS (
    SELECT
        search.normalise(NULLIF(btrim(sqlc.narg(title)::TEXT), ''))   AS title_q,
        search.normalise(NULLIF(btrim(sqlc.narg(author)::TEXT), ''))  AS author_q
),
candidates AS (
    SELECT
        c.id,
        CASE
            WHEN p.author_q IS NULL THEN 0
            WHEN search.normalise(c.name) = p.author_q THEN 3
            WHEN search.normalise(c.name) LIKE p.author_q || '%' THEN 2
            WHEN search.normalise(c.name) LIKE search.contains_pattern(p.author_q) THEN 1
            ELSE 0
        END + COALESCE(word_similarity(p.author_q, search.normalise(c.name)), 0) AS score
    FROM contributors c
    CROSS JOIN params p
    WHERE c.deleted_at IS NULL
      AND (
            p.author_q IS NULL
         OR search.normalise(c.name) LIKE search.contains_pattern(p.author_q)
         OR search.normalise(c.name) %> p.author_q
      )
),
hits AS (
    SELECT
        ca.id,
        ca.score,
        COUNT(DISTINCT a.work_id)   AS matching_works
    FROM candidates ca
    INNER JOIN search.authorships a
        ON a.contributor_id = ca.id
    WHERE EXISTS (
        SELECT 1
        FROM search.editions se
        INNER JOIN search.editions o
            ON o.work_id = se.work_id
           AND o.is_original
        INNER JOIN edition_formats f
            ON f.code = se.format
        CROSS JOIN params p
        WHERE TRUE
          AND se.work_id = a.work_id
          AND (sqlc.narg(language)::VARCHAR IS NULL OR se.language = sqlc.narg(language))
          AND (sqlc.narg(original_language)::VARCHAR IS NULL OR o.language = sqlc.narg(original_language))
          AND (sqlc.narg(format)::VARCHAR IS NULL OR se.format = sqlc.narg(format))
          AND (sqlc.narg(medium)::VARCHAR IS NULL OR f.medium = sqlc.narg(medium))
          AND (sqlc.narg(translated)::BOOLEAN IS NULL OR (se.language <> o.language) = sqlc.narg(translated))
          AND (sqlc.narg(published_from)::DATE IS NULL OR se.published_on >= sqlc.narg(published_from))
          AND (sqlc.narg(published_to)::DATE IS NULL OR se.published_on <= sqlc.narg(published_to))
          AND (
                p.title_q IS NULL
             OR search.normalise(se.title) LIKE search.contains_pattern(p.title_q)
             OR search.normalise(se.title) %> p.title_q
          )
    )
    GROUP BY ca.id, ca.score
),
paged AS (
    SELECT
        h.id,
        h.score,
        h.matching_works,
        c.name,
        COUNT(*) OVER ()    AS total_count
    FROM hits h
    INNER JOIN contributors c
        ON c.id = h.id
    ORDER BY h.score DESC, c.name ASC, h.id ASC
    LIMIT 1000
    OFFSET sqlc.arg(page)::INT * 1000
)
SELECT
    c.public_id,
    c.name,
    s.work_count,
    pg.matching_works,
    s.languages::VARCHAR[]      AS languages,
    s.formats::VARCHAR[]        AS formats,
    s.media::VARCHAR[]          AS media,
    s.first_published_on,
    s.latest_published_on,
    pg.score::REAL              AS score,
    pg.total_count
FROM paged pg
INNER JOIN contributors c
    ON c.id = pg.id
CROSS JOIN LATERAL (
    SELECT
        COUNT(DISTINCT a.work_id)       AS work_count,
        array_agg(DISTINCT se.language) AS languages,
        array_agg(DISTINCT se.format)   AS formats,
        array_agg(DISTINCT f.medium)    AS media,
        MIN(se.published_on)            AS first_published_on,
        MAX(se.published_on)            AS latest_published_on
    FROM search.authorships a
    INNER JOIN search.editions se
        ON se.work_id = a.work_id
    INNER JOIN edition_formats f
        ON f.code = se.format
    WHERE a.contributor_id = pg.id
) s
ORDER BY pg.score DESC, pg.name ASC, pg.id ASC;


-- name: SearchFacets :many
-- How many matching works each filter value would leave, for filter
-- dropdowns ("French 12,301"). Takes the same filters as SearchWorks.
WITH params AS (
    SELECT
        search.normalise(NULLIF(btrim(sqlc.narg(title)::TEXT), ''))   AS title_q,
        search.normalise(NULLIF(btrim(sqlc.narg(author)::TEXT), ''))  AS author_q
),
hits AS (
    SELECT
        se.work_id,
        se.language,
        se.format,
        f.medium,
        (se.language <> o.language) AS is_translation
    FROM search.editions se
    INNER JOIN search.editions o
        ON o.work_id = se.work_id
       AND o.is_original
    INNER JOIN edition_formats f
        ON f.code = se.format
    CROSS JOIN params p
    WHERE TRUE
      AND (sqlc.narg(language)::VARCHAR IS NULL OR se.language = sqlc.narg(language))
      AND (sqlc.narg(original_language)::VARCHAR IS NULL OR o.language = sqlc.narg(original_language))
      AND (sqlc.narg(format)::VARCHAR IS NULL OR se.format = sqlc.narg(format))
      AND (sqlc.narg(medium)::VARCHAR IS NULL OR f.medium = sqlc.narg(medium))
      AND (sqlc.narg(translated)::BOOLEAN IS NULL OR (se.language <> o.language) = sqlc.narg(translated))
      AND (sqlc.narg(published_from)::DATE IS NULL OR se.published_on >= sqlc.narg(published_from))
      AND (sqlc.narg(published_to)::DATE IS NULL OR se.published_on <= sqlc.narg(published_to))
      AND (
            p.title_q IS NULL
         OR search.normalise(se.title) LIKE search.contains_pattern(p.title_q)
         OR search.normalise(se.title) %> p.title_q
      )
      AND (
            sqlc.narg(author_public_id)::UUID IS NULL
         OR EXISTS (
                SELECT 1
                FROM search.authorships a
                INNER JOIN contributors c
                    ON c.id = a.contributor_id
                WHERE a.work_id = se.work_id
                  AND c.public_id = sqlc.narg(author_public_id)
            )
      )
      AND (
            p.author_q IS NULL
         OR EXISTS (
                SELECT 1
                FROM search.authorships a
                INNER JOIN contributors c
                    ON c.id = a.contributor_id
                WHERE a.work_id = se.work_id
                  AND (
                        search.normalise(c.name) LIKE search.contains_pattern(p.author_q)
                     OR search.normalise(c.name) %> p.author_q
                  )
            )
      )
)
SELECT 'language'::TEXT AS facet, language::TEXT AS value, COUNT(DISTINCT work_id) AS work_count
FROM hits GROUP BY language
UNION ALL
SELECT 'format', format, COUNT(DISTINCT work_id)
FROM hits GROUP BY format
UNION ALL
SELECT 'medium', medium, COUNT(DISTINCT work_id)
FROM hits GROUP BY medium
UNION ALL
SELECT 'translated', is_translation::TEXT, COUNT(DISTINCT work_id)
FROM hits GROUP BY is_translation
ORDER BY facet ASC, work_count DESC, value ASC;
